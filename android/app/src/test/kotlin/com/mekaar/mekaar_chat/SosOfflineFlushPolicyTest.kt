package com.mekaar.mekaar_chat

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.ObjectOutputStream
import java.util.Base64

class SosOfflineFlushPolicyTest {

    @Test
    fun sos_clear_repeated_same_epoch_third_offline_flush_still_sends() {
        var ownerEpoch = 0L
        var cancelled = emptySet<String>()

        // Clear #1 menggunakan daftar `generations` (tanpa generation tunggal) pada epoch 0.
        val d1 = SosOfflineFlushPolicy.evaluateCancel(
            currentVault = SosOfflineFlushPolicy.VaultSnapshot("u-alice", "gen-1", 0L, 999999L),
            cancelUserId = "u-alice",
            cancelGeneration = null,
            cancelGenerations = listOf("gen-1"),
            cancelEpoch = 0L,
            ownerStoredEpoch = ownerEpoch,
            globalStoredEpoch = 0L,
            existingCancelledGenerations = cancelled
        )
        assertFalse(d1.updateOwnerEpoch)
        assertEquals(0L, d1.nextOwnerEpoch)
        assertTrue(d1.shouldClearVault)
        ownerEpoch = d1.nextOwnerEpoch
        cancelled = d1.updatedCancelledGenerations

        // Clear #2 pada epoch Dart yang sama (0).
        val d2 = SosOfflineFlushPolicy.evaluateCancel(
            currentVault = SosOfflineFlushPolicy.VaultSnapshot("u-alice", "gen-2", 0L, 999999L),
            cancelUserId = "u-alice",
            cancelGeneration = null,
            cancelGenerations = listOf("gen-2"),
            cancelEpoch = 0L,
            ownerStoredEpoch = ownerEpoch,
            globalStoredEpoch = 0L,
            existingCancelledGenerations = cancelled
        )
        assertFalse(d2.updateOwnerEpoch)
        assertEquals(0L, d2.nextOwnerEpoch)
        assertTrue(d2.shouldClearVault)
        ownerEpoch = d2.nextOwnerEpoch
        cancelled = d2.updatedCancelledGenerations

        // SOS offline #3 pada epoch yang sama wajib diterima dan tidak dianggap batal.
        val third = SosOfflineFlushPolicy.VaultSnapshot("u-alice", "gen-3", 0L, 999999L)
        assertFalse(
            SosOfflineFlushPolicy.isCancelled(
                generation = third.generation,
                cancelEpoch = third.cancelEpoch,
                ownerStoredEpoch = ownerEpoch,
                globalStoredEpoch = 0L,
                cancelledGenerations = cancelled
            )
        )
        assertTrue(
            SosOfflineFlushPolicy.shouldAcceptSchedule(
                existingVault = null,
                incoming = third,
                nowMs = 1000L,
                incomingOwnerStoredEpoch = ownerEpoch,
                existingOwnerStoredEpoch = 0L,
                globalStoredEpoch = 0L,
                cancelledGenerations = cancelled
            )
        )
    }

    @Test
    fun cancelWithoutOwnerOrGenerations_isNoOpAndDoesNotWipeAnyone() {
        val bobVault = SosOfflineFlushPolicy.VaultSnapshot("u-bob", "gen-b1", 1L, 999999L)
        val decision = SosOfflineFlushPolicy.evaluateCancel(
            currentVault = bobVault,
            cancelUserId = null,
            cancelGeneration = null,
            cancelGenerations = emptyList(),
            cancelEpoch = 5L,
            ownerStoredEpoch = 1L,
            globalStoredEpoch = 0L,
            existingCancelledGenerations = setOf("gen-old")
        )
        assertFalse(decision.shouldClearVault)
        assertFalse(decision.shouldCancelJob)
        assertFalse(decision.updateOwnerEpoch)
        assertEquals(0L, decision.nextGlobalEpoch)
        assertEquals(1L, decision.nextOwnerEpoch)
    }

    @Test
    fun scheduleCas_rejectsDifferentOwnerEvenWhenIncomingEpochHigher() {
        val bobVault = SosOfflineFlushPolicy.VaultSnapshot("u-bob", "gen-b1", 1L, 999999L)
        val aliceHighEpoch = SosOfflineFlushPolicy.VaultSnapshot("u-alice", "gen-a1", 5L, 999999L)
        // K10b: owner-epoch Alice = 5 tidak boleh membuat vault valid Bob (owner-epoch Bob = 1) dianggap batal.
        assertFalse(
            SosOfflineFlushPolicy.shouldAcceptSchedule(
                existingVault = bobVault,
                incoming = aliceHighEpoch,
                nowMs = 1000L,
                incomingOwnerStoredEpoch = 5L,
                existingOwnerStoredEpoch = 1L,
                globalStoredEpoch = 0L,
                cancelledGenerations = emptySet()
            )
        )
        // Kontrol positif: schedule sah milik Bob dengan epoch sama/lebih baru tetap diterima.
        val bobNext = SosOfflineFlushPolicy.VaultSnapshot("u-bob", "gen-b2", 1L, 999999L)
        assertTrue(
            SosOfflineFlushPolicy.shouldAcceptSchedule(
                existingVault = bobVault,
                incoming = bobNext,
                nowMs = 1000L,
                incomingOwnerStoredEpoch = 1L,
                existingOwnerStoredEpoch = 1L,
                globalStoredEpoch = 0L,
                cancelledGenerations = emptySet()
            )
        )
    }

    @Test
    fun scheduleCas_rejectsDifferentOwnerOverwritingActiveVault() {
        val bobVault = SosOfflineFlushPolicy.VaultSnapshot("u-bob", "gen-b1", 1L, 999999L)
        val aliceStale = SosOfflineFlushPolicy.VaultSnapshot("u-alice", "gen-a1", 5L, 999999L)
        assertFalse(
            SosOfflineFlushPolicy.shouldAcceptSchedule(
                existingVault = bobVault,
                incoming = aliceStale,
                nowMs = 1000L,
                incomingOwnerStoredEpoch = 0L,
                existingOwnerStoredEpoch = 0L,
                globalStoredEpoch = 0L,
                cancelledGenerations = emptySet()
            )
        )
    }

    @Test
    fun staleGenerationCancel_doesNotWipeNewerVaultOrBumpEpoch() {
        val newerVault = SosOfflineFlushPolicy.VaultSnapshot(
            userId = "u-alice",
            generation = "gen-2",
            cancelEpoch = 5L,
            expiresAtMs = 999999L
        )
        val decision = SosOfflineFlushPolicy.evaluateCancel(
            currentVault = newerVault,
            cancelUserId = "u-alice",
            cancelGeneration = "gen-1",
            cancelGenerations = listOf("gen-1"),
            cancelEpoch = 3L,
            ownerStoredEpoch = 5L,
            globalStoredEpoch = 0L,
            existingCancelledGenerations = emptySet()
        )
        assertFalse(decision.updateOwnerEpoch)
        assertEquals(5L, decision.nextOwnerEpoch)
        assertFalse(decision.shouldClearVault)
        assertFalse(decision.shouldCancelJob)
        assertTrue(decision.updatedCancelledGenerations.contains("gen-1"))
    }

    @Test
    fun ownerATeardownCancel_doesNotWipeOwnerBVault() {
        val vaultB = SosOfflineFlushPolicy.VaultSnapshot(
            userId = "u-bob",
            generation = "gen-b1",
            cancelEpoch = 1L,
            expiresAtMs = 999999L
        )
        val decision = SosOfflineFlushPolicy.evaluateCancel(
            currentVault = vaultB,
            cancelUserId = "u-alice",
            cancelGeneration = null,
            cancelGenerations = listOf("gen-a1", "gen-a2"),
            cancelEpoch = 4L,
            ownerStoredEpoch = 2L,
            globalStoredEpoch = 0L,
            existingCancelledGenerations = emptySet()
        )
        assertTrue(decision.updateOwnerEpoch)
        assertEquals(4L, decision.nextOwnerEpoch)
        assertFalse(decision.shouldClearVault)
        assertFalse(decision.shouldCancelJob)
        assertTrue(decision.updatedCancelledGenerations.containsAll(listOf("gen-a1", "gen-a2")))
    }

    @Test
    fun scheduleCas_rejectsOlderGenerationOverwritingNewerVault() {
        val existing = SosOfflineFlushPolicy.VaultSnapshot(
            userId = "u-alice",
            generation = "gen-new",
            cancelEpoch = 10L,
            expiresAtMs = 2000L
        )
        val staleIncoming = SosOfflineFlushPolicy.VaultSnapshot(
            userId = "u-alice",
            generation = "gen-old",
            cancelEpoch = 9L,
            expiresAtMs = 2000L
        )
        assertFalse(
            SosOfflineFlushPolicy.shouldAcceptSchedule(
                existingVault = existing,
                incoming = staleIncoming,
                nowMs = 1000L,
                incomingOwnerStoredEpoch = 0L,
                existingOwnerStoredEpoch = 0L,
                globalStoredEpoch = 0L,
                cancelledGenerations = emptySet()
            )
        )
    }

    @Test
    fun vaultCasClear_refusesToClearReplacedVault() {
        val vaultB = SosOfflineFlushPolicy.VaultSnapshot(
            userId = "u-bob",
            generation = "gen-b1",
            cancelEpoch = 2L,
            expiresAtMs = 5000L
        )
        assertFalse(
            SosOfflineFlushPolicy.shouldClearVaultFor(
                currentVault = vaultB,
                expectedUserId = "u-alice",
                expectedGeneration = "gen-a1"
            )
        )
        assertTrue(
            SosOfflineFlushPolicy.shouldClearVaultFor(
                currentVault = vaultB,
                expectedUserId = "u-bob",
                expectedGeneration = "gen-b1"
            )
        )
    }

    @Test
    fun multiGenerationClear_removesFlushedAndPreservesNewerAndOtherOwner() {
        val entries = listOf(
            JSONObject().put("userId", "u-alice").put("generation", "gen-1").put("cancelEpoch", 1L),
            JSONObject().put("userId", "u-alice").put("generation", "gen-2").put("cancelEpoch", 1L),
            JSONObject().put("userId", "u-alice").put("generation", "gen-3").put("cancelEpoch", 2L),
            JSONObject().put("userId", "u-bob").put("generation", "gen-b1").put("cancelEpoch", 1L)
        )
        val remaining = SosOfflineFlushPolicy.filterRemainingQueueEntries(
            entries = entries,
            flushedUserId = "u-alice",
            flushedGenerations = setOf("gen-1", "gen-2")
        ) { _, _, _ -> false }
        assertEquals(2, remaining.size)
        assertEquals("gen-3", remaining[0].getString("generation"))
        assertEquals("u-bob", remaining[1].getString("userId"))
    }

    @Test
    fun flutterStringListCodec_roundTripsOisAndJsonPrefixAndRejectsDisallowedClass() {
        val item1 = JSONObject().put("userId", "u-alice").put("generation", "gen-1").toString()
        val encoded = SosOfflineFlushPolicy.encodeFlutterStringList(listOf(item1))
        val parsedOis = SosOfflineFlushPolicy.parsePendingQueueEntries(encoded)
        assertEquals(1, parsedOis.size)
        assertEquals("gen-1", parsedOis[0].getString("generation"))

        val jsonPrefixed = SosOfflineFlushPolicy.FLUTTER_JSON_LIST_PREFIX +
            org.json.JSONArray(listOf(item1)).toString()
        val parsedJson = SosOfflineFlushPolicy.parsePendingQueueEntries(jsonPrefixed)
        assertEquals(1, parsedJson.size)
        assertEquals("gen-1", parsedJson[0].getString("generation"))

        // Disallowed class in OIS stream must fail closed (empty list).
        val baos = ByteArrayOutputStream()
        ObjectOutputStream(baos).use { oos ->
            oos.writeObject(java.util.HashMap<String, String>())
            oos.flush()
        }
        val badPayload = SosOfflineFlushPolicy.FLUTTER_STRING_LIST_PREFIX +
            Base64.getEncoder().encodeToString(baos.toByteArray())
        assertTrue(SosOfflineFlushPolicy.parsePendingQueueEntries(badPayload).isEmpty())
    }
}
