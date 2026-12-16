package com.mekaar.mekaar_chat

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import androidx.core.app.NotificationCompat

object MekaarSosNotificationManager {
    const val SOS_CHANNEL_ID = "mekaar_sos_channel_v2"
    private const val SOS_NOTIFICATION_BASE_ID = 60001

    fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            // Hapus channel SOS legacy agar hanya ada satu entri pengaturan OS (N-13)
            try {
                notificationManager.deleteNotificationChannel("mekaar_sos_channel")
            } catch (_: Exception) {}

            val sosChannel = NotificationChannel(
                SOS_CHANNEL_ID,
                "Sinyal Darurat SOS Mekaar",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Peringatan darurat instan dan alarm bahaya SOS Mekaar"
                val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
                    ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                val audioAttributes = AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .build()
                setSound(alarmUri, audioAttributes)
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 500, 200, 500, 200, 1000)
                lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                setBypassDnd(true)
            }
            notificationManager.createNotificationChannel(sosChannel)
        }
    }

    fun getSosNotificationId(sessionId: String): Int {
        return SOS_NOTIFICATION_BASE_ID + (Math.abs(sessionId.hashCode()) and 0x7FFF)
    }

    fun showSosAlert(context: Context, data: Map<String, String>) {
        createChannel(context)

        val isAppLocked = AegisNativeBridge.isAppLocked(context)
        val userId = data["userId"] ?: data["user_id"] ?: ""
        val victimName = if (isAppLocked) {
            "Mekaar"
        } else {
            AegisNativeBridge.resolveSenderName(context, userId)
                ?: data["victimName"]
                ?: data["victim_name"]
                ?: data["senderName"]
                ?: data["sender_name"]
                ?: "Seseorang"
        }
        val sessionId = data["sessionId"]
            ?: data["session_id"]
            ?: data["alertId"]
            ?: data["alert_id"]
            ?: System.currentTimeMillis().toString()
        val title = if (isAppLocked) {
            "🚨 Peringatan Darurat SOS"
        } else {
            data["title"]?.takeIf { it.isNotBlank() } ?: "🚨 DARURAT — $victimName"
        }
        val body = if (isAppLocked) {
            "Ada peringatan darurat SOS. Buka aplikasi untuk melihat detail."
        } else {
            data["body"]?.takeIf { it.isNotBlank() }
                ?: "$victimName memicu sinyal darurat SOS! Tap untuk melihat lokasi."
        }
        val lat = data["latitude"] ?: data["lat"] ?: ""
        val lng = data["longitude"] ?: data["lng"] ?: ""

        val notificationId = getSosNotificationId(sessionId)

        val contentIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_VIEW_SOS"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("sessionId", sessionId)
            putExtra("userId", userId)
            putExtra("victimName", victimName)
            putExtra("alertId", sessionId)
            putExtra("senderName", victimName)
            putExtra("lat", lat)
            putExtra("lng", lng)
            AegisNativeBridge.attachIntentNonce(context, this)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            contentIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)

        val builder = NotificationCompat.Builder(context, SOS_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setColor(0xFFE53935.toInt())
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(false)
            .setOngoing(true)
            .setContentIntent(pendingIntent)
            .setFullScreenIntent(pendingIntent, true)
            .setSound(alarmUri)
            .setVibrate(longArrayOf(0, 500, 200, 500, 200, 1000))
            .addAction(
                R.drawable.ic_notif_map_pin,
                "Lihat Lokasi",
                pendingIntent
            )

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, builder.build())
    }

    fun cancelSosAlert(context: Context, sessionId: String?) {
        if (sessionId.isNullOrEmpty()) return
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.cancel(getSosNotificationId(sessionId))
    }
}
