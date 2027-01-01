package com.mekaar.mekaar_chat

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

object AegisNativeBridge {
    private const val TAG = "AegisNativeBridge"
    private const val PREFS_VAULT = "mekaar_vault_sync"
    private const val PREFS_NAME_MAP = "mekaar_notif_name_map"
    private const val PREFS_INTENT_AUTH = "mekaar_intent_auth"
    private const val LEGACY_PREFS_OPAQUE_QUEUE = "mekaar_opaque_queue_v1"
    private const val LEGACY_KEY_OPAQUE_ENVELOPES = "envelopes_v1"
    private const val PREFS_OPAQUE_STAGING_ENC = "mekaar_opaque_staging_enc_v1"
    private const val KEY_OPAQUE_ENC_BLOB = "blob_v1"
    private const val OPAQUE_KEYSTORE_ALIAS = "mekaar_opaque_staging_key_v1"
    private const val OPAQUE_TTL_MS = 7L * 24L * 60L * 60L * 1000L
    private const val OPAQUE_MAX_ENVELOPES = 1000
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
            editor.putBoolean("vault_synced", false)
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
        // Fail-closed: tandai vault_synced=true HANYA bila kedua daftar lengkap;
        // sinkronisasi parsial mereset ke false agar tidak memakai status lama.
        if (hiddenRooms != null && hiddenContacts != null) {
            editor.putBoolean("vault_synced", true)
        } else {
            editor.putBoolean("vault_synced", false)
        }
        editor.putBoolean(KEY_VAULT_UNLOCKED, isVaultUnlocked)
        editor.apply()
        debugLog(context, TAG, "Sinkronisasi state native sukses")
    }

    private const val KEY_PENDING_BUSY_CALL_IDS = "pending_busy_call_ids"
    private const val KEY_PENDING_BUSY_CALL_QUEUE_JSON = "pending_busy_call_queue_v2"
    private val busyQueueLock = Any()

    fun enqueuePendingBusyCallId(context: Context, callId: String?) {
        val clean = callId?.trim().orEmpty()
        if (clean.isEmpty()) return
        synchronized(busyQueueLock) {
            try {
                val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                val nowMs = System.currentTimeMillis()
                val existingRaw = prefs.getString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, null)
                val legacy = prefs.getStringSet(KEY_PENDING_BUSY_CALL_IDS, emptySet())
                var updatedJson = existingRaw
                if (!legacy.isNullOrEmpty()) {
                    for (legacyId in legacy) {
                        updatedJson = CallNativeQueuePolicy.enqueue(updatedJson, legacyId, nowMs)
                    }
                }
                updatedJson = CallNativeQueuePolicy.enqueue(updatedJson, clean, nowMs)
                prefs.edit()
                    .putString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, updatedJson)
                    .remove(KEY_PENDING_BUSY_CALL_IDS)
                    .commit()
            } catch (_: Exception) {}
        }
    }

    fun peekPendingBusyCallIds(context: Context): List<String> {
        synchronized(busyQueueLock) {
            return try {
                val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                val nowMs = System.currentTimeMillis()
                val existingRaw = prefs.getString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, null)
                val legacy = prefs.getStringSet(KEY_PENDING_BUSY_CALL_IDS, emptySet())
                var mergedJson = existingRaw
                if (!legacy.isNullOrEmpty()) {
                    for (legacyId in legacy) {
                        mergedJson = CallNativeQueuePolicy.enqueue(mergedJson, legacyId, nowMs)
                    }
                    prefs.edit()
                        .putString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, mergedJson)
                        .remove(KEY_PENDING_BUSY_CALL_IDS)
                        .commit()
                } else if (existingRaw != null) {
                    val pruned = CallNativeQueuePolicy.encodeEntries(
                        CallNativeQueuePolicy.parseEntries(existingRaw, nowMs)
                    )
                    if (pruned != existingRaw) {
                        prefs.edit().putString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, pruned).commit()
                        mergedJson = pruned
                    }
                }
                CallNativeQueuePolicy.peekIds(mergedJson, nowMs)
            } catch (_: Exception) {
                emptyList()
            }
        }
    }

    fun ackPendingBusyCallIds(context: Context, callIds: Collection<String>): Boolean {
        if (callIds.isEmpty()) return true
        synchronized(busyQueueLock) {
            return try {
                val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                val nowMs = System.currentTimeMillis()
                val existingRaw = prefs.getString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, null)
                val remaining = CallNativeQueuePolicy.ackIds(existingRaw, callIds, nowMs)
                prefs.edit()
                    .putString(KEY_PENDING_BUSY_CALL_QUEUE_JSON, remaining)
                    .remove(KEY_PENDING_BUSY_CALL_IDS)
                    .commit()
            } catch (_: Exception) {
                false
            }
        }
    }

    fun consumePendingBusyCallIds(context: Context): List<String> {
        synchronized(busyQueueLock) {
            val ids = peekPendingBusyCallIds(context)
            if (ids.isNotEmpty()) {
                ackPendingBusyCallIds(context, ids)
            }
            return ids
        }
    }

    /**
     * Memeriksa apakah suatu ruang obrolan atau pengirim sedang berstatus Vault Terkunci.
     * Evaluasi dilakukan ketat berdasarkan himpunan room & kontak per-slot yang disinkronkan Dart
     * (tidak lagi menggunakan boolean global yang mematikan penyamaran seluruh slot lain).
     */
    fun isRoomVaultLocked(context: Context, roomId: String?, senderId: String?): Boolean {
        return try {
            val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            if (!prefs.getBoolean("vault_synced", false)) {
                return true
            }
            val hiddenRooms = prefs.getStringSet(KEY_HIDDEN_ROOMS, emptySet()) ?: emptySet()
            val hiddenContacts = prefs.getStringSet(KEY_HIDDEN_CONTACTS, emptySet()) ?: emptySet()

            if (!roomId.isNullOrEmpty() && hiddenRooms.contains(roomId)) {
                return true
            }
            if (!senderId.isNullOrEmpty() && hiddenContacts.contains(senderId)) {
                return true
            }
            false
        } catch (_: Exception) {
            true
        }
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
            editor.putBoolean("vault_synced", false)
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

    fun cancelNonSosNotifications(context: Context) {
        MekaarMessageNotificationManager.clearUnreadState(context)
        MekaarCallNotificationManager.cancelIncomingCall(context, null)
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.M) {
                for (sbn in nm.activeNotifications) {
                    val channelId = sbn.notification?.channelId
                    val isSosChannel = channelId == MekaarSosNotificationManager.SOS_CHANNEL_ID ||
                        channelId == "sos_alerts_channel_v2"
                    val isSosId = sbn.id == 999 || (sbn.id in 60001..(60001 + 0x7FFF))
                    val isOngoingCall = isCallActive(context) &&
                        (sbn.id == MekaarCallNotificationManager.ONGOING_CALL_NOTIFICATION_ID ||
                            channelId == MekaarCallNotificationManager.ONGOING_CALL_CHANNEL_ID)
                    if (!isSosChannel && !isSosId && !isOngoingCall) {
                        nm.cancel(sbn.tag, sbn.id)
                    }
                }
            } else {
                nm.cancel(900001)
                nm.cancel(7001)
            }
        } catch (_: Exception) {}
    }

    fun syncAppLocked(context: Context, locked: Boolean) {
        context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_APP_LOCKED, locked)
            .apply()
        if (locked) {
            cancelNonSosNotifications(context)
        }
    }

    fun isAppLocked(context: Context): Boolean {
        return context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            .getBoolean(KEY_APP_LOCKED, true)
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
        if (!userId.isNullOrBlank() && !enabled && isAppLocked(context)) {
            cancelNonSosNotifications(context)
        }
    }

    fun isLockedNotificationsEnabled(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
        val owner = prefs.getString(KEY_LOCKED_NOTIF_OWNER, null)
        if (owner.isNullOrBlank()) {
            return true
        }
        return prefs.getBoolean(KEY_LOCKED_NOTIF_ENABLED, true)
    }

    private fun getOrCreateOpaqueStagingKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = ks.getKey(OPAQUE_KEYSTORE_ALIAS, null) as? SecretKey
        if (existing != null) return existing
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                OPAQUE_KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    private fun encryptOpaqueJson(plain: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateOpaqueStagingKey())
        val iv = cipher.iv
        val ct = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
        val combined = ByteArray(iv.size + ct.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(ct, 0, combined, iv.size, ct.size)
        return Base64.encodeToString(combined, Base64.NO_WRAP)
    }

    private fun decryptOpaqueJson(encoded: String): String {
        val combined = Base64.decode(encoded, Base64.NO_WRAP)
        val iv = combined.copyOfRange(0, 12)
        val ct = combined.copyOfRange(12, combined.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateOpaqueStagingKey(), GCMParameterSpec(128, iv))
        val plain = cipher.doFinal(ct)
        return String(plain, Charsets.UTF_8)
    }

    private fun readAndPruneStagingArray(context: Context, nowMs: Long): org.json.JSONArray {
        val encPrefs = context.getSharedPreferences(PREFS_OPAQUE_STAGING_ENC, Context.MODE_PRIVATE)
        val encBlob = encPrefs.getString(KEY_OPAQUE_ENC_BLOB, null)
        val arr = if (!encBlob.isNullOrBlank()) {
            try {
                org.json.JSONArray(decryptOpaqueJson(encBlob))
            } catch (_: Exception) {
                org.json.JSONArray()
            }
        } else {
            org.json.JSONArray()
        }

        // Migrasi sekali-baca dari kunci polos lama bila ada; hapus hanya sesudah tulis terenkripsi sukses.
        val legacyPrefs = context.getSharedPreferences(LEGACY_PREFS_OPAQUE_QUEUE, Context.MODE_PRIVATE)
        val legacyRaw = legacyPrefs.getString(LEGACY_KEY_OPAQUE_ENVELOPES, null)
        var migratedLegacy = false
        if (!legacyRaw.isNullOrBlank()) {
            try {
                val legacyArr = org.json.JSONArray(legacyRaw)
                val seen = HashSet<String>()
                for (i in 0 until arr.length()) {
                    arr.optJSONObject(i)?.optString("message_id")?.let { if (it.isNotEmpty()) seen.add(it) }
                }
                for (i in 0 until legacyArr.length()) {
                    val item = legacyArr.optJSONObject(i) ?: continue
                    val id = item.optString("message_id").ifEmpty { item.optString("envelope_id") }
                    if (id.isEmpty() || seen.contains(id)) continue
                    seen.add(id)
                    arr.put(JSONObject().apply {
                        put("message_id", id)
                        put("room_id", item.optString("room_id", ""))
                        put("sender_id", item.optString("sender_id", item.optString("sender_chain_key", "")))
                        put("received_at_ms", item.optLong("received_at_ms", nowMs))
                    })
                }
                migratedLegacy = true
            } catch (_: Exception) {}
        }

        val cutoff = nowMs - OPAQUE_TTL_MS
        val filtered = mutableListOf<JSONObject>()
        val seenIds = HashSet<String>()
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val id = obj.optString("message_id")
            val ts = obj.optLong("received_at_ms", 0L)
            if (id.isEmpty() || ts < cutoff || seenIds.contains(id)) continue
            seenIds.add(id)
            filtered.add(obj)
        }
        filtered.sortBy { it.optLong("received_at_ms", 0L) }
        while (filtered.size > OPAQUE_MAX_ENVELOPES) {
            filtered.removeAt(0)
        }
        val out = org.json.JSONArray()
        for (item in filtered) out.put(item)

        if (migratedLegacy) {
            try {
                encPrefs.edit().putString(KEY_OPAQUE_ENC_BLOB, encryptOpaqueJson(out.toString())).commit()
                legacyPrefs.edit().remove(LEGACY_KEY_OPAQUE_ENVELOPES).apply()
            } catch (_: Exception) {}
        }
        return out
    }

    /**
     * Menyimpan amplop referensi buram terenkripsi Android Keystore (Kontrak A:
     * message_id/room_id/sender_id/received_at_ms) tanpa nama, isi plaintext,
     * maupun label sesi/vault.
     */
    @Synchronized
    fun enqueueOpaquePushEnvelope(context: Context, data: Map<String, String>) {
        try {
            val nowMs = System.currentTimeMillis()
            val arr = readAndPruneStagingArray(context, nowMs)
            val messageId = data["messageId"] ?: data["id"] ?: return
            for (i in 0 until arr.length()) {
                val existing = arr.optJSONObject(i)
                if (existing != null && existing.optString("message_id") == messageId) {
                    return
                }
            }
            val roomId = data["roomId"] ?: data["room_id"] ?: ""
            val senderId = data["senderId"] ?: data["sender_id"] ?: ""
            arr.put(JSONObject().apply {
                put("message_id", messageId)
                put("room_id", roomId)
                put("sender_id", senderId)
                put("received_at_ms", nowMs)
            })
            while (arr.length() > OPAQUE_MAX_ENVELOPES) {
                arr.remove(0)
            }
            val encPrefs = context.getSharedPreferences(PREFS_OPAQUE_STAGING_ENC, Context.MODE_PRIVATE)
            encPrefs.edit().putString(KEY_OPAQUE_ENC_BLOB, encryptOpaqueJson(arr.toString())).apply()
        } catch (_: Exception) {}
    }

    @Synchronized
    fun peekOpaquePushEnvelopes(context: Context): String {
        return try {
            val nowMs = System.currentTimeMillis()
            val arr = readAndPruneStagingArray(context, nowMs)
            arr.toString()
        } catch (_: Exception) {
            "[]"
        }
    }

    @Synchronized
    fun ackOpaquePushEnvelopes(context: Context, ids: List<String>): Boolean {
        if (ids.isEmpty()) return true
        return try {
            val nowMs = System.currentTimeMillis()
            val ackSet = ids.toSet()
            val arr = readAndPruneStagingArray(context, nowMs)
            val remaining = org.json.JSONArray()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("message_id")
                if (!ackSet.contains(id)) {
                    remaining.put(obj)
                }
            }
            val encPrefs = context.getSharedPreferences(PREFS_OPAQUE_STAGING_ENC, Context.MODE_PRIVATE)
            encPrefs.edit().putString(KEY_OPAQUE_ENC_BLOB, encryptOpaqueJson(remaining.toString())).apply()
            true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Menghapus seluruh state native (vault sync, peta nama, & staging antrean buram) saat logout/hapus akun.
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
        context.getSharedPreferences(PREFS_OPAQUE_STAGING_ENC, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .apply()
        context.getSharedPreferences(LEGACY_PREFS_OPAQUE_QUEUE, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .apply()
        context.getSharedPreferences(MekaarCallActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()
        context.getSharedPreferences(MekaarMessageActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()
        clearAvatarCache(context)
        MekaarMessageNotificationManager.clearUnreadState(context)
        debugLog(context, TAG, "Seluruh state native dibersihkan")
    }

    /**
     * Kebijakan Notifikasi Terkunci (Keputusan Terkunci 21 Desember 2026):
     * - duress: senyap total 100% untuk semua notifikasi UI (kecuali device_command).
     * - Senyapkan per ruang membungkam pesan & panggilan (terbuka/terkunci, kedua sesi PIN).
     * - Saat aplikasi terkunci: evaluasi saklar global SEBELUM penekanan vault sesi PIN kedua,
     *   sehingga kontak vault dan non-vault identik generik penuh sesudah PIN utama maupun kedua.
     * - Saat aplikasi terbuka di sesi decoy (PIN kedua): bungkam kontak Vault saja.
     */
    fun shouldSuppressPush(
        context: Context,
        type: String,
        roomId: String?,
        senderId: String?
    ): Boolean {
        val mode = getSessionMode(context)
        if (mode == "duress") {
            return type != "device_command"
        }
        // Keputusan Terkunci 3: "Senyapkan" membungkam pesan dan panggilan masuk
        // (terbuka/terkunci, kedua sesi PIN, mengalahkan saklar global). SOS tetap lolos.
        if ((type == "message" || type == "call") && isRoomMuted(context, roomId)) {
            return true
        }
        // Evaluasi keadaan terkunci SEBELUM penekanan vault decoy (tanpa sidik jari sesi PIN).
        if (isAppLocked(context)) {
            if (type == "sos" ||
                type == "sos_ended" ||
                type == "trip_confirm" ||
                type == "trip_delayed" ||
                type == "device_command") {
                return false
            }
            if (type == "message" || type == "call") {
                return !isLockedNotificationsEnabled(context)
            }
            return true
        }
        if (mode == "decoy") {
            val suppressForVault = when (type) {
                "call" -> isRoomVaultLocked(context, roomId, senderId)
                "message", "sos" -> isRoomVaultLocked(context, roomId, senderId)
                else -> false
            }
            if (suppressForVault) {
                return true
            }
        }
        if (type != "call" &&
            type != "message" &&
            type != "sos" &&
            type != "sos_ended" &&
            type != "trip_confirm" &&
            type != "trip_delayed" &&
            type != "device_command") {
            return true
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
