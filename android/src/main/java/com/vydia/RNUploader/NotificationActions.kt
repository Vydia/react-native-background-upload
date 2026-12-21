package com.vydia.RNUploader

import android.app.PendingIntent
import android.content.Context
import android.content.Intent

object NotificationActions {
  const val INTENT_ACTION = "com.vydia.RNUploader.notification.action"

  const val PARAM_ACTION = "action"
  const val PARAM_UPLOAD_ID = "uploadId"

  const val ACTION_CANCEL_UPLOAD = "cancelUpload"

  fun getCancelUploadAction(context: Context, requestCode: Int, uploadId: String): PendingIntent {
    val intent = Intent(INTENT_ACTION)
      .setPackage(context.packageName)
      .putExtra(PARAM_ACTION, ACTION_CANCEL_UPLOAD)
      .putExtra(PARAM_UPLOAD_ID, uploadId)
    return PendingIntent.getBroadcast(
      context,
      requestCode,
      intent,
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )
  }
}
