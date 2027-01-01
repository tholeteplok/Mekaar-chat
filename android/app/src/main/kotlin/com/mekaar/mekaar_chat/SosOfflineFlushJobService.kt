package com.mekaar.mekaar_chat

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyStore
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * JobService native Android berbasis JobScheduler (tanpa WorkManager/Room) untuk
 * mengirim antrean SOS offline langsung ke server begitu konektivitas pulih —
 * bahkan saat proses aplikasi mati (SG-10).
 *
 * Kredensial sesi disimpan sementara di brankas terenkripsi Android Keystore
 * (AES-256-GCM) dan langsung dihapus secara sinkron (`.commit()`) setelah sesi
 * SOS berhasil terkirim, kedaluwarsa, atau dibatalkan.
 */
class SosOfflineFlushJobService : JobService() {

    companion object {
        const val JOB_ID = 60998
        private const val PREFS_FLUTTER = "FlutterSharedPreferences"
        private const val KEY_PENDING_SOS = "flutter.pending_sos_queue"
        private const val PREFS_VAULT = "mekaar_sos_offline_vault"
        private const val KEY_VAULT_IV = "vault_iv"
        private const val KEY_VAULT_CT = "vault_ct"
        private const val KEY_CANCEL_EPOCH = "cancel_epoch"
        private const val KEY_CANCELLED_GENERATIONS = "cancelled_generations"
        private const val MAX_CANCELLED_GENERATIONS = 20
        private const val QUEUE_EXPIRY_MS = 30L * 60L * 1000L
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "mekaar_sos_offline_aes_key"
        private const val FLUSH_CHANNEL_ID = "mekaar_sos_offline_sync"
        private const val FLUSH_NOTIFICATION_ID = 60999
        private const val EXPIRED_NOTIFICATION_ID = 61000
        private const val FLUTTER_STRING_LIST_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu"

        private val executor = Executors.newSingleThreadExecutor()

        fun schedule(context: Context, payloadJson: String? = null) {
            if (!payloadJson.isNullOrBlank()) {
                val parsed = try {
                    JSONObject(payloadJson)
                } catch (_: Exception) {
                    return
                }
                val userId = parsed.optString("userId", "").trim()
                val generation = parsed.optString("generation", "").trim()
                val cancelEpoch = parsed.optLong("cancelEpoch", 0L)
                val pressedAtMs = parsed.optLong("pressedAtMs", System.currentTimeMillis())
                val expiresAtMs = parsed.optLong("expiresAtMs", pressedAtMs + QUEUE_EXPIRY_MS)
                val nowMs = System.currentTimeMillis()

                // Tolak penjadwalan bila tanpa pemilik, sudah di-tombstone, atau sudah kedaluwarsa.
                if (userId.isEmpty() ||
                    expiresAtMs <= nowMs ||
                    isCancelled(context, generation, cancelEpoch)
                ) {
                    return
                }
                saveEncryptedPayload(context, parsed.toString())
            }
            val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                ?: return
            val componentName = ComponentName(context, SosOfflineFlushJobService::class.java)
            val baseBuilder = JobInfo.Builder(JOB_ID, componentName)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setBackoffCriteria(15_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
            val jobInfo = try {
                baseBuilder.setPersisted(true).build()
            } catch (_: IllegalArgumentException) {
                baseBuilder.setPersisted(false).build()
            } catch (_: SecurityException) {
                baseBuilder.setPersisted(false).build()
            }
            scheduler.schedule(jobInfo)
        }

        fun cancel(context: Context, generation: String? = null, cancelEpoch: Long? = null) {
            val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            val editor = prefs.edit()
            val storedEpoch = prefs.getLong(KEY_CANCEL_EPOCH, 0L)

            if (generation.isNullOrBlank()) {
                // Global teardown cancel (logout / wipe / ganti akun): naikkan epoch
                // dan bersihkan seluruh vault + job scheduler.
                val nextEpoch = maxOf(storedEpoch + 1L, cancelEpoch ?: 0L)
                editor.putLong(KEY_CANCEL_EPOCH, nextEpoch)
                editor.remove(KEY_VAULT_IV)
                editor.remove(KEY_VAULT_CT)
                editor.commit()
                val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                scheduler?.cancel(JOB_ID)
                return
            }

            // Generation-scoped cancel: catat tombstone generasi tanpa menaikkan
            // KEY_CANCEL_EPOCH bila cancelEpoch basi (<= storedEpoch).
            var effectiveEpoch = storedEpoch
            if (cancelEpoch != null && cancelEpoch > storedEpoch) {
                effectiveEpoch = cancelEpoch
                editor.putLong(KEY_CANCEL_EPOCH, effectiveEpoch)
            }

            val updated = LinkedHashSet<String>(
                prefs.getStringSet(KEY_CANCELLED_GENERATIONS, emptySet()) ?: emptySet()
            )
            updated.remove(generation)
            updated.add(generation)
            while (updated.size > MAX_CANCELLED_GENERATIONS) {
                val first = updated.iterator().next()
                updated.remove(first)
            }
            editor.putStringSet(KEY_CANCELLED_GENERATIONS, updated)

            // P1-3: Jangan hapus vault atau batalkan job bila vault saat ini milik
            // generasi berbeda yang tidak ikut dibatalkan.
            val currentVault = loadEncryptedPayload(context)
            val keepNewerVault = if (currentVault != null) {
                val vaultGen = currentVault.optString("generation", "").trim()
                val vaultEpoch = currentVault.optLong("cancelEpoch", 0L)
                vaultGen.isNotEmpty() &&
                    vaultGen != generation &&
                    vaultEpoch >= effectiveEpoch &&
                    !updated.contains(vaultGen)
            } else {
                false
            }

            if (!keepNewerVault) {
                editor.remove(KEY_VAULT_IV)
                editor.remove(KEY_VAULT_CT)
            }
            editor.commit()

            if (!keepNewerVault) {
                val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                scheduler?.cancel(JOB_ID)
            }
        }

        private fun isCancelled(
            context: Context,
            generation: String,
            cancelEpoch: Long
        ): Boolean {
            val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            val storedEpoch = prefs.getLong(KEY_CANCEL_EPOCH, 0L)
            if (cancelEpoch < storedEpoch) {
                return true
            }
            if (generation.isNotEmpty()) {
                val cancelled = prefs.getStringSet(KEY_CANCELLED_GENERATIONS, emptySet())
                    ?: emptySet()
                if (cancelled.contains(generation)) {
                    return true
                }
            }
            return false
        }

        private fun getOrCreateSecretKey(): SecretKey {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val existing = keyStore.getKey(KEY_ALIAS, null) as? SecretKey
            if (existing != null) return existing
            val keyGenerator = KeyGenerator.getInstance(
                KeyProperties.KEY_ALGORITHM_AES,
                ANDROID_KEYSTORE
            )
            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
            keyGenerator.init(spec)
            return keyGenerator.generateKey()
        }

        private fun saveEncryptedPayload(context: Context, jsonString: String) {
            try {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, getOrCreateSecretKey())
                val cipherBytes = cipher.doFinal(jsonString.toByteArray(Charsets.UTF_8))
                val ivB64 = Base64.encodeToString(cipher.iv, Base64.NO_WRAP)
                val ctB64 = Base64.encodeToString(cipherBytes, Base64.NO_WRAP)
                context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                    .edit()
                    .putString(KEY_VAULT_IV, ivB64)
                    .putString(KEY_VAULT_CT, ctB64)
                    .commit()
            } catch (_: Exception) {}
        }

        private fun loadEncryptedPayload(context: Context): JSONObject? {
            return try {
                val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                val ivB64 = prefs.getString(KEY_VAULT_IV, null) ?: return null
                val ctB64 = prefs.getString(KEY_VAULT_CT, null) ?: return null
                val iv = Base64.decode(ivB64, Base64.NO_WRAP)
                val ct = Base64.decode(ctB64, Base64.NO_WRAP)
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, getOrCreateSecretKey(), GCMParameterSpec(128, iv))
                val plain = cipher.doFinal(ct)
                JSONObject(String(plain, Charsets.UTF_8))
            } catch (_: Exception) {
                null
            }
        }

        private fun clearEncryptedPayload(context: Context) {
            context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                .edit()
                .remove(KEY_VAULT_IV)
                .remove(KEY_VAULT_CT)
                .commit()
        }

        private fun parsePendingQueueEntries(rawValue: Any?): List<JSONObject> {
            val out = mutableListOf<JSONObject>()
            when (rawValue) {
                is Set<*> -> {
                    for (item in rawValue) {
                        val str = item as? String ?: continue
                        try {
                            out.add(JSONObject(str))
                        } catch (_: Exception) {}
                    }
                }
                is String -> {
                    if (rawValue.isBlank() || rawValue == "[]") return emptyList()
                    val jsonStr = if (rawValue.startsWith(FLUTTER_STRING_LIST_PREFIX)) {
                        try {
                            val decoded = Base64.decode(
                                rawValue.substring(FLUTTER_STRING_LIST_PREFIX.length),
                                Base64.DEFAULT
                            )
                            val ois = java.io.ObjectInputStream(java.io.ByteArrayInputStream(decoded))
                            val list = ois.readObject() as? List<*>
                            list?.forEach { item ->
                                val s = item as? String ?: return@forEach
                                try {
                                    out.add(JSONObject(s))
                                } catch (_: Exception) {}
                            }
                            return out
                        } catch (_: Exception) {
                            return emptyList()
                        }
                    } else {
                        rawValue
                    }
                    try {
                        val arr = JSONArray(jsonStr)
                        for (i in 0 until arr.length()) {
                            val elem = arr.opt(i)
                            when (elem) {
                                is JSONObject -> out.add(elem)
                                is String -> try {
                                    out.add(JSONObject(elem))
                                } catch (_: Exception) {}
                            }
                        }
                    } catch (_: Exception) {}
                }
            }
            return out
        }

        private fun parseIsoToMillis(iso: String): Long? {
            if (iso.isBlank()) return null
            val patterns = listOf(
                "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'",
                "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
                "yyyy-MM-dd'T'HH:mm:ss'Z'"
            )
            for (pattern in patterns) {
                try {
                    val sdf = SimpleDateFormat(pattern, Locale.US).apply {
                        timeZone = TimeZone.getTimeZone("UTC")
                    }
                    val parsed = sdf.parse(iso)
                    if (parsed != null) return parsed.time
                } catch (_: Exception) {}
            }
            return null
        }

        private fun encodeFlutterStringList(items: List<String>): String {
            val baos = java.io.ByteArrayOutputStream()
            java.io.ObjectOutputStream(baos).use { oos ->
                oos.writeObject(ArrayList(items))
                oos.flush()
            }
            return FLUTTER_STRING_LIST_PREFIX + Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP)
        }

        private fun formatIsoUtc(millis: Long): String {
            return SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(Date(millis))
        }
    }

    override fun onStartJob(params: JobParameters?): Boolean {
        executor.execute {
            val needsReschedule = executeFlush()
            jobFinished(params, needsReschedule)
        }
        return true
    }

    override fun onStopJob(params: JobParameters?): Boolean {
        // Hormati pembatalan/expiry: jangan reschedule buta bila tombstone aktif atau vault kosong.
        val vault = loadEncryptedPayload(applicationContext) ?: return false
        val generation = vault.optString("generation", "").trim()
        val cancelEpoch = vault.optLong("cancelEpoch", 0L)
        val pressedAtMs = vault.optLong("pressedAtMs", 0L)
        val expiresAtMs = vault.optLong("expiresAtMs", pressedAtMs + QUEUE_EXPIRY_MS)
        if (isCancelled(applicationContext, generation, cancelEpoch)) return false
        if (System.currentTimeMillis() > expiresAtMs) return false
        val prefs = applicationContext.getSharedPreferences(PREFS_FLUTTER, Context.MODE_PRIVATE)
        val entries = parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        val userId = vault.optString("userId", "").trim()
        return userId.isNotEmpty() && entries.any { entry ->
            entry.optString("userId", "").trim() == userId &&
                (generation.isEmpty() || entry.optString("generation", "").trim() == generation)
        }
    }

    /**
     * P1-3: Hapus hanya entri antrean & vault yang cocok dengan (userId, generation)
     * agar entri/akun baru yang masuk selama POST tidak ikut terhapus.
     */
    private fun clearQueueAndVaultFor(
        prefs: android.content.SharedPreferences,
        userId: String,
        generation: String,
        cancelEpoch: Long
    ) {
        val currentEntries = parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        val remaining = currentEntries.filter { entry ->
            val entryOwner = entry.optString("userId", "").trim()
            val entryGen = entry.optString("generation", "").trim()
            val entryEpoch = entry.optLong("cancelEpoch", 0L)
            if (entryOwner != userId) {
                // Pertahankan entri akun lain (ditangani guard owner Dart/native).
                return@filter entryOwner.isNotEmpty()
            }
            if (generation.isNotEmpty() && entryGen.isNotEmpty() && entryGen != generation) {
                return@filter !isCancelled(applicationContext, entryGen, entryEpoch)
            }
            false
        }
        if (remaining.isEmpty()) {
            prefs.edit().remove(KEY_PENDING_SOS).commit()
        } else {
            val encoded = encodeFlutterStringList(remaining.map { it.toString() })
            prefs.edit().putString(KEY_PENDING_SOS, encoded).commit()
        }

        val currentVault = loadEncryptedPayload(applicationContext)
        if (currentVault == null) return
        val vaultOwner = currentVault.optString("userId", "").trim()
        val vaultGen = currentVault.optString("generation", "").trim()
        val sameOwner = vaultOwner == userId
        val sameGen = generation.isEmpty() || vaultGen.isEmpty() || vaultGen == generation
        if (sameOwner && sameGen) {
            clearEncryptedPayload(applicationContext)
        }
    }

    private fun isReturnedSessionActive(responseBody: String): Boolean {
        val trimmed = responseBody.trim()
        if (trimmed.isEmpty() || trimmed == "null") return false
        return try {
            val obj = if (trimmed.startsWith("[")) {
                val arr = JSONArray(trimmed)
                if (arr.length() == 0) return false
                arr.optJSONObject(0) ?: return false
            } else {
                JSONObject(trimmed)
            }
            val id = obj.optString("id", "").trim()
            val status = obj.optString("status", "").trim()
            id.isNotEmpty() && status == "active"
        } catch (_: Exception) {
            false
        }
    }

    private fun isDispatchAllowed(
        prefs: android.content.SharedPreferences,
        userId: String,
        generation: String,
        cancelEpoch: Long,
        expiresAtMs: Long
    ): Boolean {
        if (userId.isEmpty()) return false
        if (isCancelled(applicationContext, generation, cancelEpoch)) return false
        if (System.currentTimeMillis() > expiresAtMs) return false
        val currentVault = loadEncryptedPayload(applicationContext) ?: return false
        val vaultOwner = currentVault.optString("userId", "").trim()
        val vaultGen = currentVault.optString("generation", "").trim()
        if (vaultOwner != userId) return false
        if (generation.isNotEmpty() && vaultGen != generation) return false
        val entries = parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        return entries.any { entry ->
            entry.optString("userId", "").trim() == userId &&
                (generation.isEmpty() || entry.optString("generation", "").trim() == generation)
        }
    }

    private fun executeFlush(): Boolean {
        val prefs = applicationContext.getSharedPreferences(PREFS_FLUTTER, Context.MODE_PRIVATE)
        val entries = parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        if (entries.isEmpty()) {
            clearEncryptedPayload(applicationContext)
            return false
        }

        val vault = loadEncryptedPayload(applicationContext)
        if (vault == null) {
            showFallbackReminderNotification()
            return false
        }

        val supabaseUrl = vault.optString("supabaseUrl", "").trimEnd('/')
        val anonKey = vault.optString("anonKey", "")
        val userId = vault.optString("userId", "").trim()
        val generation = vault.optString("generation", "").trim()
        val cancelEpoch = vault.optLong("cancelEpoch", 0L)
        var clientRequestId = vault.optString("clientRequestId", "").trim()
        val vaultPressedAtMs = vault.optLong("pressedAtMs", 0L)
        var expiresAtMs = vault.optLong("expiresAtMs", vaultPressedAtMs + QUEUE_EXPIRY_MS)
        var accessToken = vault.optString("accessToken", "")
        var refreshToken = vault.optString("refreshToken", "")
        var gps = vault.optBoolean("gps", true)
        var mic = vault.optBoolean("mic", false)
        var video = vault.optBoolean("video", false)
        var sosPublicKey = vault.optString("sosPublicKey", "").trim()

        // Guard tombstone awal
        if (isCancelled(applicationContext, generation, cancelEpoch)) {
            clearEncryptedPayload(applicationContext)
            return false
        }

        // Guard kepemilikan fail-closed: hanya proses entri dengan userId cocok persis.
        val matchingEntries = entries.filter {
            it.optString("userId", "").trim() == userId
        }
        if (userId.isEmpty() || matchingEntries.isEmpty()) {
            clearEncryptedPayload(applicationContext)
            return false
        }

        // Hitung waktu tekan awal (earliest) & validasi expiry 30 menit.
        val nowMs = System.currentTimeMillis()
        var earliestPressedMs: Long? = if (vaultPressedAtMs > 0L) vaultPressedAtMs else null
        for (entry in matchingEntries) {
            val parsedMs = parseIsoToMillis(entry.optString("pressed_at", ""))
            if (parsedMs != null && (earliestPressedMs == null || parsedMs < earliestPressedMs)) {
                earliestPressedMs = parsedMs
            }
            if (clientRequestId.isEmpty()) {
                clientRequestId = entry.optString("client_request_id", "").trim()
            }
            if (sosPublicKey.isEmpty()) {
                sosPublicKey = entry.optString("sos_public_key", "").trim()
            }
            gps = gps || entry.optBoolean("gps", false)
            mic = mic || entry.optBoolean("mic", false)
            video = video || entry.optBoolean("video", false)
        }
        val effectivePressedMs = earliestPressedMs ?: nowMs
        val effectiveExpiresMs = minOf(expiresAtMs, effectivePressedMs + QUEUE_EXPIRY_MS)
        expiresAtMs = effectiveExpiresMs

        if (nowMs > expiresAtMs) {
            clearQueueAndVaultFor(prefs, userId, generation, cancelEpoch)
            showExpiredSosNotification()
            return false
        }

        if (supabaseUrl.isEmpty() || anonKey.isEmpty() || accessToken.isEmpty()) {
            showFallbackReminderNotification()
            return false
        }

        val pressedAtIso = formatIsoUtc(effectivePressedMs)

        return try {
            // Recheck tombstone + queue + expiry tepat sebelum POST
            if (!isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)) {
                clearEncryptedPayload(applicationContext)
                return false
            }

            var result = dispatchSosSessionRpc(
                supabaseUrl = supabaseUrl,
                anonKey = anonKey,
                accessToken = accessToken,
                gps = gps,
                mic = mic,
                video = video,
                sosPublicKey = sosPublicKey,
                clientRequestId = clientRequestId,
                pressedAtIso = pressedAtIso
            )

            if (result.first == 401 && refreshToken.isNotEmpty()) {
                val refreshed = refreshAuthSession(supabaseUrl, anonKey, refreshToken)
                if (refreshed != null) {
                    accessToken = refreshed.first
                    if (refreshed.second.isNotEmpty()) {
                        refreshToken = refreshed.second
                    }
                    // Jangan tulis balik vault bila batal/expiry terjadi saat refresh.
                    if (!isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)) {
                        clearEncryptedPayload(applicationContext)
                        return false
                    }
                    vault.put("accessToken", accessToken)
                    vault.put("refreshToken", refreshToken)
                    saveEncryptedPayload(applicationContext, vault.toString())

                    result = dispatchSosSessionRpc(
                        supabaseUrl = supabaseUrl,
                        anonKey = anonKey,
                        accessToken = accessToken,
                        gps = gps,
                        mic = mic,
                        video = video,
                        sosPublicKey = sosPublicKey,
                        clientRequestId = clientRequestId,
                        pressedAtIso = pressedAtIso
                    )
                }
            }

            val code = result.first
            val responseBody = result.second
            when {
                code in 200..299 -> {
                    clearQueueAndVaultFor(prefs, userId, generation, cancelEpoch)
                    if (!isReturnedSessionActive(responseBody)) {
                        // P1-2: server mengembalikan sesi terminal/null — jangan klaim aktif.
                        return false
                    }
                    false
                }
                code == 400 && responseBody.contains("SOS_REQUEST_EXPIRED") -> {
                    clearQueueAndVaultFor(prefs, userId, generation, cancelEpoch)
                    showExpiredSosNotification()
                    false
                }
                code == 400 && responseBody.contains("SOS_REQUEST_ALREADY_TERMINAL") -> {
                    clearQueueAndVaultFor(prefs, userId, generation, cancelEpoch)
                    false
                }
                code == 429 || code >= 500 -> {
                    isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)
                }
                else -> {
                    showFallbackReminderNotification()
                    false
                }
            }
        } catch (_: IOException) {
            isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)
        } catch (_: Exception) {
            isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)
        }
    }

    /**
     * Panggil RPC idempoten `start_sos` (tanpa check-then-insert langsung ke tabel).
     */
    private fun dispatchSosSessionRpc(
        supabaseUrl: String,
        anonKey: String,
        accessToken: String,
        gps: Boolean,
        mic: Boolean,
        video: Boolean,
        sosPublicKey: String,
        clientRequestId: String,
        pressedAtIso: String
    ): Pair<Int, String> {
        val payload = JSONObject().apply {
            put("p_gps", gps)
            put("p_mic", mic)
            put("p_video", video)
            if (sosPublicKey.isNotEmpty()) {
                put("p_sos_public_key", sosPublicKey)
            } else {
                put("p_sos_public_key", JSONObject.NULL)
            }
            if (clientRequestId.isNotEmpty()) {
                put("p_client_request_id", clientRequestId)
            } else {
                put("p_client_request_id", JSONObject.NULL)
            }
            put("p_pressed_at", pressedAtIso)
        }

        val postUrl = URL("$supabaseUrl/rest/v1/rpc/start_sos")
        val postConn = (postUrl.openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 15_000
            readTimeout = 15_000
            setRequestProperty("apikey", anonKey)
            setRequestProperty("Authorization", "Bearer $accessToken")
            setRequestProperty("Content-Type", "application/json")
        }
        return try {
            postConn.outputStream.use { os ->
                os.write(payload.toString().toByteArray(Charsets.UTF_8))
            }
            val code = postConn.responseCode
            val stream = if (code in 200..299) postConn.inputStream else postConn.errorStream
            val body = stream?.bufferedReader()?.use { it.readText() } ?: ""
            Pair(code, body)
        } finally {
            postConn.disconnect()
        }
    }

    private fun refreshAuthSession(
        supabaseUrl: String,
        anonKey: String,
        refreshToken: String
    ): Pair<String, String>? {
        val url = URL("$supabaseUrl/auth/v1/token?grant_type=refresh_token")
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 15_000
            readTimeout = 15_000
            setRequestProperty("apikey", anonKey)
            setRequestProperty("Content-Type", "application/json")
        }
        return try {
            val reqBody = JSONObject().put("refresh_token", refreshToken).toString()
            conn.outputStream.use { it.write(reqBody.toByteArray(Charsets.UTF_8)) }
            if (conn.responseCode in 200..299) {
                val resText = conn.inputStream.bufferedReader().use { it.readText() }
                val json = JSONObject(resText)
                val newAccess = json.optString("access_token", "")
                val newRefresh = json.optString("refresh_token", "")
                if (newAccess.isNotEmpty()) Pair(newAccess, newRefresh) else null
            } else {
                null
            }
        } catch (_: Exception) {
            null
        } finally {
            conn.disconnect()
        }
    }

    private fun ensureNotificationChannel(notificationManager: NotificationManager) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                FLUSH_CHANNEL_ID,
                "Sinkronisasi Darurat Offline",
                NotificationManager.IMPORTANCE_HIGH
            )
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun showFallbackReminderNotification() {
        val notificationManager =
            applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        ensureNotificationChannel(notificationManager)

        val launchIntent = Intent(applicationContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("flushPendingSos", true)
            AegisNativeBridge.attachIntentNonce(applicationContext, this)
        }
        val pendingIntent = PendingIntent.getActivity(
            applicationContext,
            FLUSH_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(applicationContext, FLUSH_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle("Koneksi Pulih — Antrean SOS Siap Dikirim")
            .setContentText("Ketuk untuk melanjutkan pengiriman sinyal darurat yang tertunda.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        notificationManager.notify(FLUSH_NOTIFICATION_ID, notification)
    }

    private fun showExpiredSosNotification() {
        val notificationManager =
            applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        ensureNotificationChannel(notificationManager)

        val launchIntent = Intent(applicationContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            AegisNativeBridge.attachIntentNonce(applicationContext, this)
        }
        val pendingIntent = PendingIntent.getActivity(
            applicationContext,
            EXPIRED_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(applicationContext, FLUSH_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle("Permintaan SOS Tertunda Kedaluwarsa")
            .setContentText("Sinyal SOS offline melewati batas 30 menit dan tidak dikirim otomatis.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        notificationManager.notify(EXPIRED_NOTIFICATION_ID, notification)
    }
}
