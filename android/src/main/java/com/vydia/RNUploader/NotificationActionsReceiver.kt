package com.vydia.RNUploader

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import net.gotev.uploadservice.UploadService

/**
 * Handles the "cancel" action of an upload notification.
 *
 * Note: this receiver is not registered in the manifest by default; register it
 * (with [NotificationActions.INTENT_ACTION]) if you add notification actions.
 */
class NotificationActionsReceiver : BroadcastReceiver() {

  override fun onReceive(context: Context?, intent: Intent?) {
    if (intent == null || intent.action != NotificationActions.INTENT_ACTION) return

    if (intent.getStringExtra(NotificationActions.PARAM_ACTION) == NotificationActions.ACTION_CANCEL_UPLOAD) {
      val uploadId = intent.getStringExtra(NotificationActions.PARAM_UPLOAD_ID) ?: return
      Log.i(TAG, "User requested cancellation of upload with ID: $uploadId")
      UploadService.stopUpload(uploadId)
    }
  }

  private companion object {
    const val TAG = "NotificationActReceiver"
  }
}
