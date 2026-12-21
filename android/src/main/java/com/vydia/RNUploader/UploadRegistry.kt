package com.vydia.RNUploader

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.WritableMap
import net.gotev.uploadservice.UploadService
import java.util.concurrent.ConcurrentHashMap

/**
 * Tracks the latest known progress of active uploads so JS can query it
 * (`getUploadById` / `getUploadsList`). The upload service itself only knows the IDs.
 */
object UploadRegistry {
  private data class Entry(val progress: Int, val bytesSent: Long, val totalBytes: Long, val running: Boolean)

  private val entries = ConcurrentHashMap<String, Entry>()

  fun onStarted(uploadId: String) {
    entries.putIfAbsent(uploadId, Entry(progress = 0, bytesSent = 0, totalBytes = 0, running = false))
  }

  fun onProgress(uploadId: String, progress: Int, bytesSent: Long, totalBytes: Long) {
    entries[uploadId] = Entry(progress, bytesSent, totalBytes, running = true)
  }

  fun onFinished(uploadId: String) {
    entries.remove(uploadId)
  }

  fun status(uploadId: String): WritableMap? {
    if (uploadId !in UploadService.taskList) {
      entries.remove(uploadId)
      return null
    }
    return toMap(uploadId, entries[uploadId])
  }

  fun allStatuses(): List<WritableMap> {
    val activeIds = UploadService.taskList
    entries.keys.retainAll(activeIds.toSet())
    return activeIds.map { toMap(it, entries[it]) }
  }

  private fun toMap(uploadId: String, entry: Entry?): WritableMap = Arguments.createMap().apply {
    putString("id", uploadId)
    putInt("progress", entry?.progress ?: 0)
    putString("state", if (entry?.running == true) "running" else "pending")
    putDouble("bytesSent", (entry?.bytesSent ?: 0).toDouble())
    putDouble("totalBytes", (entry?.totalBytes ?: 0).toDouble())
  }
}
