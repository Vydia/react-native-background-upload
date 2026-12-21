package com.vydia.RNUploader

import android.content.Context
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.WritableMap
import com.facebook.react.modules.core.DeviceEventManagerModule.RCTDeviceEventEmitter
import net.gotev.uploadservice.data.UploadInfo
import net.gotev.uploadservice.network.ServerResponse
import net.gotev.uploadservice.observer.request.RequestObserverDelegate

class GlobalRequestObserverDelegate(
  private val reactContext: ReactApplicationContext
) : RequestObserverDelegate {

  override fun onCompleted(context: Context, uploadInfo: UploadInfo) {
    UploadRegistry.onFinished(uploadInfo.uploadId)
  }

  override fun onCompletedWhileNotObserving() = Unit

  override fun onError(context: Context, uploadInfo: UploadInfo, exception: Throwable) {
    val params = Arguments.createMap().apply {
      putString("id", uploadInfo.uploadId)
      putString("error", exception.message ?: "Unknown exception")
    }
    sendEvent("error", params)
  }

  override fun onProgress(context: Context, uploadInfo: UploadInfo) {
    UploadRegistry.onProgress(
      uploadInfo.uploadId,
      uploadInfo.progressPercent,
      uploadInfo.uploadedBytes,
      uploadInfo.totalBytes
    )
    val params = Arguments.createMap().apply {
      putString("id", uploadInfo.uploadId)
      putInt("progress", uploadInfo.progressPercent) // 0-100
    }
    sendEvent("progress", params)
  }

  override fun onSuccess(context: Context, uploadInfo: UploadInfo, serverResponse: ServerResponse) {
    val headers = Arguments.createMap().apply {
      serverResponse.headers.forEach { (key, value) -> putString(key, value) }
    }
    val params = Arguments.createMap().apply {
      putString("id", uploadInfo.uploadId)
      putInt("responseCode", serverResponse.code)
      putString("responseBody", serverResponse.bodyString)
      putMap("responseHeaders", headers)
    }
    sendEvent("completed", params)
  }

  private fun sendEvent(eventName: String, params: WritableMap) {
    if (!reactContext.hasActiveReactInstance()) return
    reactContext.emitDeviceEvent("$EVENT_PREFIX$eventName", params)
  }

  private companion object {
    const val EVENT_PREFIX = "RNFileUploader-"
  }
}
