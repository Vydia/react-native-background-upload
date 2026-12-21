package com.vydia.RNUploader

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build
import android.util.Log
import android.webkit.MimeTypeMap
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.LifecycleEventListener
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.ReadableType
import net.gotev.uploadservice.UploadService
import net.gotev.uploadservice.UploadServiceConfig
import net.gotev.uploadservice.data.UploadNotificationConfig
import net.gotev.uploadservice.data.UploadNotificationStatusConfig
import net.gotev.uploadservice.observer.request.GlobalRequestObserver
import net.gotev.uploadservice.okhttp.OkHttpStack
import net.gotev.uploadservice.protocols.binary.BinaryUploadRequest
import net.gotev.uploadservice.protocols.multipart.MultipartUploadRequest
import okhttp3.OkHttpClient
import java.io.File
import java.util.concurrent.TimeUnit

class UploaderModule(private val reactContext: ReactApplicationContext) :
  ReactContextBaseJavaModule(reactContext), LifecycleEventListener {

  private var notificationChannelId = DEFAULT_NOTIFICATION_CHANNEL
  private var isGlobalRequestObserverRegistered = false

  override fun getName(): String = NAME

  /**
   * Gets file information for the given path, e.g. `/storage/extSdCard/DCIM/Camera/20161116_074726.mp4`.
   * Resolves `{extension, size, exists, mimeType, name}`.
   */
  @ReactMethod
  fun getFileInfo(path: String?, promise: Promise) {
    try {
      val file = File(requireNotNull(path) { "path must be a string." })
      val params = Arguments.createMap()
      params.putString("name", file.name)
      if (!file.isFile) {
        params.putBoolean("exists", false)
      } else {
        params.putBoolean("exists", true)
        // String form of a long: there is no putLong, and an int caps at ~2 GB. JS converts it back to a number.
        params.putString("size", file.length().toString())
        val extension = MimeTypeMap.getFileExtensionFromUrl(path)
        params.putString("extension", extension)
        params.putString("mimeType", MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension.lowercase()))
      }
      promise.resolve(params)
    } catch (exc: Exception) {
      Log.e(TAG, exc.message, exc)
      promise.reject(exc)
    }
  }

  /** Returns the value of [key] if present, validating its type; throws [IllegalArgumentException] otherwise. */
  private inline fun <T> ReadableMap.optional(
    key: String,
    type: ReadableType,
    typeName: String,
    read: ReadableMap.(String) -> T
  ): T? {
    if (!hasKey(key)) return null
    require(getType(key) == type) { "$key must be $typeName." }
    return read(key)
  }

  private fun configureUploadServiceHttpStack(options: ReadableMap) {
    val followRedirects = options.optional("followRedirects", ReadableType.Boolean, "a boolean") { getBoolean(it) } ?: true
    val followSslRedirects = options.optional("followSslRedirects", ReadableType.Boolean, "a boolean") { getBoolean(it) } ?: true
    val retryOnConnectionFailure = options.optional("retryOnConnectionFailure", ReadableType.Boolean, "a boolean") { getBoolean(it) } ?: true
    val connectTimeout = options.optional("connectTimeout", ReadableType.Number, "a number") { getInt(it) } ?: 15
    val writeTimeout = options.optional("writeTimeout", ReadableType.Number, "a number") { getInt(it) } ?: 30
    val readTimeout = options.optional("readTimeout", ReadableType.Number, "a number") { getInt(it) } ?: 30

    // TODO: make 'cache' customizable
    UploadServiceConfig.httpStack = OkHttpStack(
      OkHttpClient.Builder()
        .followRedirects(followRedirects)
        .followSslRedirects(followSslRedirects)
        .retryOnConnectionFailure(retryOnConnectionFailure)
        .connectTimeout(connectTimeout.toLong(), TimeUnit.SECONDS)
        .writeTimeout(writeTimeout.toLong(), TimeUnit.SECONDS)
        .readTimeout(readTimeout.toLong(), TimeUnit.SECONDS)
        .cache(null)
        .build()
    )
  }

  private fun ReadableMap.stringOrEmpty(key: String): String = if (hasKey(key)) getString(key) ?: "" else ""

  private fun ReadableMap.booleanOrFalse(key: String): Boolean = hasKey(key) && getBoolean(key)

  private fun buildNotificationConfig(notification: ReadableMap) = UploadNotificationConfig(
    notificationChannelId = notificationChannelId,
    isRingToneEnabled = notification.booleanOrFalse("enableRingTone"),
    progress = UploadNotificationStatusConfig(
      title = notification.stringOrEmpty("onProgressTitle"),
      message = notification.stringOrEmpty("onProgressMessage")
    ),
    success = UploadNotificationStatusConfig(
      title = notification.stringOrEmpty("onCompleteTitle"),
      message = notification.stringOrEmpty("onCompleteMessage"),
      autoClear = notification.booleanOrFalse("autoClear")
    ),
    error = UploadNotificationStatusConfig(
      title = notification.stringOrEmpty("onErrorTitle"),
      message = notification.stringOrEmpty("onErrorMessage")
    ),
    cancelled = UploadNotificationStatusConfig(
      title = notification.stringOrEmpty("onCancelledTitle"),
      message = notification.stringOrEmpty("onCancelledMessage")
    )
  )

  /**
   * Starts a file upload. Resolves with the string ID of the upload.
   */
  @ReactMethod
  fun startUpload(options: ReadableMap, promise: Promise) {
    try {
      resolveUpload(options, promise)
    } catch (exc: IllegalArgumentException) {
      promise.reject(exc)
    } catch (exc: Exception) {
      Log.e(TAG, exc.message, exc)
      promise.reject(exc)
    }
  }

  private fun resolveUpload(options: ReadableMap, promise: Promise) {
    for (key in arrayOf("url", "path")) {
      require(options.hasKey(key)) { "Missing '$key' field." }
      require(options.getType(key) == ReadableType.String) { "$key must be a string." }
    }
    require(!options.hasKey("headers") || options.getType("headers") == ReadableType.Map) { "headers must be a hash." }
    require(!options.hasKey("notification") || options.getType("notification") == ReadableType.Map) { "notification must be a hash." }

    configureUploadServiceHttpStack(options)

    val requestType = if (options.hasKey("type")) {
      val type = requireNotNull(options.getString("type")) { "type must be string." }
      require(type == TYPE_RAW || type == TYPE_MULTIPART) { "type should be string: raw or multipart." }
      type
    } else {
      TYPE_RAW
    }

    val notification = Arguments.createMap().apply {
      putBoolean("enabled", true)
      options.getMap("notification")?.let { merge(it) }
    }

    val application = reactContext.applicationContext as Application
    reactContext.addLifecycleEventListener(this)

    if (notification.hasKey("notificationChannel")) {
      notificationChannelId = notification.getString("notificationChannel") ?: notificationChannelId
    }
    createNotificationChannel()

    val isDebuggable = (application.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
    UploadServiceConfig.initialize(application, notificationChannelId, isDebuggable)

    if (!isGlobalRequestObserverRegistered) {
      isGlobalRequestObserverRegistered = true
      GlobalRequestObserver(application, GlobalRequestObserverDelegate(reactContext))
    }

    val url = options.getString("url")!!
    val filePath = options.getString("path")!!
    val method = options.optional("method", ReadableType.String, "a string") { getString(it) } ?: "POST"
    val maxRetries = if (options.hasKey("maxRetries") && options.getType("maxRetries") == ReadableType.Number) options.getInt("maxRetries") else 2
    val customUploadId = if (options.hasKey("customUploadId") && options.getType("customUploadId") == ReadableType.String) options.getString("customUploadId") else null

    val request = if (requestType == TYPE_RAW) {
      require(!options.hasKey("parameters")) { "Parameters supported only in multipart type" }
      BinaryUploadRequest(reactContext, url).setFileToUpload(filePath)
    } else {
      require(options.hasKey("field")) { "field is required field for multipart type." }
      require(options.getType("field") == ReadableType.String) { "field must be string." }
      MultipartUploadRequest(reactContext, url).addFileToUpload(filePath, options.getString("field")!!)
    }

    request.setMethod(method).setMaxRetries(maxRetries)

    if (notification.getBoolean("enabled")) {
      val notificationConfig = buildNotificationConfig(notification)
      request.setNotificationConfig { _, _ -> notificationConfig }
    }

    options.getMap("parameters")?.let { parameters ->
      val keys = parameters.keySetIterator()
      while (keys.hasNextKey()) {
        val key = keys.nextKey()
        require(parameters.getType(key) == ReadableType.String) {
          "Parameters must be string key/values. Value was invalid for '$key'"
        }
        request.addParameter(key, parameters.getString(key)!!)
      }
    }

    options.getMap("headers")?.let { headers ->
      val keys = headers.keySetIterator()
      while (keys.hasNextKey()) {
        val key = keys.nextKey()
        require(headers.getType(key) == ReadableType.String) {
          "Headers must be string key/values.  Value was invalid for '$key'"
        }
        request.addHeader(key, headers.getString(key)!!)
      }
    }

    customUploadId?.let { request.setUploadID(it) }

    val uploadId = request.startUpload()
    UploadRegistry.onStarted(uploadId)
    promise.resolve(uploadId)
  }

  /**
   * Resolves `{id, progress (0-100), state, bytesSent, totalBytes}` for an active upload,
   * or `null` if there is no active upload with that ID.
   */
  @ReactMethod
  fun getUploadById(uploadId: String?, promise: Promise) {
    if (uploadId == null) {
      promise.reject(IllegalArgumentException("Upload ID must be a string"))
      return
    }
    promise.resolve(UploadRegistry.status(uploadId))
  }

  /**
   * Resolves an array of statuses (same shape as [getUploadById]) for all active uploads.
   */
  @ReactMethod
  fun getUploadsList(promise: Promise) {
    val list = Arguments.createArray()
    UploadRegistry.allStatuses().forEach { list.pushMap(it) }
    promise.resolve(list)
  }

  /**
   * Cancels a file upload by ID.
   */
  @ReactMethod
  fun cancelUpload(cancelUploadId: String?, promise: Promise) {
    if (cancelUploadId == null) {
      promise.reject(IllegalArgumentException("Upload ID must be a string"))
      return
    }
    try {
      UploadService.stopUpload(cancelUploadId)
      promise.resolve(true)
    } catch (exc: Exception) {
      Log.e(TAG, exc.message, exc)
      promise.reject(exc)
    }
  }

  /**
   * Cancels all file uploads.
   */
  @ReactMethod
  fun stopAllUploads(promise: Promise) {
    try {
      UploadService.stopAllUploads()
      promise.resolve(true)
    } catch (exc: Exception) {
      Log.e(TAG, exc.message, exc)
      promise.reject(exc)
    }
  }

  private fun createNotificationChannel() {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      val channel = NotificationChannel(
        notificationChannelId,
        "Background Upload Channel",
        NotificationManager.IMPORTANCE_LOW
      )
      val manager = reactContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
      manager.createNotificationChannel(channel)
    }
  }

  override fun onHostResume() = Unit

  override fun onHostPause() = Unit

  override fun onHostDestroy() = Unit

  private companion object {
    const val NAME = "RNFileUploader"
    const val TAG = "UploaderBridge"
    const val DEFAULT_NOTIFICATION_CHANNEL = "BackgroundUploadChannel"
    const val TYPE_RAW = "raw"
    const val TYPE_MULTIPART = "multipart"
  }
}
