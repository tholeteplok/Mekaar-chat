package com.mekaar.mekaar_chat

import android.Manifest
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.content.ContextCompat

/**
 * Foreground Service ringan untuk menampilkan notifikasi panel panggilan berlangsung
 * (`NotificationCompat.CallStyle.forOngoingCall`) dan menjaga audio panggilan tetap stabil.
 */
class MekaarOngoingCallService : Service() {

    companion object {
        private const val TAG = "MekaarOngoingCallSvc"
        const val ACTION_START_OR_UPDATE = "com.mekaar.mekaar_chat.ACTION_ONGOING_CALL_START_OR_UPDATE"
        const val ACTION_STOP = "com.mekaar.mekaar_chat.ACTION_ONGOING_CALL_STOP"

        const val EXTRA_CALL_ID = "callId"
        const val EXTRA_ROOM_ID = "roomId"
        const val EXTRA_CALLER_NAME = "callerName"
        const val EXTRA_CALL_TYPE = "callType"
        const val EXTRA_CONNECTED_AT_MS = "connectedAtEpochMs"

        fun startOrUpdate(
            context: Context,
            callId: String?,
            roomId: String?,
            callerName: String?,
            callType: String?,
            connectedAtEpochMs: Long,
        ) {
            val intent = Intent(context, MekaarOngoingCallService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_CALL_ID, callId ?: "")
                putExtra(EXTRA_ROOM_ID, roomId ?: "")
                putExtra(EXTRA_CALLER_NAME, callerName ?: "Mekaar")
                putExtra(EXTRA_CALL_TYPE, callType ?: "voice")
                putExtra(EXTRA_CONNECTED_AT_MS, connectedAtEpochMs)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                AegisNativeBridge.debugLog(
                    context,
                    TAG,
                    "startForegroundService gagal (${e.javaClass.simpleName}), fallback ke notifikasi biasa"
                )
                try {
                    val notification = MekaarCallNotificationManager.buildOngoingCallNotification(
                        context = context,
                        callId = callId ?: "",
                        roomId = roomId ?: "",
                        rawCallerName = callerName ?: "Mekaar",
                        callType = callType ?: "voice",
                        connectedAtEpochMs = connectedAtEpochMs,
                        useCallStyle = false,
                    )
                    val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    nm.notify(MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID, notification)
                } catch (_: Exception) {}
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, MekaarOngoingCallService::class.java))
            } catch (_: Exception) {}
            MekaarCallNotificationManager.cancelOngoingCall(context)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || intent.action == ACTION_STOP) {
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        val callId = intent.getStringExtra(EXTRA_CALL_ID) ?: ""
        val roomId = intent.getStringExtra(EXTRA_ROOM_ID) ?: ""
        val callerName = intent.getStringExtra(EXTRA_CALLER_NAME) ?: "Mekaar"
        val callType = intent.getStringExtra(EXTRA_CALL_TYPE) ?: "voice"
        val connectedAtMs = intent.getLongExtra(EXTRA_CONNECTED_AT_MS, 0L)

        val hasMicPermission = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        if (!hasMicPermission) {
            // Hindari SecurityException di Android 14+ bila izin mikrofon belum diberikan saat panggilan baru dimulai.
            try {
                val notification = MekaarCallNotificationManager.buildOngoingCallNotification(
                    context = this,
                    callId = callId,
                    roomId = roomId,
                    rawCallerName = callerName,
                    callType = callType,
                    connectedAtEpochMs = connectedAtMs,
                    useCallStyle = false,
                )
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID, notification)
            } catch (_: Exception) {}
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        val notification = MekaarCallNotificationManager.buildOngoingCallNotification(
            context = this,
            callId = callId,
            roomId = roomId,
            rawCallerName = callerName,
            callType = callType,
            connectedAtEpochMs = connectedAtMs,
            useCallStyle = true,
        )

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(
                    MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                )
            } else {
                startForeground(
                    MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID,
                    notification
                )
            }
        } catch (e: Exception) {
            AegisNativeBridge.debugLog(
                this,
                TAG,
                "startForeground gagal (${e.javaClass.simpleName}), fallback notify biasa"
            )
            try {
                val fallback = MekaarCallNotificationManager.buildOngoingCallNotification(
                    context = this,
                    callId = callId,
                    roomId = roomId,
                    rawCallerName = callerName,
                    callType = callType,
                    connectedAtEpochMs = connectedAtMs,
                    useCallStyle = false,
                )
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID, fallback)
            } catch (_: Exception) {}
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        return START_NOT_STICKY
    }

    private fun stopSelfCleanly() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {}
        stopSelf()
    }

    override fun onDestroy() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {}
        MekaarCallNotificationManager.cancelOngoingCall(this)
        super.onDestroy()
    }
}
