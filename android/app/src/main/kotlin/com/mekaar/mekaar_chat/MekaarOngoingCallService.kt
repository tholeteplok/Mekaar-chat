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
        const val EXTRA_PEER_ID = "peerId"
        const val EXTRA_IS_VAULTED = "isVaulted"

        @Volatile private var lastCallId: String = ""
        @Volatile private var lastRoomId: String = ""
        @Volatile private var lastCallerName: String = "Mekaar"
        @Volatile private var lastCallType: String = "voice"
        @Volatile private var lastConnectedAtMs: Long = 0L
        @Volatile private var lastPeerId: String = ""
        @Volatile private var lastIsVaulted: Boolean = false
        @Volatile private var hasActiveOngoing: Boolean = false

        fun rebuildForLockChange(context: Context) {
            if (!hasActiveOngoing) return
            try {
                val notification = MekaarCallNotificationManager.buildOngoingCallNotification(
                    context = context,
                    callId = lastCallId,
                    roomId = lastRoomId,
                    rawCallerName = lastCallerName,
                    callType = lastCallType,
                    connectedAtEpochMs = lastConnectedAtMs,
                    useCallStyle = false,
                    peerId = lastPeerId,
                    isVaulted = lastIsVaulted,
                )
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID, notification)
            } catch (_: Exception) {}
        }

        fun startOrUpdate(
            context: Context,
            callId: String?,
            roomId: String?,
            callerName: String?,
            callType: String?,
            connectedAtEpochMs: Long,
            peerId: String? = null,
            isVaulted: Boolean = false,
            vaultExplicitlyUnlocked: Boolean = false,
        ) {
            val sameCall = hasActiveOngoing &&
                !callId.isNullOrBlank() &&
                callId == lastCallId
            val effectiveRoomId = if (!roomId.isNullOrBlank()) {
                roomId
            } else if (sameCall) {
                lastRoomId
            } else {
                ""
            }
            val effectivePeerId = if (!peerId.isNullOrBlank()) {
                peerId
            } else if (sameCall) {
                lastPeerId
            } else {
                ""
            }
            val nativeLocked = AegisNativeBridge.isRoomVaultLocked(context, effectiveRoomId, effectivePeerId)
            val appLocked = AegisNativeBridge.isAppLocked(context)
            val effectiveIsVaulted = if (sameCall && lastIsVaulted) {
                if (vaultExplicitlyUnlocked && !isVaulted && !appLocked && !nativeLocked) {
                    false
                } else {
                    true
                }
            } else {
                isVaulted || nativeLocked
            }
            val effectiveName = if (effectiveIsVaulted || appLocked) {
                "Mekaar"
            } else if (sameCall) {
                callerName?.takeIf { it.isNotBlank() } ?: lastCallerName
            } else {
                callerName?.takeIf { it.isNotBlank() } ?: "Mekaar"
            }

            lastCallId = if (!callId.isNullOrBlank()) callId else if (sameCall) lastCallId else ""
            lastRoomId = effectiveRoomId
            lastCallerName = effectiveName
            lastCallType = if (!callType.isNullOrBlank()) callType else if (sameCall) lastCallType else "voice"
            lastConnectedAtMs = connectedAtEpochMs
            lastPeerId = effectivePeerId
            lastIsVaulted = effectiveIsVaulted
            hasActiveOngoing = true

            val intent = Intent(context, MekaarOngoingCallService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_CALL_ID, lastCallId)
                putExtra(EXTRA_ROOM_ID, effectiveRoomId)
                putExtra(EXTRA_CALLER_NAME, effectiveName)
                putExtra(EXTRA_CALL_TYPE, lastCallType)
                putExtra(EXTRA_CONNECTED_AT_MS, connectedAtEpochMs)
                putExtra(EXTRA_PEER_ID, effectivePeerId)
                putExtra(EXTRA_IS_VAULTED, effectiveIsVaulted)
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
                        callId = lastCallId,
                        roomId = effectiveRoomId,
                        rawCallerName = effectiveName,
                        callType = lastCallType,
                        connectedAtEpochMs = connectedAtEpochMs,
                        useCallStyle = false,
                        peerId = effectivePeerId,
                        isVaulted = effectiveIsVaulted,
                    )
                    val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    nm.notify(MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID, notification)
                } catch (_: Exception) {}
            }
        }

        fun stop(context: Context) {
            hasActiveOngoing = false
            lastCallId = ""
            lastRoomId = ""
            lastCallerName = "Mekaar"
            lastCallType = "voice"
            lastConnectedAtMs = 0L
            lastPeerId = ""
            lastIsVaulted = false
            try {
                context.stopService(Intent(context, MekaarOngoingCallService::class.java))
            } catch (_: Exception) {}
            MekaarCallNotificationManager.cancelOngoingCall(context)
        }
    }

    private var keepFallbackNotification: Boolean = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || intent.action == ACTION_STOP) {
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        val callId = intent.getStringExtra(EXTRA_CALL_ID)?.takeIf { it.isNotBlank() } ?: lastCallId
        val roomId = intent.getStringExtra(EXTRA_ROOM_ID)?.takeIf { it.isNotBlank() } ?: lastRoomId
        val callerName = intent.getStringExtra(EXTRA_CALLER_NAME)?.takeIf { it.isNotBlank() } ?: lastCallerName
        val callType = intent.getStringExtra(EXTRA_CALL_TYPE)?.takeIf { it.isNotBlank() } ?: lastCallType
        val connectedAtMs = intent.getLongExtra(EXTRA_CONNECTED_AT_MS, lastConnectedAtMs)
        val peerId = intent.getStringExtra(EXTRA_PEER_ID)?.takeIf { it.isNotBlank() } ?: lastPeerId
        val isVaulted = if (intent.hasExtra(EXTRA_IS_VAULTED)) {
            intent.getBooleanExtra(EXTRA_IS_VAULTED, lastIsVaulted)
        } else {
            lastIsVaulted
        }
        keepFallbackNotification = false

        val hasMicPermission = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        if (!hasMicPermission) {
            // Hindari SecurityException di Android 14+ bila izin mikrofon belum diberikan saat panggilan baru dimulai.
            keepFallbackNotification = true
            try {
                val notification = MekaarCallNotificationManager.buildOngoingCallNotification(
                    context = this,
                    callId = callId,
                    roomId = roomId,
                    rawCallerName = callerName,
                    callType = callType,
                    connectedAtEpochMs = connectedAtMs,
                    useCallStyle = false,
                    peerId = peerId,
                    isVaulted = isVaulted,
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
            peerId = peerId,
            isVaulted = isVaulted,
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
            keepFallbackNotification = true
            try {
                val fallback = MekaarCallNotificationManager.buildOngoingCallNotification(
                    context = this,
                    callId = callId,
                    roomId = roomId,
                    rawCallerName = callerName,
                    callType = callType,
                    connectedAtEpochMs = connectedAtMs,
                    useCallStyle = false,
                    peerId = peerId,
                    isVaulted = isVaulted,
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
        if (!keepFallbackNotification) {
            MekaarCallNotificationManager.cancelOngoingCall(this)
        }
        super.onDestroy()
    }
}
