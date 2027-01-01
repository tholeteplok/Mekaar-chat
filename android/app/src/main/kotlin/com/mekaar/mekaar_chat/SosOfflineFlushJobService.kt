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
 * (AES-256-GCM) dengan Vault CAS berbasis `(userId, generation, cancelEpoch)`.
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
        private const val KEY_CANCEL_EPOCH_OWNER_PREFIX = "cancel_epoch_owner_"
        private const val KEY_CANCELLED_GENERATIONS = "cancelled_generations"
        private const val QUEUE_EXPIRY_MS = 30L * 60L * 1000L
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "mekaar_sos_offline_aes_key"
        private const val FLUSH_CHANNEL_ID = "mekaar_sos_offline_sync"
        private const val FLUSH_NOTIFICATION_ID = 60999
        private const val EXPIRED_NOTIFICATION_ID = 61000
        private const val TERMINAL_NOTIFICATION_ID = 61001

        private val executor = Executors.newSingleThreadExecutor()
        private val vaultLock = Any()

        private fun ownerEpochKey(userId: String): String =
            KEY_CANCEL_EPOCH_OWNER_PREFIX + userId

        private fun toSnapshot(json: JSONObject): SosOfflineFlushPolicy.VaultSnapshot {
            val pressedAtMs = json.optLong("pressedAtMs", 0L)
            return SosOfflineFlushPolicy.VaultSnapshot(
                userId = json.optString("userId", "").trim(),
                generation = json.optString("generation", "").trim(),
                cancelEpoch = json.optLong("cancelEpoch", 0L),
                expiresAtMs = json.optLong("expiresAtMs", pressedAtMs + QUEUE_EXPIRY_MS)
            )
        }

        fun schedule(
            context: Context,
            payloadJson: String? = null
        ): SosOfflineFlushPolicy.ScheduleResult = synchronized(vaultLock) {
            var persisted = true
            if (!payloadJson.isNullOrBlank()) {
                val parsed = try {
                    JSONObject(payloadJson)
                } catch (e: Exception) {
                    return@synchronized SosOfflineFlushPolicy.ScheduleResult(
                        scheduled = false,
                        persisted = false,
                        error = "INVALID_PAYLOAD"
                    )
                }
                val incoming = toSnapshot(parsed)
                val nowMs = System.currentTimeMillis()
                val vaultPrefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                val existingJson = loadEncryptedPayload(context)
                val existingSnapshot = existingJson?.let { toSnapshot(it) }
                val incomingOwnerEpoch = vaultPrefs.getLong(ownerEpochKey(incoming.userId), 0L)
                val existingOwnerEpoch = if (existingSnapshot != null && existingSnapshot.userId.isNotEmpty()) {
                    vaultPrefs.getLong(ownerEpochKey(existingSnapshot.userId), 0L)
                } else {
                    0L
                }
                val globalEpoch = vaultPrefs.getLong(KEY_CANCEL_EPOCH, 0L)
                val cancelledGens =
                    vaultPrefs.getStringSet(KEY_CANCELLED_GENERATIONS, emptySet()) ?: emptySet()

                if (!SosOfflineFlushPolicy.shouldAcceptSchedule(
                        existingVault = existingSnapshot,
                        incoming = incoming,
                        nowMs = nowMs,
                        incomingOwnerStoredEpoch = incomingOwnerEpoch,
                        existingOwnerStoredEpoch = existingOwnerEpoch,
                        globalStoredEpoch = globalEpoch,
                        cancelledGenerations = cancelledGens
                    )
                ) {
                    return@synchronized SosOfflineFlushPolicy.ScheduleResult(
                        scheduled = false,
                        persisted = false,
                        error = "REJECTED_BY_CAS_OR_TOMBSTONE"
                    )
                }
                persisted = saveEncryptedPayload(context, parsed.toString())
                if (!persisted) {
                    return@synchronized SosOfflineFlushPolicy.ScheduleResult(
                        scheduled = false,
                        persisted = false,
                        error = "VAULT_ENCRYPT_FAILED"
                    )
                }
            }
            val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                ?: return@synchronized SosOfflineFlushPolicy.ScheduleResult(
                    scheduled = false,
                    persisted = persisted,
                    error = "JOB_SCHEDULER_UNAVAILABLE"
                )
            val componentName = ComponentName(context, SosOfflineFlushJobService::class.java)
            val baseBuilder = JobInfo.Builder(JOB_ID, componentName)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setBackoffCriteria(15_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
            val jobInfo = try {
                baseBuilder.setPersisted(true).build()
            } catch (_: Exception) {
                baseBuilder.setPersisted(false).build()
            }
            val code = scheduler.schedule(jobInfo)
            return@synchronized if (code == JobScheduler.RESULT_SUCCESS) {
                SosOfflineFlushPolicy.ScheduleResult(
                    scheduled = true,
                    persisted = persisted
                )
            } else {
                SosOfflineFlushPolicy.ScheduleResult(
                    scheduled = false,
                    persisted = persisted,
                    error = "JOB_SCHEDULE_RESULT_$code"
                )
            }
        }

        fun cancel(
            context: Context,
            userId: String? = null,
            generation: String? = null,
            generations: Collection<String> = emptyList(),
            cancelEpoch: Long? = null
        ): Boolean = synchronized(vaultLock) {
            val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            val normUserId = userId?.trim().orEmpty()
            val normGen = generation?.trim().orEmpty()
            val hasTargetGens = normGen.isNotEmpty() || generations.any { it.isNotBlank() }
            if (normUserId.isEmpty() && !hasTargetGens) {
                // K1 / P0 #2: cancel tanpa pemilik dan tanpa target generasi = NO-OP.
                return@synchronized false
            }

            val currentVault = loadEncryptedPayload(context)?.let { toSnapshot(it) }
            val ownerStoredEpoch = if (normUserId.isNotEmpty()) {
                prefs.getLong(ownerEpochKey(normUserId), 0L)
            } else {
                0L
            }
            val globalStoredEpoch = prefs.getLong(KEY_CANCEL_EPOCH, 0L)
            val existingCancelled =
                prefs.getStringSet(KEY_CANCELLED_GENERATIONS, emptySet()) ?: emptySet()

            val decision = SosOfflineFlushPolicy.evaluateCancel(
                currentVault = currentVault,
                cancelUserId = userId,
                cancelGeneration = generation,
                cancelGenerations = generations,
                cancelEpoch = cancelEpoch,
                ownerStoredEpoch = ownerStoredEpoch,
                globalStoredEpoch = globalStoredEpoch,
                existingCancelledGenerations = existingCancelled
            )

            val editor = prefs.edit()
            if (decision.nextGlobalEpoch != globalStoredEpoch) {
                editor.putLong(KEY_CANCEL_EPOCH, decision.nextGlobalEpoch)
            }
            if (decision.updateOwnerEpoch && normUserId.isNotEmpty()) {
                editor.putLong(ownerEpochKey(normUserId), decision.nextOwnerEpoch)
            }
            editor.putStringSet(KEY_CANCELLED_GENERATIONS, decision.updatedCancelledGenerations)
            if (decision.shouldClearVault) {
                editor.remove(KEY_VAULT_IV)
                editor.remove(KEY_VAULT_CT)
            }
            val committed = editor.commit()

            if (decision.shouldCancelJob) {
                val scheduler =
                    context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                scheduler?.cancel(JOB_ID)
            }
            return@synchronized committed
        }

        private fun isCancelled(
            context: Context,
            userId: String,
            generation: String,
            cancelEpoch: Long
        ): Boolean {
            val prefs = context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
            val ownerEpoch = if (userId.isNotEmpty()) {
                prefs.getLong(ownerEpochKey(userId), 0L)
            } else {
                0L
            }
            val globalEpoch = prefs.getLong(KEY_CANCEL_EPOCH, 0L)
            val cancelled = prefs.getStringSet(KEY_CANCELLED_GENERATIONS, emptySet()) ?: emptySet()
            return SosOfflineFlushPolicy.isCancelled(
                generation = generation,
                cancelEpoch = cancelEpoch,
                ownerStoredEpoch = ownerEpoch,
                globalStoredEpoch = globalEpoch,
                cancelledGenerations = cancelled
            )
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

        private fun saveEncryptedPayload(context: Context, jsonString: String): Boolean {
            return try {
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
            } catch (_: Exception) {
                false
            }
        }

        private fun saveEncryptedPayloadIfMatches(
            context: Context,
            expectedUserId: String,
            expectedGeneration: String,
            jsonString: String
        ): Boolean = synchronized(vaultLock) {
            val current = loadEncryptedPayload(context)?.let { toSnapshot(it) }
            if (!SosOfflineFlushPolicy.shouldClearVaultFor(
                    currentVault = current,
                    expectedUserId = expectedUserId,
                    expectedGeneration = expectedGeneration
                )
            ) {
                return@synchronized false
            }
            return@synchronized saveEncryptedPayload(context, jsonString)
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

        private fun clearEncryptedPayloadFor(
            context: Context,
            expectedUserId: String,
            expectedGeneration: String
        ) = synchronized(vaultLock) {
            val current = loadEncryptedPayload(context)?.let { toSnapshot(it) }
            if (SosOfflineFlushPolicy.shouldClearVaultFor(
                    currentVault = current,
                    expectedUserId = expectedUserId,
                    expectedGeneration = expectedGeneration
                )
            ) {
                context.getSharedPreferences(PREFS_VAULT, Context.MODE_PRIVATE)
                    .edit()
                    .remove(KEY_VAULT_IV)
                    .remove(KEY_VAULT_CT)
                    .commit()
            }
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
        val vault = loadEncryptedPayload(applicationContext) ?: return false
        val userId = vault.optString("userId", "").trim()
        val generation = vault.optString("generation", "").trim()
        val cancelEpoch = vault.optLong("cancelEpoch", 0L)
        val pressedAtMs = vault.optLong("pressedAtMs", 0L)
        val expiresAtMs = vault.optLong("expiresAtMs", pressedAtMs + QUEUE_EXPIRY_MS)
        if (userId.isEmpty()) return false
        if (isCancelled(applicationContext, userId, generation, cancelEpoch)) return false
        if (System.currentTimeMillis() > expiresAtMs) return false
        val prefs = applicationContext.getSharedPreferences(PREFS_FLUTTER, Context.MODE_PRIVATE)
        val entries = SosOfflineFlushPolicy.parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        return entries.any { entry ->
            entry.optString("userId", "").trim() == userId &&
                (generation.isEmpty() || entry.optString("generation", "").trim() == generation)
        }
    }

    private fun clearQueueAndVaultFor(
        prefs: android.content.SharedPreferences,
        userId: String,
        flushedGenerations: Set<String>,
        vaultGeneration: String
    ) = synchronized(vaultLock) {
        val currentEntries =
            SosOfflineFlushPolicy.parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        val remaining = SosOfflineFlushPolicy.filterRemainingQueueEntries(
            entries = currentEntries,
            flushedUserId = userId,
            flushedGenerations = flushedGenerations
        ) { entryOwner, entryGen, entryEpoch ->
            isCancelled(applicationContext, entryOwner, entryGen, entryEpoch)
        }
        if (remaining.isEmpty()) {
            prefs.edit().remove(KEY_PENDING_SOS).commit()
        } else {
            val encoded = SosOfflineFlushPolicy.encodeFlutterStringList(remaining.map { it.toString() })
            prefs.edit().putString(KEY_PENDING_SOS, encoded).commit()
        }

        clearEncryptedPayloadFor(applicationContext, userId, vaultGeneration)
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
        if (isCancelled(applicationContext, userId, generation, cancelEpoch)) return false
        if (System.currentTimeMillis() > expiresAtMs) return false
        val currentVault = loadEncryptedPayload(applicationContext)?.let { toSnapshot(it) }
        if (!SosOfflineFlushPolicy.shouldClearVaultFor(currentVault, userId, generation)) {
            return false
        }
        val entries = SosOfflineFlushPolicy.parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        return entries.any { entry ->
            entry.optString("userId", "").trim() == userId &&
                (generation.isEmpty() || entry.optString("generation", "").trim() == generation)
        }
    }

    private fun executeFlush(): Boolean {
        val prefs = applicationContext.getSharedPreferences(PREFS_FLUTTER, Context.MODE_PRIVATE)
        val entries = SosOfflineFlushPolicy.parsePendingQueueEntries(prefs.all[KEY_PENDING_SOS])
        val vault = loadEncryptedPayload(applicationContext)
        if (vault == null) {
            if (entries.isNotEmpty()) {
                showFallbackReminderNotification()
            }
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

        if (entries.isEmpty()) {
            clearEncryptedPayloadFor(applicationContext, userId, generation)
            return false
        }

        if (userId.isEmpty() || isCancelled(applicationContext, userId, generation, cancelEpoch)) {
            clearEncryptedPayloadFor(applicationContext, userId, generation)
            return false
        }

        // Guard kepemilikan fail-closed: hanya proses entri dengan userId cocok & tidak bertombstone.
        val matchingEntries = entries.filter { entry ->
            val owner = entry.optString("userId", "").trim()
            val entryGen = entry.optString("generation", "").trim()
            val entryEpoch = entry.optLong("cancelEpoch", 0L)
            owner == userId && !isCancelled(applicationContext, owner, entryGen, entryEpoch)
        }
        if (matchingEntries.isEmpty()) {
            clearEncryptedPayloadFor(applicationContext, userId, generation)
            return false
        }

        val flushedGenerations = LinkedHashSet<String>()
        if (generation.isNotEmpty()) flushedGenerations.add(generation)
        matchingEntries.forEach { entry ->
            val g = entry.optString("generation", "").trim()
            if (g.isNotEmpty()) flushedGenerations.add(g)
        }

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
        expiresAtMs = minOf(expiresAtMs, effectivePressedMs + QUEUE_EXPIRY_MS)

        if (nowMs > expiresAtMs) {
            clearQueueAndVaultFor(prefs, userId, flushedGenerations, generation)
            showExpiredSosNotification()
            return false
        }

        if (supabaseUrl.isEmpty() || anonKey.isEmpty() || accessToken.isEmpty()) {
            showFallbackReminderNotification()
            return false
        }

        val pressedAtIso = formatIsoUtc(effectivePressedMs)

        return try {
            if (!isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)) {
                clearEncryptedPayloadFor(applicationContext, userId, generation)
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
                    if (!isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)) {
                        clearEncryptedPayloadFor(applicationContext, userId, generation)
                        return false
                    }
                    vault.put("accessToken", accessToken)
                    vault.put("refreshToken", refreshToken)
                    if (!saveEncryptedPayloadIfMatches(
                            applicationContext,
                            userId,
                            generation,
                            vault.toString()
                        )
                    ) {
                        return false
                    }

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
                    clearQueueAndVaultFor(prefs, userId, flushedGenerations, generation)
                    if (!isReturnedSessionActive(responseBody)) {
                        showTerminalSosNotification()
                    }
                    false
                }
                code == 400 && responseBody.contains("SOS_REQUEST_EXPIRED") -> {
                    clearQueueAndVaultFor(prefs, userId, flushedGenerations, generation)
                    showExpiredSosNotification()
                    false
                }
                code == 400 && responseBody.contains("SOS_REQUEST_ALREADY_TERMINAL") -> {
                    clearQueueAndVaultFor(prefs, userId, flushedGenerations, generation)
                    showTerminalSosNotification()
                    false
                }
                code == 429 || code >= 500 -> {
                    isDispatchAllowed(prefs, userId, generation, cancelEpoch, expiresAtMs)
                }
                code == 401 || code == 403 -> {
                    clearEncryptedPayloadFor(applicationContext, userId, generation)
                    showFallbackReminderNotification()
                    false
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

    private fun showTerminalSosNotification() {
        val notificationManager =
            applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        ensureNotificationChannel(notificationManager)

        val launchIntent = Intent(applicationContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            AegisNativeBridge.attachIntentNonce(applicationContext, this)
        }
        val pendingIntent = PendingIntent.getActivity(
            applicationContext,
            TERMINAL_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(applicationContext, FLUSH_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_mekaar)
            .setContentTitle("Sesi SOS Sudah Berakhir")
            .setContentText("Permintaan SOS offline Anda sudah berakhir di server. Aktifkan ulang bila masih dalam bahaya.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        notificationManager.notify(TERMINAL_NOTIFICATION_ID, notification)
    }
}
