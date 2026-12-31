package com.mekaar.mekaar_chat

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person

object MekaarCallNotificationManager {
    private const val TAG = "MekaarCallNotif"
    const val CALL_CHANNEL_ID = "mekaar_calls_channel_v2"
    const val ONGOING_CALL_CHANNEL_ID = "mekaar_ongoing_call_channel_v1"
    const val MISSED_CALL_CHANNEL_ID = "mekaar_missed_calls_channel_v2"
    const val ONGOING_CALL_NOTIFICATION_ID = 490001
    private const val CALL_NOTIFICATION_BASE_ID = 400000
    private const val MISSED_CALL_BASE_ID = 500000
    private const val LEGACY_DART_CALL_ID = 7001

    fun createChannels(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            // Hapus channel panggilan legacy agar setelan notifikasi sistem tunggal & konsisten (N-13)
            try {
                notificationManager.deleteNotificationChannel("mekaar_call_channel")
            } catch (_: Exception) {}

            // 1. Channel Panggilan Masuk (High Priority, Ringtone, Vibration)
            val callChannel = NotificationChannel(
                CALL_CHANNEL_ID,
                "Panggilan Masuk Mekaar",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Notifikasi dan dering prioritas tinggi untuk panggilan suara dan video Mekaar"
                val defaultRingtoneUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                val audioAttributes = AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .build()
                setSound(defaultRingtoneUri, audioAttributes)
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 1000, 1000, 1000, 1000, 1000)
                lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                setBypassDnd(true)
            }
            notificationManager.createNotificationChannel(callChannel)

            // 2. Channel Panggilan Berlangsung (Low Priority, Silent, Chronometer)
            val ongoingChannel = NotificationChannel(
                ONGOING_CALL_CHANNEL_ID,
                "Panggilan Berlangsung Mekaar",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Notifikasi persisten selama panggilan suara atau video berlangsung"
                setSound(null, null)
                enableVibration(false)
                setShowBadge(false)
                lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
            }
            notificationManager.createNotificationChannel(ongoingChannel)

            // 3. Channel Panggilan Tak Terjawab (Default Importance)
            val missedChannel = NotificationChannel(
                MISSED_CALL_CHANNEL_ID,
                "Panggilan tak terjawab",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                description = "Notifikasi saat ada panggilan Mekaar yang tidak terjawab"
                enableVibration(true)
                lockscreenVisibility = NotificationCompat.VISIBILITY_PRIVATE
            }
            notificationManager.createNotificationChannel(missedChannel)
        }
    }

    private fun getCallNotificationId(callId: String?): Int {
        return if (!callId.isNullOrEmpty()) {
            CALL_NOTIFICATION_BASE_ID + (Math.abs("call_$callId".hashCode()) % 50000)
        } else {
            CALL_NOTIFICATION_BASE_ID
        }
    }

    private fun getMissedCallNotificationId(callId: String?): Int {
        return if (!callId.isNullOrEmpty()) {
            MISSED_CALL_BASE_ID + (Math.abs("missed_$callId".hashCode()) % 50000)
        } else {
            MISSED_CALL_BASE_ID
        }
    }

    fun showIncomingCall(context: Context, data: Map<String, String>) {
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            AegisNativeBridge.debugLog(context, TAG, "Notifikasi aplikasi dinonaktifkan di level OS.")
            return
        }

        createChannels(context)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = notificationManager.getNotificationChannel(CALL_CHANNEL_ID)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                AegisNativeBridge.debugLog(context, TAG, "Saluran panggilan dimatikan di setelan OS.")
                return
            }
        }

        val callId = data["callId"] ?: data["call_id"] ?: ""
        val roomId = data["roomId"] ?: data["room_id"] ?: ""
        val callerId = data["callerId"] ?: data["caller_id"] ?: ""
        val callType = data["callType"] ?: "voice"
        val isVideo = callType.equals("video", ignoreCase = true)
        val typeLabel = if (isVideo) "Panggilan video" else "Panggilan suara"
        val missedTitle = if (isVideo) "Panggilan video tak terjawab" else "Panggilan suara tak terjawab"

        // Gerbang Senyap Per-Ruang (Keputusan Terkunci 3): membungkam panggilan masuk
        // saat terbuka maupun terkunci, kedua sesi PIN, dan mengalahkan saklar global.
        if (AegisNativeBridge.isRoomMuted(context, roomId)) {
            AegisNativeBridge.debugLog(context, TAG, "Ruang dibisukan oleh pengguna. Lewati notifikasi panggilan masuk.")
            return
        }

        // Gerbang 1: Vault check; Gerbang 2: Peta nama lokal (roomId -> callerId); Gerbang 3: "MEKAAR"
        // Gerbang Senyap Per-Ruang (Keputusan Terkunci 3): membungkam panggilan tak terjawab
        // saat terbuka maupun terkunci, kedua sesi PIN, dan mengalahkan saklar global.
        if (AegisNativeBridge.isRoomMuted(context, roomId)) {
            AegisNativeBridge.debugLog(context, TAG, "Ruang dibisukan oleh pengguna. Lewati notifikasi panggilan tak terjawab.")
            return
        }

        val isAppLocked = AegisNativeBridge.isAppLocked(context)
        if (isAppLocked && !AegisNativeBridge.isLockedNotificationsEnabled(context)) {
            return
        }
        val isVaultLocked = isAppLocked || AegisNativeBridge.isRoomVaultLocked(context, roomId, callerId)
        val callerName = if (isVaultLocked) {
            "Panggilan Masuk"
        } else {
            AegisNativeBridge.resolveRoomName(context, roomId)
                ?: AegisNativeBridge.resolveSenderName(context, callerId)
                ?: "Panggilan Masuk"
        }
        val isGenericIncoming = isVaultLocked || callerName == "Panggilan Masuk"

        val notificationId = getCallNotificationId(callId)

        // 1. Full-Screen & Content Intent (Tap banner / Wake screen)
        val contentIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_VIEW_CALL"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("callId", callId)
            putExtra("roomId", roomId)
            putExtra("callerId", callerId)
            putExtra("callerName", callerName)
            putExtra("callType", callType)
            putExtra("isIncomingCall", true)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val fullScreenPendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            contentIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // 2. Answer Intent
        val answerIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_ANSWER_CALL"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("callId", callId)
            putExtra("roomId", roomId)
            putExtra("callerId", callerId)
            putExtra("callerName", callerName)
            putExtra("callType", callType)
            putExtra("callAction", "answer")
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val answerPendingIntent = PendingIntent.getActivity(
            context,
            notificationId + 1,
            answerIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // 3. Decline Intent (handled by native receiver without launching UI)
        val declineIntent = Intent(context, MekaarCallActionReceiver::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_DECLINE_CALL"
            putExtra("callId", callId)
            putExtra("roomId", roomId)
            putExtra("callerId", callerId)
            putExtra("notificationId", notificationId)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val declinePendingIntent = PendingIntent.getBroadcast(
            context,
            notificationId + 2,
            declineIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val defaultRingtoneUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        val callerPerson = Person.Builder()
            .setName(callerName)
            .setImportant(true)
            .build()

        val builder = NotificationCompat.Builder(context, CALL_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle(callerName)
            .setContentText(if (isGenericIncoming) "Panggilan Masuk" else "$typeLabel masuk...")
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setColor(0xFF136CFC.toInt())
            .setVisibility(
                if (isVaultLocked) {
                    NotificationCompat.VISIBILITY_SECRET
                } else {
                    NotificationCompat.VISIBILITY_PUBLIC
                }
            )
            .setAutoCancel(false)
            .setOngoing(true)
            .setContentIntent(fullScreenPendingIntent)
            .setFullScreenIntent(fullScreenPendingIntent, true)
            .setSound(defaultRingtoneUri)
            .setVibrate(longArrayOf(0, 1000, 1000, 1000, 1000, 1000))
            .setStyle(
                NotificationCompat.CallStyle.forIncomingCall(
                    callerPerson,
                    declinePendingIntent,
                    answerPendingIntent
                )
            )

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, builder.build())
    }

    fun cancelIncomingCall(context: Context, callId: String?) {
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val resolvedId = getCallNotificationId(callId)
        notificationManager.cancel(resolvedId)
        notificationManager.cancel(LEGACY_DART_CALL_ID)

        if (!callId.isNullOrEmpty()) {
            notificationManager.cancel("call_$callId", 0)
            notificationManager.cancel("call_$callId", resolvedId)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                for (sbn in notificationManager.activeNotifications) {
                    val isCallChannel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        sbn.notification?.channelId == CALL_CHANNEL_ID
                    } else {
                        sbn.notification?.category == NotificationCompat.CATEGORY_CALL
                    }
                    if (isCallChannel || sbn.id == LEGACY_DART_CALL_ID) {
                        if (sbn.tag != null) {
                            notificationManager.cancel(sbn.tag, sbn.id)
                        } else {
                            notificationManager.cancel(sbn.id)
                        }
                    }
                }
            } catch (_: Exception) {}
        }
    }

    fun showMissedCall(context: Context, data: Map<String, String>) {
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            AegisNativeBridge.debugLog(context, TAG, "Notifikasi aplikasi dinonaktifkan di level OS.")
            return
        }

        createChannels(context)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = notificationManager.getNotificationChannel(MISSED_CALL_CHANNEL_ID)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                AegisNativeBridge.debugLog(context, TAG, "Saluran panggilan tak terjawab dimatikan di setelan OS.")
                return
            }
        }

        val callId = data["callId"] ?: data["call_id"] ?: ""
        val roomId = data["roomId"] ?: data["room_id"] ?: ""
        val callerId = data["callerId"] ?: data["caller_id"] ?: ""
        val callType = data["callType"] ?: "voice"
        val isVideo = callType.equals("video", ignoreCase = true)
        val typeLabel = if (isVideo) "Panggilan video" else "Panggilan suara"
        val missedTitle = if (isVideo) "Panggilan video tak terjawab" else "Panggilan suara tak terjawab"

        // Gerbang Senyap Per-Ruang (Keputusan Terkunci 3): membungkam panggilan tak terjawab
        // saat terbuka maupun terkunci, kedua sesi PIN, dan mengalahkan saklar global.
        if (AegisNativeBridge.isRoomMuted(context, roomId)) {
            AegisNativeBridge.debugLog(context, TAG, "Ruang dibisukan oleh pengguna. Lewati notifikasi panggilan tak terjawab.")
            return
        }

        val isAppLocked = AegisNativeBridge.isAppLocked(context)
        if (isAppLocked && !AegisNativeBridge.isLockedNotificationsEnabled(context)) {
            return
        }
        val isVaultLocked = isAppLocked || AegisNativeBridge.isRoomVaultLocked(context, roomId, callerId)
        val callerName = if (isVaultLocked) {
            "Mekaar"
        } else {
            AegisNativeBridge.resolveRoomName(context, roomId)
                ?: AegisNativeBridge.resolveSenderName(context, callerId)
                ?: "Mekaar"
        }

        val notificationId = getMissedCallNotificationId(callId)

        val contentIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_VIEW_ROOM"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("roomId", roomId)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            contentIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val isGenericMissed = isVaultLocked || callerName == "Mekaar"
        val builder = NotificationCompat.Builder(context, MISSED_CALL_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle(if (isGenericMissed) "Mekaar" else missedTitle)
            .setContentText(if (isGenericMissed) "Mekaar" else "$callerName ($typeLabel)")
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setCategory(NotificationCompat.CATEGORY_MISSED_CALL)
            .setVisibility(
                if (isVaultLocked) {
                    NotificationCompat.VISIBILITY_SECRET
                } else {
                    NotificationCompat.VISIBILITY_PRIVATE
                }
            )
            .setColor(0xFFFF3B30.toInt())
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)

        // NU-06: Tombol "Panggil balik" langsung panggilan keluar (non-vault saja)
        if (!isVaultLocked && roomId.isNotEmpty() && callerId.isNotEmpty()) {
            val callbackIntent = Intent(context, MainActivity::class.java).apply {
                action = "com.mekaar.mekaar_chat.ACTION_CALLBACK_CALL"
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra("roomId", roomId)
                putExtra("callerId", callerId)
                putExtra("callerName", callerName)
                putExtra("callType", callType)
                putExtra("callAction", "callback")
                putExtra("missedNotificationId", notificationId)
                AegisNativeBridge.attachIntentNonce(context, this)
            }
            val callbackPendingIntent = PendingIntent.getActivity(
                context,
                notificationId + 3,
                callbackIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(
                R.drawable.ic_notif_call,
                "Panggil balik",
                callbackPendingIntent
            )
        }

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, builder.build())
    }

    fun buildOngoingCallNotification(
        context: Context,
        callId: String,
        roomId: String,
        rawCallerName: String,
        callType: String,
        connectedAtEpochMs: Long,
        useCallStyle: Boolean,
        peerId: String = "",
        isVaulted: Boolean = false,
    ): android.app.Notification {
        createChannels(context)

        val isVideo = callType.equals("video", ignoreCase = true)
        val isAppLocked = AegisNativeBridge.isAppLocked(context)
        val isVaultLocked =
            isAppLocked ||
                isVaulted ||
                AegisNativeBridge.isRoomVaultLocked(context, roomId, peerId)
        val displayName = if (isVaultLocked) {
            "Mekaar"
        } else {
            val resolvedRoom = AegisNativeBridge.resolveRoomName(context, roomId)
            when {
                !resolvedRoom.isNullOrBlank() -> resolvedRoom
                rawCallerName.isNotBlank() -> rawCallerName
                else -> "Mekaar"
            }
        }
        val statusText = when {
            connectedAtEpochMs > 0L && isVideo -> "Panggilan video berlangsung"
            connectedAtEpochMs > 0L -> "Panggilan suara berlangsung"
            isVideo -> "Menghubungkan panggilan video..."
            else -> "Menghubungkan panggilan suara..."
        }

        // Ketuk notifikasi → kembali ke layar panggilan penuh
        val returnIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_RETURN_TO_CALL"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("callId", callId)
            putExtra("roomId", roomId)
            putExtra("callType", callType)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val returnPendingIntent = PendingIntent.getActivity(
            context,
            ONGOING_CALL_NOTIFICATION_ID + 1,
            returnIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // Tombol "Akhiri" → hentikan service & hangup lewat MainActivity
        val hangupIntent = Intent(context, MekaarCallActionReceiver::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_HANGUP_ONGOING_CALL"
            putExtra("callId", callId)
            putExtra("roomId", roomId)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val hangupPendingIntent = PendingIntent.getBroadcast(
            context,
            ONGOING_CALL_NOTIFICATION_ID + 2,
            hangupIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(context, ONGOING_CALL_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notif_call)
            .setContentTitle(displayName)
            .setContentText(statusText)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setColor(0xFF136CFC.toInt())
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setContentIntent(returnPendingIntent)
            .setVisibility(
                if (isVaultLocked) {
                    NotificationCompat.VISIBILITY_SECRET
                } else {
                    NotificationCompat.VISIBILITY_PUBLIC
                }
            )

        if (connectedAtEpochMs > 0L) {
            builder.setWhen(connectedAtEpochMs)
            builder.setShowWhen(true)
            builder.setUsesChronometer(true)
        }

        if (useCallStyle) {
            val person = Person.Builder()
                .setName(displayName)
                .setImportant(true)
                .build()
            builder.setStyle(
                NotificationCompat.CallStyle.forOngoingCall(
                    person,
                    hangupPendingIntent
                ).setIsVideo(isVideo)
            )
        } else {
            builder.addAction(
                R.drawable.ic_notif_call,
                "Akhiri",
                hangupPendingIntent
            )
        }

        return builder.build()
    }

    fun cancelOngoingCall(context: Context) {
        try {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.cancel(ONGOING_CALL_NOTIFICATION_ID)
        } catch (_: Exception) {}
    }
}
