package com.mekaar.mekaar_chat

import android.content.Context
import android.content.Intent
import android.os.Parcelable
import android.util.Log
import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingReceiver

/**
 * Custom BroadcastReceiver yang memotong sinyal push FCM sebelum menyalakan Dart VM.
 *
 * Untuk sinyal berprioritas kritis seperti 'call' dan 'sos':
 * - Langsung dieksekusi oleh native notification manager (<10ms).
 * - Tidak memicu inisialisasi Dart Isolate / Flutter Engine di background saat panggilan berdering,
 *   sehingga kebal dari pemutusan paksa (LMK kill) oleh OS Android vendor tertentu (Xiaomi/Oppo/Vivo).
 *
 * Untuk tipe pesan teks / obrolan umum ('message'):
 * - Menampilkan notifikasi secara headless menggunakan peta nama lokal & penyamaran Vault.
 */
class MekaarFirebaseMessagingReceiver : FlutterFirebaseMessagingReceiver() {
    companion object {
        private const val TAG = "MekaarFCMReceiver"
        private val recentMessageIds = object : java.util.LinkedHashMap<String, Long>(32, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?): Boolean {
                return size > 50
            }
        }

        private val recentSosIds = object : java.util.LinkedHashMap<String, Long>(16, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?): Boolean {
                return size > 32
            }
        }

        @Synchronized
        fun isDuplicateMessage(messageId: String?): Boolean {
            if (messageId.isNullOrEmpty()) return false
            val now = System.currentTimeMillis()
            val lastSeen = recentMessageIds[messageId]
            if (lastSeen != null && now - lastSeen < 10000) {
                return true
            }
            recentMessageIds[messageId] = now
            return false
        }

        @Synchronized
        fun isDuplicateSos(sessionId: String?): Boolean {
            if (sessionId.isNullOrEmpty()) return false
            val now = System.currentTimeMillis()
            val lastSeen = recentSosIds[sessionId]
            if (lastSeen != null && now - lastSeen < 30000) {
                return true
            }
            recentSosIds[sessionId] = now
            return false
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        val extras = intent.extras
        if (extras == null) {
            super.onReceive(context, intent)
            return
        }

        // Guard v17+: abaikan event sistem non-pesan (mis. NOTIFICATION_DISMISS pada wrapped_intent
        // atau message_type selain "gcm" seperti deleted_messages / send_event).
        @Suppress("DEPRECATION")
        val wrappedIntent: Parcelable? = intent.getParcelableExtra("wrapped_intent")
        if (wrappedIntent is Intent) {
            AegisNativeBridge.debugLog(context, TAG, "Broadcast event notifikasi diabaikan.")
            super.onReceive(context, intent)
            return
        }
        val messageType = intent.getStringExtra("message_type")
        if (messageType != null && messageType != "gcm") {
            AegisNativeBridge.debugLog(context, TAG, "Broadcast non-FCM diabaikan.")
            super.onReceive(context, intent)
            return
        }

        val remoteMessage = try {
            RemoteMessage(extras)
        } catch (e: Exception) {
            Log.e(TAG, "Gagal mengurai payload push", e)
            super.onReceive(context, intent)
            return
        }

        if (remoteMessage.notification == null && remoteMessage.data.isEmpty()) {
            AegisNativeBridge.debugLog(context, TAG, "Push kosong diabaikan.")
            return
        }

        val data = remoteMessage.data

        val type = data["type"] ?: "message"
        AegisNativeBridge.debugLog(context, TAG, "Memproses push masuk")

        when (type) {
            "call" -> {
                val status = data["status"] ?: "calling"
                val callId = data["callId"] ?: data["call_id"]
                val roomId = data["roomId"] ?: data["room_id"]
                val callerId = data["callerId"] ?: data["caller_id"]

                when (status) {
                    "calling", "ringing" -> {
                        val isSuppressed = AegisNativeBridge.shouldSuppressPush(
                            context,
                            "call",
                            roomId,
                            callerId
                        )
                        val isCallActive = if (isSuppressed) false else AegisNativeBridge.isCallActive(context)
                        when (CallNativeQueuePolicy.evaluateIncomingCallAction(isSuppressed, isCallActive)) {
                            CallNativeQueuePolicy.IncomingCallDecision.SUPPRESS -> {
                                AegisNativeBridge.debugLog(context, TAG, "Notifikasi panggilan dilewati sesuai kebijakan aktif.")
                                return
                            }
                            CallNativeQueuePolicy.IncomingCallDecision.ENQUEUE_BUSY -> {
                                AegisNativeBridge.enqueuePendingBusyCallId(context, callId)
                                AegisNativeBridge.debugLog(context, TAG, "Notifikasi panggilan kedua dilewati & diantrekan busy karena panggilan aktif.")
                                return
                            }
                            CallNativeQueuePolicy.IncomingCallDecision.SHOW_INCOMING -> {
                                AegisNativeBridge.debugLog(context, TAG, "Menampilkan notifikasi panggilan masuk native")
                                MekaarCallNotificationManager.showIncomingCall(context, data)
                            }
                        }
                    }
                    "ended", "declined", "failed", "busy" -> {
                        AegisNativeBridge.debugLog(context, TAG, "Membatalkan notifikasi panggilan native")
                        MekaarCallNotificationManager.cancelIncomingCall(context, callId)
                    }
                    "missed" -> {
                        MekaarCallNotificationManager.cancelIncomingCall(context, callId)
                        if (AegisNativeBridge.shouldSuppressPush(context, "call", roomId, callerId)) {
                            AegisNativeBridge.debugLog(context, TAG, "Notifikasi missed call dilewati sesuai kebijakan aktif.")
                            return
                        }
                        AegisNativeBridge.debugLog(context, TAG, "Menampilkan notifikasi missed call native")
                        MekaarCallNotificationManager.showMissedCall(context, data)
                    }
                }

                // PENTING: Jangan panggil super.onReceive untuk 'call' agar Dart VM Isolate
                // tidak dibangunkan secara sia-sia di background saat panggilan sedang berdering.
                return
            }

            "sos" -> {
                val sessionId = data["sessionId"] ?: data["session_id"] ?: data["alertId"] ?: data["alert_id"]
                val userId = data["userId"] ?: data["user_id"]
                if (AegisNativeBridge.shouldSuppressPush(context, "sos", null, userId)) {
                    AegisNativeBridge.debugLog(context, TAG, "Notifikasi darurat dilewati sesuai kebijakan aktif.")
                    return
                }
                if (AegisNativeBridge.isAppInForeground) {
                    // Saat di foreground, biarkan pipeline Flutter (SosAlertListener + AlarmService)
                    // yang menangani agar tidak memunculkan notifikasi & alarm ganda.
                    AegisNativeBridge.debugLog(context, TAG, "Sinyal darurat didelegasikan ke foreground")
                    super.onReceive(context, intent)
                } else {
                    if (isDuplicateSos(sessionId)) {
                        AegisNativeBridge.debugLog(context, TAG, "Sinyal darurat duplikat dilewati.")
                        return
                    }
                    AegisNativeBridge.debugLog(context, TAG, "Menampilkan notifikasi darurat native")
                    MekaarSosNotificationManager.showSosAlert(context, data)
                    return
                }
            }

            "sos_ended" -> {
                val sessionId = data["sessionId"] ?: data["session_id"] ?: data["alertId"] ?: data["alert_id"]
                MekaarSosNotificationManager.cancelSosAlert(context, sessionId)
                if (AegisNativeBridge.isAppInForeground) {
                    AegisNativeBridge.debugLog(context, TAG, "Sinyal SOS berakhir didelegasikan ke foreground")
                    super.onReceive(context, intent)
                } else {
                    AegisNativeBridge.debugLog(context, TAG, "Notifikasi darurat native dibatalkan (sos_ended)")
                }
                return
            }

            "message" -> {
                val messageId = data["messageId"] ?: data["id"]
                val roomId = data["roomId"] ?: data["room_id"]
                val senderId = data["senderId"] ?: data["sender_id"]
                // Gerbang Senyap Per-Ruang (Keputusan Terkunci 3): membungkam pesan
                // terbuka/terkunci di kedua sesi PIN, tanpa masuk antrean ringkasan.
                if (AegisNativeBridge.isRoomMuted(context, roomId)) {
                    AegisNativeBridge.debugLog(context, TAG, "Ruang dibisukan oleh pengguna. Lewati push pesan.")
                    return
                }
                if (AegisNativeBridge.isAppLocked(context) &&
                    !AegisNativeBridge.isLockedNotificationsEnabled(context)
                ) {
                    AegisNativeBridge.enqueueOpaquePushEnvelope(context, data)
                    AegisNativeBridge.debugLog(context, TAG, "Pesan saat terkunci (saklar Nonaktif) diantrekan buram secara senyap.")
                    return
                }
                if (AegisNativeBridge.shouldSuppressPush(context, "message", roomId, senderId)) {
                    AegisNativeBridge.debugLog(context, TAG, "Notifikasi pesan dilewati sesuai kebijakan aktif.")
                    return
                }
                if (isDuplicateMessage(messageId)) {
                    AegisNativeBridge.debugLog(context, TAG, "Push pesan duplikat dilewati.")
                    return
                }
                if (remoteMessage.notification != null) {
                    AegisNativeBridge.debugLog(context, TAG, "Push memakai blok notifikasi server.")
                    return
                }

                if (AegisNativeBridge.isAppInForeground) {
                    // Jika aplikasi sedang aktif di foreground, delegasikan ke pipeline Flutter
                    // di mana MessageNotificationListener / UI room controller menanganinya secara realtime.
                    AegisNativeBridge.debugLog(context, TAG, "Pesan didelegasikan ke foreground")
                    super.onReceive(context, intent)
                } else {
                    // Headless Native Execution (<10ms): Tampilkan notifikasi langsung via Android OS
                    // tanpa memicu inisialisasi Dart VM Isolate di background.
                    // Kebal LMK, hemat baterai, dan langsung menerapkan privacy vault masking.
                    AegisNativeBridge.debugLog(context, TAG, "Menampilkan notifikasi pesan native")
                    MekaarMessageNotificationManager.showMessageNotification(context, data)
                    return
                }
            }

            "trip_confirm", "trip_delayed", "device_command" -> {
                if (AegisNativeBridge.shouldSuppressPush(context, type, null, null)) {
                    return
                }
                super.onReceive(context, intent)
                return
            }

            else -> {
                AegisNativeBridge.debugLog(context, TAG, "Tipe push tidak dikenal diabaikan (fail-closed)")
                return
            }
        }
    }
}
