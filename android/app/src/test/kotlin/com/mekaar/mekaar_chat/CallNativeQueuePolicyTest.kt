package com.mekaar.mekaar_chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CallNativeQueuePolicyTest {

    @Test
    fun suppress_beats_busy_in_incoming_call_decision() {
        assertEquals(
            CallNativeQueuePolicy.IncomingCallDecision.SUPPRESS,
            CallNativeQueuePolicy.evaluateIncomingCallAction(
                isSuppressed = true,
                isCallActive = true
            )
        )
        assertEquals(
            CallNativeQueuePolicy.IncomingCallDecision.ENQUEUE_BUSY,
            CallNativeQueuePolicy.evaluateIncomingCallAction(
                isSuppressed = false,
                isCallActive = true
            )
        )
        assertEquals(
            CallNativeQueuePolicy.IncomingCallDecision.SHOW_INCOMING,
            CallNativeQueuePolicy.evaluateIncomingCallAction(
                isSuppressed = false,
                isCallActive = false
            )
        )
    }

    @Test
    fun fifo_enqueue_peek_ack_and_ttl_behave_honestly() {
        val baseNow = 1_000_000L
        var json: String? = null
        json = CallNativeQueuePolicy.enqueue(json, "call-1", baseNow)
        json = CallNativeQueuePolicy.enqueue(json, "call-2", baseNow + 1000L)
        json = CallNativeQueuePolicy.enqueue(json, "call-3", baseNow + 2000L)

        // Peek tidak menghapus isi antrean
        assertEquals(
            listOf("call-1", "call-2", "call-3"),
            CallNativeQueuePolicy.peekIds(json, baseNow + 5000L)
        )
        assertEquals(
            listOf("call-1", "call-2", "call-3"),
            CallNativeQueuePolicy.peekIds(json, baseNow + 6000L)
        )

        // Ack parsial hanya menghapus ID yang sudah terkonfirmasi
        json = CallNativeQueuePolicy.ackIds(json, listOf("call-2"), baseNow + 7000L)
        assertEquals(
            listOf("call-1", "call-3"),
            CallNativeQueuePolicy.peekIds(json, baseNow + 7000L)
        )

        // TTL kedaluwarsa membersihkan item lama
        val afterTtl = baseNow + CallNativeQueuePolicy.DEFAULT_TTL_MS + 100L
        assertEquals(
            listOf("call-3"),
            CallNativeQueuePolicy.peekIds(json, afterTtl)
        )
        assertTrue(
            CallNativeQueuePolicy.peekIds(json, afterTtl + 5000L).isEmpty()
        )
    }

    @Test
    fun enqueue_trims_oldest_when_max_exceeded_and_dedups() {
        val now = 5_000_000L
        var json: String? = null
        json = CallNativeQueuePolicy.enqueue(json, "a", now, maxItems = 2)
        json = CallNativeQueuePolicy.enqueue(json, "b", now + 1, maxItems = 2)
        json = CallNativeQueuePolicy.enqueue(json, "a", now + 2, maxItems = 2)
        assertEquals(
            listOf("a", "b"),
            CallNativeQueuePolicy.peekIds(json, now + 3)
        )
        json = CallNativeQueuePolicy.enqueue(json, "c", now + 4, maxItems = 2)
        assertEquals(
            listOf("b", "c"),
            CallNativeQueuePolicy.peekIds(json, now + 5)
        )
    }

    @Test
    fun safe_notification_id_is_non_negative_and_stride_spaced() {
        // String terkenal dengan hashCode == Int.MIN_VALUE: "polygenelubricants"
        val minHashStr = "polygenelubricants"
        assertEquals(Int.MIN_VALUE, minHashStr.hashCode())
        val id = CallNativeQueuePolicy.safeNotificationId(
            baseId = 400000,
            key = minHashStr,
            maxSlots = 12500,
            stride = 4
        )
        assertTrue("ID harus >= 400000, actual=$id", id >= 400000)
        assertTrue("ID harus < 450000, actual=$id", id < 450000)
        assertEquals(0, (id - 400000) % 4)
        assertFalse(id < 0)
    }
}
