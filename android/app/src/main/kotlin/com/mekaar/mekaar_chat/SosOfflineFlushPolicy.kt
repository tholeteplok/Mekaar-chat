package com.mekaar.mekaar_chat

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InvalidClassException
import java.io.ObjectInputStream
import java.io.ObjectOutputStream
import java.io.ObjectStreamClass
import java.util.Base64

/**
 * Kebijakan murni JVM untuk antrean, tombstone, CAS vault, dan codec StringList
 * SOS offline Android. Dipisahkan dari [SosOfflineFlushJobService] agar dapat
 * diuji langsung lewat unit test JUnit tanpa framework Android.
 */
object SosOfflineFlushPolicy {
    const val FLUTTER_STRING_LIST_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu"
    const val FLUTTER_JSON_LIST_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu!"
    const val MAX_CANCELLED_GENERATIONS = 20

    private val ALLOWED_OIS_CLASSES = setOf(
        "java.util.ArrayList",
        "java.util.List",
        "java.lang.String",
        "java.lang.Object"
    )

    data class VaultSnapshot(
        val userId: String,
        val generation: String,
        val cancelEpoch: Long,
        val expiresAtMs: Long
    )

    data class ScheduleResult(
        val scheduled: Boolean,
        val persisted: Boolean,
        val error: String? = null
    )

    data class CancelDecision(
        val nextGlobalEpoch: Long,
        val nextOwnerEpoch: Long,
        val updateOwnerEpoch: Boolean,
        val updatedCancelledGenerations: Set<String>,
        val shouldClearVault: Boolean,
        val shouldCancelJob: Boolean
    )

    fun isCancelled(
        generation: String,
        cancelEpoch: Long,
        ownerStoredEpoch: Long,
        globalStoredEpoch: Long,
        cancelledGenerations: Set<String>
    ): Boolean {
        val effectiveEpoch = maxOf(ownerStoredEpoch, globalStoredEpoch)
        if (cancelEpoch < effectiveEpoch) {
            return true
        }
        if (generation.isNotEmpty() && cancelledGenerations.contains(generation)) {
            return true
        }
        return false
    }

    /**
     * Vault CAS untuk `schedule(...)`:
     * - Vault `incoming` dinilai terhadap [incomingOwnerStoredEpoch].
     * - Vault `existingVault` dinilai terhadap [existingOwnerStoredEpoch] (pemiliknya sendiri),
     *   bukan epoch `incoming`, sehingga schedule akun lain ber-epoch tinggi tidak pernah
     *   menganggap vault valid milik pemilik lain sebagai batal (K10b).
     */
    fun shouldAcceptSchedule(
        existingVault: VaultSnapshot?,
        incoming: VaultSnapshot,
        nowMs: Long,
        incomingOwnerStoredEpoch: Long,
        existingOwnerStoredEpoch: Long,
        globalStoredEpoch: Long,
        cancelledGenerations: Set<String>
    ): Boolean {
        if (incoming.userId.isBlank()) return false
        if (incoming.expiresAtMs <= nowMs) return false
        if (isCancelled(
                generation = incoming.generation,
                cancelEpoch = incoming.cancelEpoch,
                ownerStoredEpoch = incomingOwnerStoredEpoch,
                globalStoredEpoch = globalStoredEpoch,
                cancelledGenerations = cancelledGenerations
            )
        ) {
            return false
        }
        if (existingVault != null &&
            existingVault.expiresAtMs > nowMs &&
            !isCancelled(
                generation = existingVault.generation,
                cancelEpoch = existingVault.cancelEpoch,
                ownerStoredEpoch = existingOwnerStoredEpoch,
                globalStoredEpoch = globalStoredEpoch,
                cancelledGenerations = cancelledGenerations
            )
        ) {
            // Jangan timpa vault valid milik akun berbeda (K10b).
            if (existingVault.userId.isNotEmpty() &&
                existingVault.userId != incoming.userId
            ) {
                return false
            }
            // Tolak schedule generasi lama yang menimpa vault generasi lebih baru.
            if (existingVault.userId == incoming.userId &&
                existingVault.generation.isNotEmpty() &&
                incoming.generation.isNotEmpty() &&
                existingVault.generation != incoming.generation &&
                incoming.cancelEpoch < existingVault.cancelEpoch
            ) {
                return false
            }
        }
        return true
    }

    fun evaluateCancel(
        currentVault: VaultSnapshot?,
        cancelUserId: String?,
        cancelGeneration: String?,
        cancelGenerations: Collection<String>,
        cancelEpoch: Long?,
        ownerStoredEpoch: Long,
        globalStoredEpoch: Long,
        existingCancelledGenerations: Set<String>
    ): CancelDecision {
        val normUserId = cancelUserId?.trim().orEmpty()
        val normGen = cancelGeneration?.trim().orEmpty()
        val targetGens = LinkedHashSet<String>()
        if (normGen.isNotEmpty()) targetGens.add(normGen)
        cancelGenerations.forEach { g ->
            val trimmed = g.trim()
            if (trimmed.isNotEmpty()) targetGens.add(trimmed)
        }

        val updatedCancelled = LinkedHashSet<String>(existingCancelledGenerations)
        for (g in targetGens) {
            updatedCancelled.remove(g)
            updatedCancelled.add(g)
        }
        while (updatedCancelled.size > MAX_CANCELLED_GENERATIONS) {
            val first = updatedCancelled.iterator().next()
            updatedCancelled.remove(first)
        }

        // 1. K1 / P0 #2: Cancel tanpa userId & tanpa daftar generasi = NO-OP fail-closed
        //    (tidak pernah menghapus vault atau membatalkan job siapa pun).
        if (normUserId.isEmpty() && targetGens.isEmpty()) {
            return CancelDecision(
                nextGlobalEpoch = globalStoredEpoch,
                nextOwnerEpoch = ownerStoredEpoch,
                updateOwnerEpoch = false,
                updatedCancelledGenerations = existingCancelledGenerations,
                shouldClearVault = false,
                shouldCancelJob = false
            )
        }

        // 2. Owner-scoped teardown (userId ada, TANPA target generasi sama sekali):
        //    jangan pernah hapus vault milik akun lain!
        if (normUserId.isNotEmpty() && targetGens.isEmpty()) {
            val nextOwnerEpoch = maxOf(ownerStoredEpoch + 1L, cancelEpoch ?: 0L)
            val vaultMatchesOwner = currentVault != null && currentVault.userId == normUserId
            return CancelDecision(
                nextGlobalEpoch = globalStoredEpoch,
                nextOwnerEpoch = nextOwnerEpoch,
                updateOwnerEpoch = true,
                updatedCancelledGenerations = updatedCancelled,
                shouldClearVault = vaultMatchesOwner,
                shouldCancelJob = vaultMatchesOwner
            )
        }

        // 3. K1 / P0 #1: Generation-scoped cancel (ditentukan oleh targetGens.isNotEmpty(),
        //    bukan normGen.isEmpty()): hanya naikkan ownerEpoch bila cancelEpoch > ownerStoredEpoch.
        //    Clear berulang pada epoch Dart yang sama TIDAK PERNAH menaikkan ownerEpoch
        //    sehingga SOS offline ketiga tetap terjadwal dan terkirim.
        var effectiveOwnerEpoch = ownerStoredEpoch
        var updateOwner = false
        if (normUserId.isNotEmpty() && cancelEpoch != null && cancelEpoch > ownerStoredEpoch) {
            effectiveOwnerEpoch = cancelEpoch
            updateOwner = true
        }

        val shouldClear = if (currentVault == null) {
            false
        } else if (normUserId.isNotEmpty() && currentVault.userId != normUserId) {
            false
        } else if (normUserId.isEmpty()) {
            targetGens.contains(currentVault.generation)
        } else {
            val vaultIsTargeted =
                currentVault.generation.isNotEmpty() && targetGens.contains(currentVault.generation)
            val vaultIsStaleByEpoch =
                currentVault.cancelEpoch < maxOf(effectiveOwnerEpoch, globalStoredEpoch)
            vaultIsTargeted || vaultIsStaleByEpoch
        }

        return CancelDecision(
            nextGlobalEpoch = globalStoredEpoch,
            nextOwnerEpoch = effectiveOwnerEpoch,
            updateOwnerEpoch = updateOwner,
            updatedCancelledGenerations = updatedCancelled,
            shouldClearVault = shouldClear,
            shouldCancelJob = shouldClear
        )
    }

    fun shouldClearVaultFor(
        currentVault: VaultSnapshot?,
        expectedUserId: String,
        expectedGeneration: String
    ): Boolean {
        if (currentVault == null) return false
        if (expectedUserId.isBlank() || currentVault.userId != expectedUserId) return false
        if (expectedGeneration.isBlank()) return true
        return currentVault.generation == expectedGeneration
    }

    fun filterRemainingQueueEntries(
        entries: List<JSONObject>,
        flushedUserId: String,
        flushedGenerations: Set<String>,
        isEntryCancelledFn: (userId: String, generation: String, cancelEpoch: Long) -> Boolean
    ): List<JSONObject> {
        val normFlushedGens = flushedGenerations.map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        return entries.filter { entry ->
            val entryOwner = entry.optString("userId", "").trim()
            val entryGen = entry.optString("generation", "").trim()
            val entryEpoch = entry.optLong("cancelEpoch", 0L)
            if (entryOwner != flushedUserId) {
                return@filter entryOwner.isNotEmpty()
            }
            if (normFlushedGens.isNotEmpty() &&
                entryGen.isNotEmpty() &&
                !normFlushedGens.contains(entryGen)
            ) {
                return@filter !isEntryCancelledFn(entryOwner, entryGen, entryEpoch)
            }
            false
        }
    }

    fun encodeFlutterStringList(items: List<String>): String {
        val baos = ByteArrayOutputStream()
        ObjectOutputStream(baos).use { oos ->
            oos.writeObject(ArrayList(items))
            oos.flush()
        }
        return FLUTTER_STRING_LIST_PREFIX + Base64.getEncoder().encodeToString(baos.toByteArray())
    }

    fun parsePendingQueueEntries(rawValue: Any?): List<JSONObject> {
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
                // Support shared_preferences_android 2.5+ JSON list prefix ("...!").
                if (rawValue.startsWith(FLUTTER_JSON_LIST_PREFIX)) {
                    val jsonBody = rawValue.substring(FLUTTER_JSON_LIST_PREFIX.length)
                    try {
                        val arr = JSONArray(jsonBody)
                        for (i in 0 until arr.length()) {
                            val elem = arr.opt(i)
                            when (elem) {
                                is JSONObject -> out.add(elem)
                                is String -> try {
                                    out.add(JSONObject(elem))
                                } catch (_: Exception) {}
                            }
                        }
                    } catch (_: Exception) {
                        return emptyList()
                    }
                    return out
                }
                // Support legacy Java ObjectInputStream prefix with strict class whitelist.
                if (rawValue.startsWith(FLUTTER_STRING_LIST_PREFIX)) {
                    return try {
                        val b64 = rawValue.substring(FLUTTER_STRING_LIST_PREFIX.length)
                            .replace("\n", "")
                            .replace("\r", "")
                        val decoded = Base64.getDecoder().decode(b64)
                        val ois = object : ObjectInputStream(ByteArrayInputStream(decoded)) {
                            override fun resolveClass(desc: ObjectStreamClass): Class<*> {
                                if (!ALLOWED_OIS_CLASSES.contains(desc.name)) {
                                    throw InvalidClassException(desc.name, "Disallowed class in queue")
                                }
                                return super.resolveClass(desc)
                            }
                        }
                        ois.use {
                            val list = it.readObject() as? List<*> ?: return emptyList()
                            list.forEach { item ->
                                val s = item as? String ?: return@forEach
                                try {
                                    out.add(JSONObject(s))
                                } catch (_: Exception) {}
                            }
                            out
                        }
                    } catch (_: Exception) {
                        emptyList()
                    }
                }
                try {
                    val arr = JSONArray(rawValue)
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
}
