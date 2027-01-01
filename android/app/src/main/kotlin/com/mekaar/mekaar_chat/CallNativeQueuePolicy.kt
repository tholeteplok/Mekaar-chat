package com.mekaar.mekaar_chat

import org.json.JSONArray
import org.json.JSONObject

/**
 * Kebijakan antrean & notifikasi panggilan native murni JVM (tanpa dependensi Android).
 * Memastikan:
 * - Urutan FIFO terjaga dan item basi (> TTL) dibersihkan.
 * - Operasi peek/ack non-destruktif sehingga item tidak hilang sebelum DB terkonfirmasi.
 * - Supresi kebijakan (duress/decoy/mute/locked-off) dievaluasi SEBELUM busy.
 * - ID notifikasi selalu non-negatif (aman untuk hashCode == Int.MIN_VALUE) dan berjarak stride.
 */
object CallNativeQueuePolicy {
    const val DEFAULT_TTL_MS: Long = 10L * 60L * 1000L // 10 menit
    const val DEFAULT_MAX_ITEMS: Int = 32
    const val NOTIFICATION_ID_STRIDE: Int = 4

    enum class IncomingCallDecision {
        SUPPRESS,
        ENQUEUE_BUSY,
        SHOW_INCOMING,
    }

    data class QueueEntry(
        val id: String,
        val tsMs: Long,
    )

    fun evaluateIncomingCallAction(
        isSuppressed: Boolean,
        isCallActive: Boolean,
    ): IncomingCallDecision {
        if (isSuppressed) return IncomingCallDecision.SUPPRESS
        if (isCallActive) return IncomingCallDecision.ENQUEUE_BUSY
        return IncomingCallDecision.SHOW_INCOMING
    }

    fun parseEntries(
        rawJson: String?,
        nowMs: Long,
        ttlMs: Long = DEFAULT_TTL_MS,
    ): List<QueueEntry> {
        if (rawJson.isNullOrBlank()) return emptyList()
        return try {
            val arr = JSONArray(rawJson)
            val result = mutableListOf<QueueEntry>()
            val seen = mutableSetOf<String>()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").trim()
                val ts = obj.optLong("ts", 0L)
                if (id.isEmpty()) continue
                if (ttlMs > 0L && ts > 0L && nowMs - ts > ttlMs) continue
                if (seen.add(id)) {
                    result.add(QueueEntry(id = id, tsMs = ts))
                }
            }
            result
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun encodeEntries(entries: List<QueueEntry>): String {
        val arr = JSONArray()
        for (entry in entries) {
            val obj = JSONObject()
            obj.put("id", entry.id)
            obj.put("ts", entry.tsMs)
            arr.put(obj)
        }
        return arr.toString()
    }

    fun enqueue(
        rawJson: String?,
        callId: String?,
        nowMs: Long,
        maxItems: Int = DEFAULT_MAX_ITEMS,
        ttlMs: Long = DEFAULT_TTL_MS,
    ): String {
        val clean = callId?.trim().orEmpty()
        val existing = parseEntries(rawJson, nowMs, ttlMs).toMutableList()
        if (clean.isEmpty()) return encodeEntries(existing)
        // Perbarui stempel waktu bila ID sudah ada (jaga urutan FIFO untuk item baru).
        val existingIdx = existing.indexOfFirst { it.id == clean }
        if (existingIdx >= 0) {
            existing[existingIdx] = QueueEntry(id = clean, tsMs = nowMs)
        } else {
            existing.add(QueueEntry(id = clean, tsMs = nowMs))
        }
        while (existing.size > maxItems) {
            existing.removeAt(0)
        }
        return encodeEntries(existing)
    }

    fun peekIds(
        rawJson: String?,
        nowMs: Long,
        ttlMs: Long = DEFAULT_TTL_MS,
    ): List<String> = parseEntries(rawJson, nowMs, ttlMs).map { it.id }

    fun ackIds(
        rawJson: String?,
        ackedIds: Collection<String>,
        nowMs: Long,
        ttlMs: Long = DEFAULT_TTL_MS,
    ): String {
        val ackSet = ackedIds.map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        val remaining = parseEntries(rawJson, nowMs, ttlMs)
            .filter { !ackSet.contains(it.id) }
        return encodeEntries(remaining)
    }

    /**
     * Menghasilkan ID notifikasi non-negatif dan bebas tabrakan PendingIntent
     * untuk offset `0..stride-1`.
     */
    fun safeNotificationId(
        baseId: Int,
        key: String?,
        maxSlots: Int = 12500,
        stride: Int = NOTIFICATION_ID_STRIDE,
    ): Int {
        if (key.isNullOrEmpty() || maxSlots <= 0 || stride <= 0) return baseId
        val nonNegativeHash = key.hashCode() and 0x7fffffff
        val slot = nonNegativeHash % maxSlots
        return baseId + (slot * stride)
    }
}
