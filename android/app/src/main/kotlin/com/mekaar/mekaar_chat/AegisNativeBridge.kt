package com.mekaar.mekaar_chat

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Log
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.Executors

object AegisNativeBridge {
    private const val TAG = "AegisNativeBridge"
    private const val PREFS_VAULT = "mekaar_vault_sync"
    private const val PREFS_NAME_MAP = "mekaar_notif_name_map"
    private const val PREFS_INTENT_AUTH = "mekaar_intent_auth"
    private const val PREFS_OPAQUE_QUEUE = "mekaar_opaque_queue_v1"
    private const val KEY_OPAQUE_ENVELOPES = "envelopes_v1"
    private const val KEY_INTENT_NONCE = "in_v1"
    const val EXTRA_INTENT_NONCE = "com.mekaar.mekaar_chat.EXTRA_INTERNAL_NONCE"
    private const val KEY_HIDDEN_ROOMS = "hidden_rooms_set"
    private const val KEY_HIDDEN_CONTACTS = "hidden_contacts_set"
    private const val KEY_VAULT_UNLOCKED = "vault_unlocked"
    private const val KEY_CALL_ACTIVE = "call_active_flag"
    private const val KEY_APP_LOCKED = "app_locked_v1"
    private const val KEY_LOCKED_NOTIF_ENABLED = "locked_notif_enabled_v1"
    private const val KEY_LOCKED_NOTIF_OWNER = "locked_notif_owner_v1"
    private const val KEY_SESSION_MODE = "session_unlock_mode"
    private const val KEY_SESSION_MODE_V2 = "sm_v2"
    private const val CODE_MODE_MASTER = "0"
    private const val CODE_MODE_DECOY = "1"
    private const val CODE_MODE_DURESS = "2"
    private const val KEY_ROOM_NAMES = "room_names_json"
    private const val KEY_ROOM_IS_GROUP = "room_is_group_json"
    private const val KEY_SENDER_NAMES = "sender_names_json"
    private const val KEY_MUTED_ROOMS = "room_muted_until_json"
    private const val KEY_AVATAR_URLS = "avatar_urls_json"
    private const val AVATAR_CACHE_DIR = "mekaar_notif_avatars"
    private const val MAX_AVATAR_BYTES = 512 * 1024
    private const val AVATAR_SIZE_PX = 128
    private val avatarExecutor = Executors.newSingleThreadExecutor()

    fun isDebugBuild(context: Context): Boolean =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    fun debugLog(context: Context, tag: String, message: String) {
        if (isDebugBuild(context)) {
            Log.d(tag, message)
        }
    }

    @Volatile
    var isAppInForeground: Boolean = false
        private set

    /**
     * Memperbarui peta nama lokal (non-vault) dari Flutter untuk resolusi 0ms di background Android.
     */
    fun syncNotificationNameMap(
        context: Context,
        roomNames: Map<String, String>?,
        roomIsGroup: Map<String, Boolean>?,
        senderNames: Map<String, String>?,
        mutedRooms: Map<String, Long>? = null,
        avatarUrls: Map<String, String>? = null
    ) {
        val prefs = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
        val editor = prefs.edit()
        if (roomNames != null) {
            editor.putString(KEY_ROOM_NAMES, JSONObject(roomNames).toString())
        }
        if (roomIsGroup != null) {
            editor.putString(KEY_ROOM_IS_GROUP, JSONObject(roomIsGroup).toString())
        }
        if (senderNames != null) {
            editor.putString(KEY_SENDER_NAMES, JSONObject(senderNames).toString())
        }
        if (mutedRooms != null) {
            editor.putString(KEY_MUTED_ROOMS, JSONObject(mutedRooms).toString())
        }
        editor.apply()

        if (avatarUrls != null) {
            val appCtx = context.applicationContext
            avatarExecutor.execute {
                syncAvatarCacheSync(appCtx, avatarUrls)
            }
        }
    }

    private fun sanitizeAvatarKey(rawKey: String): String {
        return rawKey.replace(Regex("[^a-zA-Z0-9_-]"), "_")
    }

    private fun getAvatarCacheDir(context: Context): File {
        val dir = File(context.cacheDir, AVATAR_CACHE_DIR)
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    private fun syncAvatarCacheSync(context: Context, avatarUrls: Map<String, String>) {
        try {
            val prefs = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
            val prevJsonRaw = prefs.getString(KEY_AVATAR_URLS, null)
            val prevJson = try {
                if (prevJsonRaw != null) JSONObject(prevJsonRaw) else JSONObject()
            } catch (_: Exception) {
                JSONObject()
            }

            val dir = getAvatarCacheDir(context)
            val validFileNames = HashSet<String>()
            val nextUrlsJson = JSONObject()

            for ((rawKey, url) in avatarUrls) {
                if (rawKey.isBlank() || url.isBlank()) continue
                val safeKey = sanitizeAvatarKey(rawKey)
                val fileName = "$safeKey.png"
                validFileNames.add(fileName)
                nextUrlsJson.put(rawKey, url)

                val outFile = File(dir, fileName)
                val prevUrl = prevJson.optString(rawKey, "")
                if (outFile.exists() && prevUrl == url) {
                    continue
                }

                downloadAndSaveAvatar(url, outFile)
            }

            // Hapus avatar lama / kontak yang baru dipindahkan ke Vault
            dir.listFiles()?.forEach { file ->
                if (file.isFile && !validFileNames.contains(file.name)) {
                    file.delete()
                }
            }

            prefs.edit().putString(KEY_AVATAR_URLS, nextUrlsJson.toString()).apply()
        } catch (_: Exception) {}
    }

    private fun downloadAndSaveAvatar(rawUrl: String, outFile: File) {
        var conn: HttpURLConnection? = null
        try {
            val parsed = URL(rawUrl)
            if (parsed.protocol != "http" && parsed.protocol != "https") return
            conn = (parsed.openConnection() as? HttpURLConnection) ?: return
            conn.connectTimeout = 5000
            conn.readTimeout = 5000
            conn.instanceFollowRedirects = true
            if (conn.responseCode !in 200..299) return

            val buffer = ByteArrayOutputStream()
            conn.inputStream.use { input ->
                val chunk = ByteArray(8192)
                var total = 0
                while (true) {
                    val read = input.read(chunk)
                    if (read == -1) break
                    total += read
                    if (total > MAX_AVATAR_BYTES) return
                    buffer.write(chunk, 0, read)
                }
            }
            val bytes = buffer.toByteArray()
            val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return
            val scaled = if (decoded.width > AVATAR_SIZE_PX || decoded.height > AVATAR_SIZE_PX) {
                val aspect = decoded.width.toFloat() / decoded.height.coerceAtLeast(1)
                val (tw, th) = if (aspect >= 1f) {
                    AVATAR_SIZE_PX to (AVATAR_SIZE_PX / aspect).toInt().coerceAtLeast(1)
                } else {
                    (AVATAR_SIZE_PX * aspect).toInt().coerceAtLeast(1) to AVATAR_SIZE_PX
                }
                Bitmap.createScaledBitmap(decoded, tw, th, true).also {
                    if (it != decoded) decoded.recycle()
                }
            } else {
                decoded
            }
            FileOutputStream(outFile).use { fos ->
                scaled.compress(Bitmap.CompressFormat.PNG, 90, fos)
            }
            scaled.recycle()
        } catch (_: Exception) {
        } finally {
            conn?.disconnect()
        }
    }

    /**
     * Memuat bitmap avatar non-Vault dari cache disk secara 0ms.
     */
    fun loadCachedAvatarBitmap(context: Context, key: String): Bitmap? {
        if (key.isBlank()) return null
        return try {
            val dir = File(context.cacheDir, AVATAR_CACHE_DIR)
            if (!dir.exists()) return null
            val file = File(dir, "${sanitizeAvatarKey(key)}.png")
            if (!file.exists() || !file.isFile) return null
            BitmapFactory.decodeFile(file.absolutePath)
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Menghapus seluruh bitmap avatar cache lokal (logout / mode duress).
     */
    fun clearAvatarCache(context: Context) {
        try {
            val dir = File(context.cacheDir, AVATAR_CACHE_DIR)
            if (dir.exists()) {
                dir.deleteRecursively()
            }
        } catch (_: Exception) {}
    }

    /**
     * Memeriksa apakah ruang dibisukan (permanen: 0L, atau berjangka: > nowMs).
     */
    fun isRoomMuted(
        context: Context,
        roomId: String?,
        nowMs: Long = System.currentTimeMillis()
    ): Boolean {
        if (roomId.isNullOrEmpty()) return false
        return try {
            val raw = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
                .getString(KEY_MUTED_ROOMS, null) ?: return false
            val json = JSONObject(raw)
            if (!json.has(roomId)) return false
            val untilMs = json.optLong(roomId, -1L)
            untilMs == 0L || (untilMs > 0L && nowMs < untilMs)
        } catch (_: Exception) {
            false
        }
    }

    fun resolveRoomName(context: Context, roomId: String?): String? {
        if (roomId.isNullOrEmpty()) return null
        return try {
            val raw = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
                .getString(KEY_ROOM_NAMES, null) ?: return null
            val json = JSONObject(raw)
            json.optString(roomId, "").takeIf { it.isNotBlank() }
        } catch (_: Exception) {
            null
        }
    }

    fun isGroupRoom(context: Context, roomId: String?): Boolean {
        if (roomId.isNullOrEmpty()) return false
        return try {
            val raw = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
                .getString(KEY_ROOM_IS_GROUP, null) ?: return false
            val json = JSONObject(raw)
            json.optBoolean(roomId, false)
        } catch (_: Exception) {
            false
        }
    }

    fun resolveSenderName(context: Context, senderId: String?): String? {
        if (senderId.isNullOrEmpty()) return null
        return try {
            val raw = context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
                .getString(KEY_SENDER_NAMES, null) ?: return null
            val json = JSONObject(raw)
            json.optString(senderId, "").takeIf { it.isNotBlank() }
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Memperbarui status siklus hidup apakah Activity sedang di foreground.
     */
    fun setAppInForeground(inForeground: Boolean) {
        isAppInForeground = inForeground
    }

    /**
     * Menyimpan daftar room dan kontak private vault yang disinkronkan oleh Flutter.
     * Ini memungkinkan Native Receiver mendeteksi status vault tanpa menyalakan Dart Isolate (0ms).
     */
    fun syncVaultState(
        context: Context,
        hiddenRooms: List<String>?,
        hiddenContacts: List<String>?,
        isVaultUnlocked: Boolean
    ) {
        val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
        val editor = prefs.edit()
        // Saat mode duress aktif, bersihkan set tersembunyi (shouldSuppressPush duress tidak membutuhkannya)
        if (getSessionMode(context) == "duress") {
            editor.remove(KEY_HIDDEN_ROOMS)
            editor.remove(KEY_HIDDEN_CONTACTS)
            editor.putBoolean(KEY_VAULT_UNLOCKED, false)
            editor.apply()
            debugLog(context, TAG, "Sinkronisasi state native selesai (mode terbatas)")
            return
        }
        if (hiddenRooms != null) {
            editor.putStringSet(KEY_HIDDEN_ROOMS, hiddenRooms.toSet())
        }
        if (hiddenContacts != null) {
            editor.putStringSet(KEY_HIDDEN_CONTACTS, hiddenContacts.toSet())
        }
        editor.putBoolean(KEY_VAULT_UNLOCKED, isVaultUnlocked)
        editor.apply()
        debugLog(context, TAG, "Sinkronisasi state native sukses")
    }

    /**
     * Memeriksa apakah suatu ruang obrolan atau pengirim sedang berstatus Vault Terkunci.
     * Evaluasi dilakukan ketat berdasarkan himpunan room & kontak per-slot yang disinkronkan Dart
     * (tidak lagi menggunakan boolean global yang mematikan penyamaran seluruh slot lain).
     */
    fun isRoomVaultLocked(context: Context, roomId: String?, senderId: String?): Boolean {
        val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
        val hiddenRooms = prefs.getStringSet(KEY_HIDDEN_ROOMS, emptySet()) ?: emptySet()
        val hiddenContacts = prefs.getStringSet(KEY_HIDDEN_CONTACTS, emptySet()) ?: emptySet()

        if (!roomId.isNullOrEmpty() && hiddenRooms.contains(roomId)) {
            return true
        }
        if (!senderId.isNullOrEmpty() && hiddenContacts.contains(senderId)) {
            return true
        }
        return false
    }

    /**
     * Menyimpan mode unlock sesi saat ini ('master', 'decoy', atau 'duress')
     * untuk evaluasi kebijakan senyap notifikasi 0ms di background Android.
     */
    fun syncSessionMode(context: Context, mode: String?) {
        val normalized = when (mode) {
            "duress" -> "duress"
            "decoy" -> "decoy"
            else -> "master"
        }
        val opaqueCode = when (normalized) {
            "duress" -> CODE_MODE_DURESS
            "decoy" -> CODE_MODE_DECOY
            else -> CODE_MODE_MASTER
        }
        val editor = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_SESSION_MODE_V2, opaqueCode)
            .remove(KEY_SESSION_MODE)
        if (normalized == "duress") {
            editor.remove(KEY_HIDDEN_ROOMS)
            editor.remove(KEY_HIDDEN_CONTACTS)
            editor.putBoolean(KEY_VAULT_UNLOCKED, false)
            clearAvatarCache(context)
        }
        editor.apply()
        debugLog(context, TAG, "Sinkronisasi mode sesi native sukses")
    }

    fun getSessionMode(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
        val v2 = prefs.getString(KEY_SESSION_MODE_V2, null)
        if (v2 != null) {
            return when (v2) {
                CODE_MODE_DURESS -> "duress"
                CODE_MODE_DECOY -> "decoy"
                else -> "master"
            }
        }
        val raw = prefs.getString(KEY_SESSION_MODE, "master")
        return when (raw) {
            "duress" -> "duress"
            "decoy" -> "decoy"
            else -> "master"
        }
    }

    /**
     * Menyimpan / membaca bendera status panggilan aktif untuk meredam
     * notifikasi pesan latar belakang saat panggilan berlangsung (T29-2).
     */
    fun syncCallActive(context: Context, active: Boolean) {
        context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_CALL_ACTIVE, active)
            .apply()
    }

    fun isCallActive(context: Context): Boolean {
        return context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .getBoolean(KEY_CALL_ACTIVE, false)
    }

    fun syncAppLocked(context: Context, locked: Boolean) {
        context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_APP_LOCKED, locked)
            .apply()
        if (locked) {
            MekaarMessageNotificationManager.clearUnreadState(context)
            try {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
                nm.cancelAll()
            } catch (_: Exception) {}
        }
    }

    fun isAppLocked(context: Context): Boolean {
        return context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .getBoolean(KEY_APP_LOCKED, false)
    }

    fun syncLockedNotificationsEnabled(
        context: Context,
        enabled: Boolean,
        userId: String? = null
    ) {
        val editor = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE).edit()
        if (userId.isNullOrBlank()) {
            editor.remove(KEY_LOCKED_NOTIF_OWNER)
            editor.putBoolean(KEY_LOCKED_NOTIF_ENABLED, true)
        } else {
            editor.putString(KEY_LOCKED_NOTIF_OWNER, userId)
            editor.putBoolean(KEY_LOCKED_NOTIF_ENABLED, enabled)
        }
        editor.apply()
    }

    fun isLockedNotificationsEnabled(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
        val owner = prefs.getString(KEY_LOCKED_NOTIF_OWNER, null)
        if (owner.isNullOrBlank()) {
            return true
        }
        return prefs.getBoolean(KEY_LOCKED_NOTIF_ENABLED, true)
    }

    /**
     * Menyimpan amplop push pesan buram (kontrak D-17: tanpa nama, tanpa isi plaintext,
     * tanpa label sesi/vault) saat aplikasi terkunci & saklar notifikasi terkunci Nonaktif.
     */
    fun enqueueOpaquePushEnvelope(context: Context, data: Map<String, String>) {
        try {
            val prefs = context.getSharedPreferences(PREFS_OPAQUE_QUEUE, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_OPAQUE_ENVELOPES, null)
            val arr = if (!raw.isNullOrBlank()) org.json.JSONArray(raw) else org.json.JSONArray()

            val envelopeId = data["messageId"] ?: data["id"] ?: java.util.UUID.randomUUID().toString()
            for (i in 0 until arr.length()) {
                val existing = arr.optJSONObject(i)
                if (existing != null && existing.optString("envelope_id") == envelopeId) {
                    return
                }
            }

            val senderChain = data["senderId"] ?: data["sender_id"] ?: "unknown"
            val msgIndex = (data["messageIndex"] ?: data["message_index"])?.toIntOrNull() ?: 0
            val ciphertext = data["ciphertext"] ?: data["encryptedPayload"] ?: data["encrypted_payload"] ?: ""

            val obj = JSONObject().apply {
                put("envelope_id", envelopeId)
                put("received_at_ms", System.currentTimeMillis())
                put("sender_chain_key", senderChain)
                put("message_index", msgIndex)
                put("ciphertext_b64", ciphertext)
            }
            arr.put(obj)
            prefs.edit().putString(KEY_OPAQUE_ENVELOPES, arr.toString()).apply()
        } catch (_: Exception) {}
    }

    fun consumeOpaquePushEnvelopes(context: Context): String {
        return try {
            val prefs = context.getSharedPreferences(PREFS_OPAQUE_QUEUE, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_OPAQUE_ENVELOPES, null) ?: "[]"
            prefs.edit().remove(KEY_OPAQUE_ENVELOPES).apply()
            raw
        } catch (_: Exception) {
            "[]"
        }
    }

    /**
     * Menghapus seluruh state native (vault sync & peta nama notifikasi) saat logout/hapus akun.
     */
    fun clearAllNativeState(context: Context) {
        context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .apply()
        context.getSharedPreferences(PREFS_NAME_MAP, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .apply()
        clearAvatarCache(context)
        MekaarMessageNotificationManager.clearUnreadState(context)
        debugLog(context, TAG, "Seluruh state native dibersihkan")
    }

    /**
     * Kebijakan Opsi 2:
     * - duress: senyap total 100% untuk semua notifikasi UI (kecuali device_command).
     * - decoy: bungkam panggilan, pesan, & SOS kontak Vault saja; panggilan/pesan/SOS non-Vault tetap normal.
     * - master: izinkan semua.
     */
    fun shouldSuppressPush(
        context: Context,
        type: String,
        roomId: String?,
        senderId: String?
    ): Boolean {
        if (isAppLocked(context)) {
            if (type == "sos" || type == "sos_ended" || type == "device_command") {
                return false
            }
            if (type == "message" || type == "call") {
                return !isLockedNotificationsEnabled(context)
            }
            return false
        }
        val mode = getSessionMode(context)
        if (mode == "duress") {
            return type != "device_command"
        }
        if (mode == "decoy") {
            return when (type) {
                "call" -> isRoomVaultLocked(context, roomId, senderId)
                "message", "sos" -> isRoomVaultLocked(context, roomId, senderId)
                else -> false
            }
        }
        return false
    }

    /**
     * Menghasilkan / membaca nonce internal 32-byte per-instalasi untuk mengautentikasi
     * intent aksi kustom PendingIntent notifikasi internal (P-08).
     */
    fun getOrCreateIntentNonce(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_INTENT_AUTH, Context.MODE_PRIVATE)
        val existing = prefs.getString(KEY_INTENT_NONCE, null)
        if (!existing.isNullOrBlank() && existing.length == 64) {
            return existing
        }
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        val hex = bytes.joinToString("") { "%02x".format(it) }
        prefs.edit().putString(KEY_INTENT_NONCE, hex).apply()
        return hex
    }

    fun attachIntentNonce(context: Context, intent: Intent): Intent {
        intent.putExtra(EXTRA_INTENT_NONCE, getOrCreateIntentNonce(context))
        return intent
    }

    fun verifyIntentNonce(context: Context, intent: Intent?): Boolean {
        val provided = intent?.getStringExtra(EXTRA_INTENT_NONCE) ?: return false
        if (provided.isBlank()) return false
        val expected = getOrCreateIntentNonce(context)
        return MessageDigest.isEqual(
            provided.toByteArray(Charsets.UTF_8),
            expected.toByteArray(Charsets.UTF_8)
        )
    }
}
