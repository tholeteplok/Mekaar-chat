package com.mekaar.mekaar_chat

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

class MekaarCallActionReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "MekaarCallAction"
        const val PREFS_NAME = "mekaar_call_actions"
        const val KEY_PENDING_HANGUP_CALL_ID = "pending_ongoing_hangup_call_id"
        const val KEY_PENDING_HANGUP_TS = "pending_ongoing_hangup_ts"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val callId = intent.getStringExtra("callId")
        val notificationId = intent.getIntExtra("notificationId", -1)

        if (action == "com.mekaar.mekaar_chat.ACTION_HANGUP_ONGOING_CALL") {
            if (!AegisNativeBridge.verifyIntentNonce(context, intent)) {
                AegisNativeBridge.debugLog(context, TAG, "Hangup ongoing call tanpa nonce valid ditolak")
                return
            }
            AegisNativeBridge.syncCallActive(context, false)
            MekaarOngoingCallService.stop(context)
            MainActivity.dispatchOngoingCallHangup(context, callId)
            return
        }

        if (action == "com.mekaar.mekaar_chat.ACTION_DECLINE_CALL" &&
            !AegisNativeBridge.verifyIntentNonce(context, intent)
        ) {
            AegisNativeBridge.debugLog(context, TAG, "Decline call tanpa nonce valid ditolak")
            return
        }

        AegisNativeBridge.debugLog(context, TAG, "Aksi notifikasi panggilan diproses")

        // 1. Cancel Notifikasi Segera
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (notificationId != -1) {
            notificationManager.cancel(notificationId)
        } else if (!callId.isNullOrEmpty()) {
            MekaarCallNotificationManager.cancelIncomingCall(context, callId)
        }

        // 2. Simpan status aksi decline ke SharedPreferences native secara sinkron (.commit)
        // agar Flutter saat terbuka dapat membaca, mengirim sinyal decline, lalu meng-ack.
        if (!callId.isNullOrEmpty() && action == "com.mekaar.mekaar_chat.ACTION_DECLINE_CALL") {
            try {
                val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                prefs.edit()
                    .putString("declined_call_$callId", System.currentTimeMillis().toString())
                    .commit()
            } catch (e: Exception) {
                Log.e(TAG, "Gagal menyimpan declined call state", e)
            }
        }
    }
}
