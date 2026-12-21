package com.mekaar.mekaar_chat

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.Typeface
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.graphics.drawable.IconCompat
import org.json.JSONArray
import org.json.JSONObject

object MekaarMessageNotificationManager {
    private const val TAG = "MekaarMsgNotif"
    const val MESSAGE_CHANNEL_ID = "mekaar_message_channel_v3"
    const val GROUP_MESSAGE_CHANNEL_ID = "mekaar_group_message_channel_v1"
    private const val GROUP_KEY_MESSAGES = "mekaar_messages"
    private const val SUMMARY_NOTIFICATION_ID = 900001
    private const val PREFS_UNREAD_STATE = "mekaar_notif_unread_state"
    private const val KEY_ROOMS_STATE = "rooms_json"
    private const val MAX_MESSAGES_PER_ROOM = 5
    private const val AVATAR_BITMAP_PX = 128

    private data class QueuedSnippet(
        val sender: String,
        val text: String,
        val ts: Long
    )

    private data class RoomNotifState(
        val roomId: String,
        val isVault: Boolean,
        val count: Int,
        val title: String,
        val items: List<QueuedSnippet>
    )

    fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            try {
                notificationManager.deleteNotificationChannel("mekaar_message_channel_v2")
                notificationManager.deleteNotificationChannel("mekaar_message_channel")
            } catch (_: Exception) {}

            val soundUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
            val audioAttributes = AudioAttributes.Builder()
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_COMMUNICATION_INSTANT)
                .build()

            val personalChannel = NotificationChannel(
                MESSAGE_CHANNEL_ID,
                "Pesan Mekaar",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Saluran notifikasi pesan masuk pribadi"
                setSound(soundUri, audioAttributes)
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 250, 250, 250)
                enableLights(true)
                lightColor = 0xFF136CFC.toInt()
                lockscreenVisibility = NotificationCompat.VISIBILITY_PRIVATE
            }
            notificationManager.createNotificationChannel(personalChannel)

            val groupChannel = NotificationChannel(
                GROUP_MESSAGE_CHANNEL_ID,
                "Pesan Grup Mekaar",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Saluran notifikasi obrolan grup"
                setSound(soundUri, audioAttributes)
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 250, 250, 250)
                enableLights(true)
                lightColor = 0xFF136CFC.toInt()
                lockscreenVisibility = NotificationCompat.VISIBILITY_PRIVATE
            }
            notificationManager.createNotificationChannel(groupChannel)
        }
    }

    private fun getMessageNotificationId(roomId: String?): Int {
        val effectiveKey = if (!roomId.isNullOrEmpty()) "room_$roomId" else "mekaar_msg"
        val rawId = Math.abs(effectiveKey.hashCode()) % (1 shl 31)
        return if (rawId == 0) 1 else rawId
    }

    private fun composeBodyFromMsgType(msgType: String?): String {
        return when (msgType?.lowercase()) {
            "image" -> "📷 Gambar"
            "video" -> "🎥 Video"
            "audio", "voice" -> "🎵 Pesan Suara"
            "file", "document" -> "📄 Dokumen"
            "location" -> "📍 Lokasi"
            else -> "Pesan baru masuk"
        }
    }

    private fun cropToCircle(source: Bitmap): Bitmap {
        val size = AVATAR_BITMAP_PX
        val output = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(output)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val radius = size / 2f
        canvas.drawCircle(radius, radius, radius, paint)
        paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)

        val srcSize = minOf(source.width, source.height).coerceAtLeast(1)
        val left = (source.width - srcSize) / 2
        val top = (source.height - srcSize) / 2
        val srcRect = Rect(left, top, left + srcSize, top + srcSize)
        val dstRect = Rect(0, 0, size, size)
        canvas.drawBitmap(source, srcRect, dstRect, paint)
        return output
    }

    private fun createInitialBitmap(displayName: String): Bitmap {
        val size = AVATAR_BITMAP_PX
        val output = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(output)

        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF136CFC.toInt()
        }
        val radius = size / 2f
        canvas.drawCircle(radius, radius, radius, bgPaint)

        val initial = displayName.trim().firstOrNull()?.uppercaseChar()?.toString() ?: "M"
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFFFFFFFF.toInt()
            textSize = size * 0.46f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        val textBounds = Rect()
        textPaint.getTextBounds(initial, 0, initial.length, textBounds)
        val y = radius - textBounds.exactCenterY()
        canvas.drawText(initial, radius, y, textPaint)
        return output
    }

    private fun resolveCircularAvatarBitmap(
        context: Context,
        roomId: String?,
        senderId: String?,
        displayName: String,
        preferSenderFirst: Boolean = false
    ): Bitmap {
        val keysToTry = if (preferSenderFirst) {
            listOfNotNull(
                senderId?.takeIf { it.isNotBlank() }?.let { "sender_$it" },
                roomId?.takeIf { it.isNotBlank() }?.let { "room_$it" }
            )
        } else {
            listOfNotNull(
                roomId?.takeIf { it.isNotBlank() }?.let { "room_$it" },
                senderId?.takeIf { it.isNotBlank() }?.let { "sender_$it" }
            )
        }

        for (key in keysToTry) {
            val raw = AegisNativeBridge.loadCachedAvatarBitmap(context, key) ?: continue
            val circular = cropToCircle(raw)
            if (raw != circular) {
                raw.recycle()
            }
            return circular
        }
        return createInitialBitmap(displayName)
    }

    private fun readAllUnreadStates(context: Context): JSONObject {
        val prefs = context.getSharedPreferences(PREFS_UNREAD_STATE, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_ROOMS_STATE, null) ?: return JSONObject()
        return try {
            JSONObject(raw)
        } catch (_: Exception) {
            JSONObject()
        }
    }

    private fun writeAllUnreadStates(context: Context, root: JSONObject) {
        context.getSharedPreferences(PREFS_UNREAD_STATE, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_ROOMS_STATE, root.toString())
            .apply()
    }

    private fun recordRoomMessage(
        context: Context,
        stateKey: String,
        isVault: Boolean,
        title: String,
        sender: String,
        snippet: String,
        timestampMs: Long
    ): RoomNotifState {
        val root = readAllUnreadStates(context)
        if (isVault) {
            // Keputusan terkunci: notifikasi Vault tanpa hitungan & tanpa nama/cuplikan tersimpan
            val obj = JSONObject().apply {
                put("isVault", true)
                put("count", 1)
                put("title", "Mekaar")
                put("items", JSONArray())
            }
            root.put(stateKey, obj)
            writeAllUnreadStates(context, root)
            return RoomNotifState(
                roomId = stateKey,
                isVault = true,
                count = 1,
                title = "Mekaar",
                items = emptyList()
            )
        }

        val existing = root.optJSONObject(stateKey)
        val prevCount = if (existing != null && !existing.optBoolean("isVault", false)) {
            existing.optInt("count", 0)
        } else {
            0
        }
        val nextCount = prevCount + 1

        val itemsList = mutableListOf<QueuedSnippet>()
        if (existing != null && !existing.optBoolean("isVault", false)) {
            val prevArr = existing.optJSONArray("items")
            if (prevArr != null) {
                for (i in 0 until prevArr.length()) {
                    val itemObj = prevArr.optJSONObject(i) ?: continue
                    itemsList.add(
                        QueuedSnippet(
                            sender = itemObj.optString("sender", title),
                            text = itemObj.optString("text", snippet),
                            ts = itemObj.optLong("ts", timestampMs)
                        )
                    )
                }
            }
        }
        itemsList.add(QueuedSnippet(sender = sender, text = snippet, ts = timestampMs))
        val trimmedItems = if (itemsList.size > MAX_MESSAGES_PER_ROOM) {
            itemsList.takeLast(MAX_MESSAGES_PER_ROOM)
        } else {
            itemsList
        }

        val itemsArr = JSONArray()
        for (it in trimmedItems) {
            itemsArr.put(
                JSONObject().apply {
                    put("sender", it.sender)
                    put("text", it.text)
                    put("ts", it.ts)
                }
            )
        }
        val obj = JSONObject().apply {
            put("isVault", false)
            put("count", nextCount)
            put("title", title)
            put("items", itemsArr)
        }
        root.put(stateKey, obj)
        writeAllUnreadStates(context, root)

        return RoomNotifState(
            roomId = stateKey,
            isVault = false,
            count = nextCount,
            title = title,
            items = trimmedItems
        )
    }

    private fun updateGroupSummary(context: Context) {
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val root = readAllUnreadStates(context)

        val keys = mutableListOf<String>()
        val iter = root.keys()
        while (iter.hasNext()) {
            keys.add(iter.next())
        }

        if (keys.size < 2) {
            notificationManager.cancel(SUMMARY_NOTIFICATION_ID)
            return
        }

        val nonVaultSummaries = mutableListOf<Pair<String, String>>()
        var nonVaultTotalMessages = 0
        var hasVaultRooms = false

        for (k in keys) {
            val obj = root.optJSONObject(k) ?: continue
            if (obj.optBoolean("isVault", false)) {
                hasVaultRooms = true
                continue
            }
            val title = obj.optString("title", "Mekaar")
            val count = obj.optInt("count", 1).coerceAtLeast(1)
            nonVaultTotalMessages += count
            val items = obj.optJSONArray("items")
            val lastItem = if (items != null && items.length() > 0) {
                items.optJSONObject(items.length() - 1)
            } else {
                null
            }
            val lastText = lastItem?.optString("text", "Pesan baru masuk") ?: "Pesan baru masuk"
            nonVaultSummaries.add(title to lastText)
        }

        val isCallActive = AegisNativeBridge.isCallActive(context)
        val isAppLocked = AegisNativeBridge.isAppLocked(context)

        if (isAppLocked || nonVaultSummaries.isEmpty()) {
            // Aplikasi terkunci atau semua ruang aktif Vault: selalu generik penuh
            // tanpa nama, tanpa cuplikan, dan tanpa hitungan pembeda sesi.
            val stealthSummaryBuilder = NotificationCompat.Builder(context, MESSAGE_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_mekaar)
                .setColor(0xFF136CFC.toInt())
                .setContentTitle("Mekaar")
                .setContentText("Pesan baru masuk")
                .setGroup(GROUP_KEY_MESSAGES)
                .setGroupSummary(true)
                .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
                .setVisibility(NotificationCompat.VISIBILITY_SECRET)
                .setAutoCancel(true)
            if (isCallActive) {
                stealthSummaryBuilder.setSilent(true)
            }
            notificationManager.notify(SUMMARY_NOTIFICATION_ID, stealthSummaryBuilder.build())
            return
        }

        val inboxStyle = NotificationCompat.InboxStyle()
        for ((title, snippet) in nonVaultSummaries.take(5)) {
            inboxStyle.addLine("$title: $snippet")
        }

        val summaryLine = if (hasVaultRooms) {
            // Jangan membocorkan keberadaan atau jumlah ruang Vault dalam teks ringkasan
            "Pesan baru masuk"
        } else {
            "$nonVaultTotalMessages pesan baru dari ${nonVaultSummaries.size} obrolan"
        }
        inboxStyle.setSummaryText(summaryLine)

        val summaryBuilder = NotificationCompat.Builder(context, MESSAGE_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setColor(0xFF136CFC.toInt())
            .setContentTitle("Mekaar")
            .setContentText(summaryLine)
            .setStyle(inboxStyle)
            .setGroup(GROUP_KEY_MESSAGES)
            .setGroupSummary(true)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(true)

        if (!hasVaultRooms) {
            summaryBuilder.setNumber(nonVaultTotalMessages)
        }
        if (isCallActive) {
            summaryBuilder.setSilent(true)
        }

        notificationManager.notify(SUMMARY_NOTIFICATION_ID, summaryBuilder.build())
    }

    fun clearUnreadState(context: Context) {
        try {
            context.getSharedPreferences(PREFS_UNREAD_STATE, Context.MODE_PRIVATE)
                .edit()
                .clear()
                .apply()
        } catch (_: Exception) {}
    }

    fun showMessageNotification(context: Context, data: Map<String, String>) {
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            AegisNativeBridge.debugLog(context, TAG, "Notifikasi dinonaktifkan di setelan sistem.")
            return
        }

        createChannel(context)

        val roomId = data["roomId"] ?: data["room_id"]
        val senderId = data["senderId"] ?: data["sender_id"]
        val msgType = data["msgType"] ?: data["msg_type"]

        // Gerbang Senyap Per-Ruang (Keputusan Terkunci 3): membungkam pesan saat
        // terbuka maupun terkunci, kedua sesi PIN, dan mengalahkan saklar global.
        if (AegisNativeBridge.isRoomMuted(context, roomId)) {
            AegisNativeBridge.debugLog(context, TAG, "Ruang dibisukan oleh pengguna. Lewati notifikasi pesan.")
            return
        }

        val isAppLocked = AegisNativeBridge.isAppLocked(context)
        if (isAppLocked && !AegisNativeBridge.isLockedNotificationsEnabled(context)) {
            return
        }

        // Gerbang 1 (Prioritas Tertinggi): Cek penyamaran Vault Terkunci atau aplikasi terkunci
        val isVaultLocked = isAppLocked || AegisNativeBridge.isRoomVaultLocked(context, roomId, senderId)

        // Tentukan status grup & nama murni dari peta lokal (mengabaikan field nama payload)
        val isGroup = !isVaultLocked && AegisNativeBridge.isGroupRoom(context, roomId)

        // Jika notifikasi grup, periksa preferensi pengguna apakah notifikasi grup aktif
        if (isGroup) {
            val sharedPrefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val groupEnabled = sharedPrefs.getBoolean("flutter.group_notifications_enabled", true)
            if (!groupEnabled) {
                AegisNativeBridge.debugLog(context, TAG, "Notifikasi grup dinonaktifkan di setelan aplikasi.")
                return
            }
        }

        val targetChannelId = if (isGroup) GROUP_MESSAGE_CHANNEL_ID else MESSAGE_CHANNEL_ID

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = notificationManager.getNotificationChannel(targetChannelId)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                AegisNativeBridge.debugLog(context, TAG, "Saluran pesan dimatikan oleh pengguna di setelan OS.")
                return
            }
        }

        val bodySnippet = composeBodyFromMsgType(msgType)
        val localRoomName = if (isVaultLocked) null else AegisNativeBridge.resolveRoomName(context, roomId)
        val localSenderName = if (isVaultLocked) null else AegisNativeBridge.resolveSenderName(context, senderId)

        val displayTitle: String
        val displayBody: String
        val senderLabel: String

        if (isVaultLocked) {
            AegisNativeBridge.debugLog(context, TAG, "Menyajikan notifikasi pesan dengan judul netral")
            displayTitle = "Mekaar"
            displayBody = "Pesan baru masuk"
            senderLabel = "Mekaar"
        } else if (isGroup && !localRoomName.isNullOrBlank()) {
            displayTitle = localRoomName
            displayBody = if (!localSenderName.isNullOrBlank()) {
                "$localSenderName: $bodySnippet"
            } else {
                bodySnippet
            }
            senderLabel = localSenderName?.takeIf { it.isNotBlank() } ?: "Anggota"
        } else if (!localRoomName.isNullOrBlank() || !localSenderName.isNullOrBlank()) {
            displayTitle = localRoomName?.takeIf { it.isNotBlank() } ?: localSenderName!!
            displayBody = bodySnippet
            senderLabel = displayTitle
        } else {
            // Fallback unmapped saat ruang/kontak belum ada di peta lokal
            displayTitle = "Mekaar"
            displayBody = "Pesan baru masuk"
            senderLabel = "Mekaar"
        }

        val nowMs = System.currentTimeMillis()
        val stateKey = roomId?.takeIf { it.isNotBlank() } ?: "mekaar_default"
        val roomState = recordRoomMessage(
            context = context,
            stateKey = stateKey,
            isVault = isVaultLocked,
            title = displayTitle,
            sender = senderLabel,
            snippet = if (isVaultLocked) "Pesan baru masuk" else bodySnippet,
            timestampMs = nowMs
        )

        val notificationId = getMessageNotificationId(roomId)

        val contentIntent = Intent(context, MainActivity::class.java).apply {
            action = "com.mekaar.mekaar_chat.ACTION_VIEW_ROOM"
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("roomId", roomId)
            putExtra("senderId", senderId)
            putExtra("senderName", if (isVaultLocked) null else localSenderName)
            putExtra("isGroup", isGroup)
            putExtra("groupName", if (isVaultLocked || !isGroup) null else localRoomName)
            AegisNativeBridge.attachIntentNonce(context, this)
        }

        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            contentIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val isCallActive = AegisNativeBridge.isCallActive(context)
        val soundUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        val builder = NotificationCompat.Builder(context, targetChannelId)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle(displayTitle)
            .setContentText(displayBody)
            .setPriority(
                if (isCallActive) {
                    NotificationCompat.PRIORITY_LOW
                } else {
                    NotificationCompat.PRIORITY_HIGH
                }
            )
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(if (isVaultLocked) NotificationCompat.VISIBILITY_SECRET else NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setColor(0xFF136CFC.toInt())
            .setGroup(GROUP_KEY_MESSAGES)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setContentIntent(pendingIntent)

        // Gerbang Prioritas Panggilan (T29-2): senyapkan total saat panggilan aktif (tetap tercatat di shade)
        if (isCallActive) {
            builder.setSilent(true)
                .setOnlyAlertOnce(true)
        } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            // Pada Android pre-O, setel suara & getar secara eksplisit (tanpa DEFAULT_ALL yang menimpa getar kustom).
            // Pada Android O+, NotificationChannel mengatur suara & getar agar tidak terjadi sinyal ganda.
            builder.setSound(soundUri)
                .setVibrate(longArrayOf(0, 250, 250, 250))
        }

        if (isVaultLocked) {
            // Vault Terkunci: tetap BigTextStyle netral, tanpa avatar, tanpa hitungan angka
            builder.setStyle(
                NotificationCompat.BigTextStyle()
                    .bigText("Pesan baru masuk")
                    .setSummaryText("Mekaar")
            )
        } else {
            val largeIconBitmap = resolveCircularAvatarBitmap(
                context = context,
                roomId = roomId,
                senderId = senderId,
                displayName = displayTitle,
                preferSenderFirst = !isGroup
            )
            val msgSenderBitmap = if (isGroup) {
                resolveCircularAvatarBitmap(
                    context = context,
                    roomId = null,
                    senderId = senderId,
                    displayName = senderLabel,
                    preferSenderFirst = true
                )
            } else {
                largeIconBitmap
            }

            builder.setLargeIcon(largeIconBitmap)
                .setNumber(roomState.count)

            if (roomState.count > 1) {
                builder.setSubText("${roomState.count} pesan baru")
            }

            val mePerson = Person.Builder()
                .setName("Anda")
                .build()
            val messagingStyle = NotificationCompat.MessagingStyle(mePerson)
                .setGroupConversation(isGroup)
            if (isGroup) {
                val convTitle = if (roomState.count > 1) {
                    "$displayTitle (${roomState.count} pesan baru)"
                } else {
                    displayTitle
                }
                messagingStyle.setConversationTitle(convTitle)
            }

            for ((index, item) in roomState.items.withIndex()) {
                val personBuilder = Person.Builder().setName(item.sender)
                if (index == roomState.items.lastIndex || !isGroup) {
                    personBuilder.setIcon(IconCompat.createWithBitmap(msgSenderBitmap))
                } else {
                    personBuilder.setIcon(IconCompat.createWithBitmap(createInitialBitmap(item.sender)))
                }
                messagingStyle.addMessage(item.text, item.ts, personBuilder.build())
            }
            builder.setStyle(messagingStyle)
        }

        // NU-04: Aksi cepat "Tandai dibaca" khusus ruang non-Vault agar privasi tetap terjaga
        if (!isVaultLocked && !roomId.isNullOrEmpty()) {
            val markReadIntent = Intent(context, MekaarMessageActionReceiver::class.java).apply {
                action = MekaarMessageActionReceiver.ACTION_MARK_READ
                putExtra("roomId", roomId)
                AegisNativeBridge.attachIntentNonce(context, this)
            }
            val markReadPendingIntent = PendingIntent.getBroadcast(
                context,
                notificationId + 1,
                markReadIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(
                R.drawable.ic_notif_check,
                "Tandai dibaca",
                markReadPendingIntent
            )
        }

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, builder.build())
        updateGroupSummary(context)
    }

    fun cancelMessageNotification(context: Context, roomId: String?) {
        val notificationId = getMessageNotificationId(roomId)
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // 1. Batalkan notifikasi berbasis integer ID tanpa tag
        notificationManager.cancel(notificationId)

        // 2. Batalkan notifikasi bertag FCM (Google Play Services default tag: "msg_$roomId")
        if (!roomId.isNullOrEmpty()) {
            notificationManager.cancel("msg_$roomId", 0)
            notificationManager.cancel("msg_$roomId", notificationId)
            notificationManager.cancel("room_$roomId", 0)
            notificationManager.cancel("room_$roomId", notificationId)
        }

        // 3. Reset counter akumulasi ruang & perbarui group summary (NU-03 & NU-13)
        val root = readAllUnreadStates(context)
        val key = roomId?.takeIf { it.isNotBlank() } ?: "mekaar_default"
        if (root.has(key)) {
            root.remove(key)
            writeAllUnreadStates(context, root)
        }
        updateGroupSummary(context)
    }

    fun cancelAllMessageNotifications(context: Context) {
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        clearUnreadState(context)
        notificationManager.cancel(SUMMARY_NOTIFICATION_ID)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                for (sbn in notificationManager.activeNotifications) {
                    val notif = sbn.notification ?: continue
                    val isMessageChannel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        notif.channelId == MESSAGE_CHANNEL_ID ||
                            notif.channelId == GROUP_MESSAGE_CHANNEL_ID ||
                            notif.category == NotificationCompat.CATEGORY_MESSAGE
                    } else {
                        notif.category == NotificationCompat.CATEGORY_MESSAGE
                    }
                    if (isMessageChannel) {
                        if (sbn.tag != null) {
                            notificationManager.cancel(sbn.tag, sbn.id)
                        } else {
                            notificationManager.cancel(sbn.id)
                        }
                    }
                }
            }
        } catch (_: Exception) {}
    }
}
