package com.mekaar.mekaar_chat

import android.app.Activity
import android.app.ActivityManager
import android.app.DownloadManager
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.PersistableBundle
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest

class MainActivity : FlutterActivity() {
    companion object {
        private const val TAG = "MainActivity"
        private const val SECURITY_CHANNEL = "com.mekaar.mekaar_chat/security"
        private const val INSTALLER_CHANNEL = "com.mekaar.mekaar_chat/installer"
        private const val CAPTURE_CHANNEL = "com.mekaar.mekaar_chat/screen_capture"
        private const val WAKELOCK_CHANNEL = "com.mekaar.mekaar_chat/wakelock"
        private const val RINGTONE_CHANNEL = "com.mekaar.mekaar_chat/ringtone_picker"
        private const val CALL_INTENT_CHANNEL = "com.mekaar.mekaar_chat/call_intent"
        private const val REQUEST_CODE_RINGTONE_PICKER = 2001

        @Volatile
        private var activeInstance: MainActivity? = null

        fun dispatchOngoingCallHangup(context: Context, callId: String?) {
            val instance = activeInstance
            val channel = instance?.callIntentChannel
            if (instance == null || channel == null) {
                try {
                    val prefs = context.getSharedPreferences(
                        MekaarCallActionReceiver.PREFS_NAME,
                        Context.MODE_PRIVATE
                    )
                    prefs.edit()
                        .putString(MekaarCallActionReceiver.KEY_PENDING_HANGUP_CALL_ID, callId ?: "")
                        .putLong(MekaarCallActionReceiver.KEY_PENDING_HANGUP_TS, System.currentTimeMillis())
                        .commit()
                } catch (_: Exception) {}
                return
            }
            instance.runOnUiThread {
                try {
                    channel.invokeMethod(
                        "onOngoingCallHangup",
                        mapOf("callId" to callId)
                    )
                } catch (_: Exception) {
                    try {
                        val prefs = context.getSharedPreferences(
                            MekaarCallActionReceiver.PREFS_NAME,
                            Context.MODE_PRIVATE
                        )
                        prefs.edit()
                            .putString(MekaarCallActionReceiver.KEY_PENDING_HANGUP_CALL_ID, callId ?: "")
                            .putLong(MekaarCallActionReceiver.KEY_PENDING_HANGUP_TS, System.currentTimeMillis())
                            .commit()
                    } catch (_: Exception) {}
                }
            }
        }
    }

    private var pendingRingtoneResult: MethodChannel.Result? = null
    private var callIntentChannel: MethodChannel? = null
    private var pendingCallIntentData: MutableMap<String, Any?>? = null
    private var proximityWakeLock: PowerManager.WakeLock? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Pemilik tunggal pembuatan channel notifikasi Android (N-14)
        MekaarMessageNotificationManager.createChannel(this)
        MekaarCallNotificationManager.createChannels(this)
        MekaarSosNotificationManager.createChannel(this)
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CAPTURE_CHANNEL
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                events?.success(false)
            }

            override fun onCancel(arguments: Any?) {}
        })

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SECURITY_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "enableSecureFlag" -> updateSecureFlag(enabled = true, result)
                "disableSecureFlag" -> updateSecureFlag(enabled = false, result)
                "copySensitiveText" -> {
                    val text = call.argument<String>("text") ?: ""
                    copySensitiveTextToClipboard(text)
                    result.success(true)
                }
                "clearClipboard" -> {
                    clearPrimaryClipboard()
                    result.success(true)
                }
                "getTotalRamBytes" -> {
                    val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
                    val memInfo = ActivityManager.MemoryInfo()
                    if (am != null) {
                        am.getMemoryInfo(memInfo)
                        result.success(memInfo.totalMem)
                    } else {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        callIntentChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CALL_INTENT_CHANNEL
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialCallIntent" -> {
                        result.success(pendingCallIntentData)
                        pendingCallIntentData = null
                    }
                    "cancelCallNotification" -> {
                        val callId = call.argument<String>("callId")
                        MekaarCallNotificationManager.cancelIncomingCall(this@MainActivity, callId)
                        result.success(true)
                    }
                    "syncAppLocked" -> {
                        val locked = call.argument<Boolean>("locked") ?: false
                        AegisNativeBridge.syncAppLocked(this@MainActivity, locked)
                        MekaarOngoingCallService.rebuildForLockChange(this@MainActivity)
                        result.success(true)
                    }
                    "syncLockedNotificationsEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        val userId = call.argument<String>("userId")
                        AegisNativeBridge.syncLockedNotificationsEnabled(this@MainActivity, enabled, userId)
                        result.success(true)
                    }
                    "peekNativeOpaqueEnvelopes" -> {
                        result.success(AegisNativeBridge.peekOpaquePushEnvelopes(this@MainActivity))
                    }
                    "ackNativeOpaqueEnvelopes" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        result.success(AegisNativeBridge.ackOpaquePushEnvelopes(this@MainActivity, ids))
                    }
                    "consumePendingBusyCallIds" -> {
                        result.success(AegisNativeBridge.consumePendingBusyCallIds(this@MainActivity))
                    }
                    "peekPendingBusyCallIds" -> {
                        result.success(AegisNativeBridge.peekPendingBusyCallIds(this@MainActivity))
                    }
                    "ackPendingBusyCallIds" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        result.success(AegisNativeBridge.ackPendingBusyCallIds(this@MainActivity, ids))
                    }
                    "peekPendingDeclinedCalls" -> {
                        val declinedIds = mutableListOf<String>()
                        try {
                            val prefs = getSharedPreferences(MekaarCallActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val prefix = "declined_call_"
                            val nowMs = System.currentTimeMillis()
                            val editor = prefs.edit()
                            var changed = false
                            for ((k, v) in prefs.all) {
                                if (!k.startsWith(prefix)) continue
                                val cid = k.removePrefix(prefix)
                                val ts = (v as? String)?.toLongOrNull() ?: 0L
                                if (cid.isEmpty() || (ts > 0L && nowMs - ts > CallNativeQueuePolicy.DEFAULT_TTL_MS)) {
                                    editor.remove(k)
                                    changed = true
                                } else {
                                    declinedIds.add(cid)
                                }
                            }
                            if (changed) editor.commit()
                        } catch (_: Exception) {}
                        result.success(declinedIds)
                    }
                    "ackPendingDeclinedCalls" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        var ok = true
                        try {
                            val prefs = getSharedPreferences(MekaarCallActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val editor = prefs.edit()
                            for (cid in ids) {
                                if (cid.isNotEmpty()) {
                                    editor.remove("declined_call_$cid")
                                }
                            }
                            ok = editor.commit()
                        } catch (_: Exception) {
                            ok = false
                        }
                        result.success(ok)
                    }
                    "consumePendingDeclinedCalls" -> {
                        val declinedIds = mutableListOf<String>()
                        try {
                            val prefs = getSharedPreferences(MekaarCallActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val prefix = "declined_call_"
                            val matchedKeys = prefs.all.keys.filter { it.startsWith(prefix) }
                            if (matchedKeys.isNotEmpty()) {
                                val editor = prefs.edit()
                                for (k in matchedKeys) {
                                    val cid = k.removePrefix(prefix)
                                    if (cid.isNotEmpty()) {
                                        declinedIds.add(cid)
                                    }
                                    editor.remove(k)
                                }
                                editor.commit()
                            }
                        } catch (_: Exception) {}
                        result.success(declinedIds)
                    }
                    "consumePendingOngoingHangup" -> {
                        var callId: String? = null
                        try {
                            val prefs = getSharedPreferences(MekaarCallActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            if (prefs.contains(MekaarCallActionReceiver.KEY_PENDING_HANGUP_CALL_ID)) {
                                val ts = prefs.getLong(MekaarCallActionReceiver.KEY_PENDING_HANGUP_TS, 0L)
                                val nowMs = System.currentTimeMillis()
                                if (ts == 0L || nowMs - ts <= CallNativeQueuePolicy.DEFAULT_TTL_MS) {
                                    callId = prefs.getString(MekaarCallActionReceiver.KEY_PENDING_HANGUP_CALL_ID, null)
                                }
                                prefs.edit()
                                    .remove(MekaarCallActionReceiver.KEY_PENDING_HANGUP_CALL_ID)
                                    .remove(MekaarCallActionReceiver.KEY_PENDING_HANGUP_TS)
                                    .commit()
                            }
                        } catch (_: Exception) {}
                        result.success(callId)
                    }
                    "peekPendingMarkReadRooms" -> {
                        val roomIds = mutableListOf<String>()
                        try {
                            val prefs = getSharedPreferences(MekaarMessageActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val prefix = "mark_read_"
                            for (k in prefs.all.keys) {
                                if (!k.startsWith(prefix)) continue
                                val rid = k.removePrefix(prefix)
                                if (rid.isNotEmpty()) roomIds.add(rid)
                            }
                        } catch (_: Exception) {}
                        result.success(roomIds)
                    }
                    "ackPendingMarkReadRooms" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        var ok = true
                        try {
                            val prefs = getSharedPreferences(MekaarMessageActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val editor = prefs.edit()
                            for (rid in ids) {
                                if (rid.isNotEmpty()) editor.remove("mark_read_$rid")
                            }
                            ok = editor.commit()
                        } catch (_: Exception) {
                            ok = false
                        }
                        result.success(ok)
                    }
                    "consumePendingMarkReadRooms" -> {
                        val roomIds = mutableListOf<String>()
                        try {
                            val prefs = getSharedPreferences(MekaarMessageActionReceiver.PREFS_NAME, Context.MODE_PRIVATE)
                            val prefix = "mark_read_"
                            val matchedKeys = prefs.all.keys.filter { it.startsWith(prefix) }
                            if (matchedKeys.isNotEmpty()) {
                                val editor = prefs.edit()
                                for (k in matchedKeys) {
                                    val rid = k.removePrefix(prefix)
                                    if (rid.isNotEmpty()) {
                                        roomIds.add(rid)
                                    }
                                    editor.remove(k)
                                }
                                editor.commit()
                            }
                        } catch (_: Exception) {}
                        result.success(roomIds)
                    }
                    "syncVaultState" -> {
                        val hiddenRoomIds = call.argument<List<String>>("hiddenRoomIds")
                        val hiddenContactUserIds = call.argument<List<String>>("hiddenContactUserIds")
                        val isVaultUnlocked = call.argument<Boolean>("isVaultUnlocked") ?: false
                        AegisNativeBridge.syncVaultState(
                            this@MainActivity,
                            hiddenRoomIds,
                            hiddenContactUserIds,
                            isVaultUnlocked
                        )
                        MekaarOngoingCallService.rebuildForLockChange(this@MainActivity)
                        result.success(true)
                    }
                    "syncNotificationNameMap" -> {
                        @Suppress("UNCHECKED_CAST")
                        val roomNames = call.argument<Map<String, String>>("roomNames")
                        @Suppress("UNCHECKED_CAST")
                        val roomIsGroup = call.argument<Map<String, Boolean>>("roomIsGroup")
                        @Suppress("UNCHECKED_CAST")
                        val senderNames = call.argument<Map<String, String>>("senderNames")
                        @Suppress("UNCHECKED_CAST")
                        val mutedRoomsRaw = call.argument<Map<String, Any?>>("mutedRooms")
                        val mutedRooms = mutedRoomsRaw?.mapNotNull { (k, v) ->
                            val num = (v as? Number)?.toLong() ?: return@mapNotNull null
                            k to num
                        }?.toMap()
                        @Suppress("UNCHECKED_CAST")
                        val avatarUrls = call.argument<Map<String, String>>("avatarUrls")
                        AegisNativeBridge.syncNotificationNameMap(
                            this@MainActivity,
                            roomNames,
                            roomIsGroup,
                            senderNames,
                            mutedRooms,
                            avatarUrls
                        )
                        result.success(true)
                    }
                    "cancelMessageNotification" -> {
                        val roomId = call.argument<String>("roomId")
                        MekaarMessageNotificationManager.cancelMessageNotification(this@MainActivity, roomId)
                        result.success(true)
                    }
                    "cancelAllMessageNotifications" -> {
                        MekaarMessageNotificationManager.cancelAllMessageNotifications(this@MainActivity)
                        result.success(true)
                    }
                    "cancelSosNotification" -> {
                        val sessionId = call.argument<String>("sessionId")
                        MekaarSosNotificationManager.cancelSosAlert(this@MainActivity, sessionId)
                        result.success(true)
                    }
                    "scheduleSosOfflineFlush" -> {
                        val rawArgs = call.arguments as? Map<*, *>
                        val payloadJson = rawArgs?.let { org.json.JSONObject(it).toString() }
                        val scheduleRes =
                            SosOfflineFlushJobService.schedule(this@MainActivity, payloadJson)
                        result.success(
                            mapOf(
                                "scheduled" to scheduleRes.scheduled,
                                "persisted" to scheduleRes.persisted,
                                "error" to scheduleRes.error
                            )
                        )
                    }
                    "cancelSosOfflineFlush" -> {
                        val userId = call.argument<String>("userId")
                        val generation = call.argument<String>("generation")
                        val generations = call.argument<List<*>>("generations")
                            ?.mapNotNull { it as? String }
                            ?: emptyList()
                        val cancelEpoch = (call.argument<Number>("cancelEpoch"))?.toLong()
                        val cancelled = SosOfflineFlushJobService.cancel(
                            this@MainActivity,
                            userId = userId,
                            generation = generation,
                            generations = generations,
                            cancelEpoch = cancelEpoch
                        )
                        result.success(cancelled)
                    }
                    "syncSessionMode" -> {
                        val mode = call.argument<String>("mode")
                        AegisNativeBridge.syncSessionMode(this@MainActivity, mode)
                        MekaarOngoingCallService.rebuildForLockChange(this@MainActivity)
                        result.success(true)
                    }
                    "syncCallActive" -> {
                        val active = call.argument<Boolean>("active") ?: false
                        AegisNativeBridge.syncCallActive(this@MainActivity, active)
                        result.success(true)
                    }
                    "startOngoingCallNotification", "updateOngoingCallNotification" -> {
                        val callId = call.argument<String>("callId")
                        val roomId = call.argument<String>("roomId")
                        val callerName = call.argument<String>("callerName")
                        val callType = call.argument<String>("callType")
                        val peerId = call.argument<String>("peerId")
                        val isVaulted = call.argument<Boolean>("isVaulted") ?: false
                        val vaultExplicitlyUnlocked =
                            call.argument<Boolean>("vaultExplicitlyUnlocked") ?: false
                        val connectedAtMs =
                            (call.argument<Number>("connectedAtEpochMs"))?.toLong() ?: 0L
                        MekaarOngoingCallService.startOrUpdate(
                            context = this@MainActivity,
                            callId = callId,
                            roomId = roomId,
                            callerName = callerName,
                            callType = callType,
                            connectedAtEpochMs = connectedAtMs,
                            peerId = peerId,
                            isVaulted = isVaulted,
                            vaultExplicitlyUnlocked = vaultExplicitlyUnlocked,
                        )
                        result.success(true)
                    }
                    "stopOngoingCallNotification" -> {
                        MekaarOngoingCallService.stop(this@MainActivity)
                        result.success(true)
                    }
                    "clearNativeNotificationState" -> {
                        AegisNativeBridge.clearAllNativeState(this@MainActivity)
                        result.success(true)
                    }
                    "cancelAllNotifications" -> {
                        MekaarCallNotificationManager.cancelIncomingCall(this@MainActivity, null)
                        androidx.core.app.NotificationManagerCompat.from(this@MainActivity).cancelAll()
                        result.success(true)
                    }
                    "cancelNonSosNotifications" -> {
                        AegisNativeBridge.cancelNonSosNotifications(this@MainActivity)
                        result.success(true)
                    }
                    "openNotificationSettings" -> {
                        val channelId = call.argument<String>("channelId") ?: MekaarMessageNotificationManager.MESSAGE_CHANNEL_ID
                        try {
                            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                    putExtra(Settings.EXTRA_CHANNEL_ID, channelId)
                                }
                            } else {
                                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                }
                            }
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            Log.w(TAG, "Gagal membuka channel notifikasi, coba buka pengaturan aplikasi: ${e.message}")
                            try {
                                val fallbackIntent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(fallbackIntent)
                                result.success(true)
                            } catch (e2: Exception) {
                                result.error("OPEN_SETTINGS_FAILED", e2.message, null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            WAKELOCK_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "enable" -> updateWakelock(enabled = true, result)
                "disable" -> updateWakelock(enabled = false, result)
                "enableProximity" -> enableProximityWakeLock(result)
                "disableProximity" -> {
                    val waitForNoProximity = call.argument<Boolean>("waitForNoProximity") ?: false
                    disableProximityWakeLock(waitForNoProximity = waitForNoProximity)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            INSTALLER_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath != null) {
                        installApk(filePath, result)
                    } else {
                        result.error("INVALID_PATH", "File path cannot be null", null)
                    }
                }
                "canRequestPackageInstalls" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        result.success(packageManager.canRequestPackageInstalls())
                    } else {
                        result.success(true)
                    }
                }
                "openInstallPermissionSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val settingsIntent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                            data = Uri.parse("package:$packageName")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(settingsIntent)
                        result.success(true)
                    } else {
                        result.success(true)
                    }
                }
                "exportToPublicDownloads" -> {
                    val filePath = call.argument<String>("filePath")
                    val fileName = call.argument<String>("fileName") ?: "Mekaar-update.apk"
                    if (filePath != null) {
                        exportToPublicDownloads(filePath, fileName, result)
                    } else {
                        result.error("INVALID_PATH", "File path cannot be null", null)
                    }
                }
                "openDownloadsFolder" -> {
                    openDownloadsFolder(result)
                }
                "exportFileToMekaarDownloads" -> {
                    val filePath = call.argument<String>("filePath")
                    val fileName = call.argument<String>("fileName") ?: "berkas"
                    val mimeType = call.argument<String>("mimeType")
                    if (filePath != null) {
                        exportFileToMekaarDownloads(filePath, fileName, mimeType, result)
                    } else {
                        result.error("INVALID_PATH", "File path cannot be null", null)
                    }
                }
                "openFileWithChooser" -> {
                    val filePath = call.argument<String>("filePath")
                    val mimeType = call.argument<String>("mimeType")
                    if (filePath != null) {
                        openFileWithChooser(filePath, mimeType, result)
                    } else {
                        result.error("INVALID_PATH", "File path cannot be null", null)
                    }
                }
                "verifyApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath != null) {
                        verifyApk(filePath, result)
                    } else {
                        result.error("INVALID_PATH", "File path cannot be null", null)
                    }
                }
                "getAvailableStorageBytes" -> {
                    try {
                        val path = call.argument<String>("path")
                        val targetDir = if (!path.isNullOrBlank()) File(path) else filesDir
                        if (!targetDir.exists()) {
                            targetDir.mkdirs()
                        }
                        val stat = android.os.StatFs(targetDir.absolutePath)
                        result.success(stat.availableBytes)
                    } catch (_: Exception) {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            RINGTONE_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickRingtone" -> {
                    if (pendingRingtoneResult != null) {
                        result.error("ALREADY_ACTIVE", "Pemilihan ringtone sedang berlangsung", null)
                        return@setMethodCallHandler
                    }
                    pendingRingtoneResult = result

                    val typeArg = call.argument<String>("type")
                    val ringtoneType = when (typeArg) {
                        "ringtone" -> RingtoneManager.TYPE_RINGTONE
                        "alarm" -> RingtoneManager.TYPE_ALARM
                        else -> RingtoneManager.TYPE_NOTIFICATION
                    }
                    val pickerTitle = call.argument<String>("title") ?: "Pilih Nada Suara"
                    val currentUri = call.argument<String>("currentUri")

                    val intent = Intent(RingtoneManager.ACTION_RINGTONE_PICKER).apply {
                        putExtra(RingtoneManager.EXTRA_RINGTONE_TYPE, ringtoneType)
                        putExtra(RingtoneManager.EXTRA_RINGTONE_TITLE, pickerTitle)
                        putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_DEFAULT, true)
                        putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_SILENT, false)
                        if (!currentUri.isNullOrEmpty()) {
                            try {
                                putExtra(RingtoneManager.EXTRA_RINGTONE_EXISTING_URI, Uri.parse(currentUri))
                            } catch (_: Exception) {}
                        }
                    }

                    try {
                        startActivityForResult(intent, REQUEST_CODE_RINGTONE_PICKER)
                    } catch (e: Exception) {
                        Log.e(TAG, "Gagal membuka pemilih ringtone", e)
                        pendingRingtoneResult?.error("PICKER_ERROR", e.message, null)
                        pendingRingtoneResult = null
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun updateSecureFlag(enabled: Boolean, result: MethodChannel.Result) {
        runOnUiThread {
            if (enabled) {
                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            }
            result.success(null)
        }
    }

    private fun copySensitiveTextToClipboard(text: String) {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        val clip = ClipData.newPlainText("Mekaar", text)
        val extras = PersistableBundle().apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            } else {
                putBoolean("android.content.extra.IS_SENSITIVE", true)
            }
        }
        clip.description.extras = extras
        clipboard.setPrimaryClip(clip)
    }

    private fun clearPrimaryClipboard() {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                clipboard.clearPrimaryClip()
                return
            } catch (_: Exception) {}
        }
        clipboard.setPrimaryClip(ClipData.newPlainText("", ""))
    }

    private fun updateWakelock(enabled: Boolean, result: MethodChannel.Result) {
        runOnUiThread {
            if (enabled) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
            result.success(true)
        }
    }

    private fun enableProximityWakeLock(result: MethodChannel.Result) {
        try {
            val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (powerManager == null ||
                !powerManager.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)
            ) {
                result.success(false)
                return
            }
            val wl = proximityWakeLock ?: powerManager.newWakeLock(
                PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
                "mekaar:callProximity"
            ).apply {
                setReferenceCounted(false)
                proximityWakeLock = this
            }
            if (!wl.isHeld) {
                wl.acquire()
            }
            result.success(true)
        } catch (e: Exception) {
            AegisNativeBridge.debugLog(this, TAG, "Gagal mengaktifkan proximity wakelock: ${e.message}")
            result.success(false)
        }
    }

    private fun disableProximityWakeLock(waitForNoProximity: Boolean) {
        try {
            val wl = proximityWakeLock ?: return
            if (wl.isHeld) {
                if (waitForNoProximity && Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                    wl.release(PowerManager.RELEASE_FLAG_WAIT_FOR_NO_PROXIMITY)
                } else {
                    wl.release()
                }
            }
        } catch (e: Exception) {
            AegisNativeBridge.debugLog(this, TAG, "Gagal melepas proximity wakelock: ${e.message}")
        }
    }

    private fun getPackageSigningSha256Set(pkgInfo: android.content.pm.PackageInfo): Set<String> {
        val signatures: List<android.content.pm.Signature> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = pkgInfo.signingInfo
            if (signingInfo != null) {
                signingInfo.apkContentsSigners?.toList().orEmpty() +
                    signingInfo.signingCertificateHistory?.toList().orEmpty()
            } else {
                emptyList()
            }
        } else {
            @Suppress("DEPRECATION")
            pkgInfo.signatures?.toList().orEmpty()
        }

        if (signatures.isEmpty()) return emptySet()
        val md = MessageDigest.getInstance("SHA-256")
        return signatures.map { sig ->
            md.digest(sig.toByteArray()).joinToString("") { "%02x".format(it) }
        }.toSet()
    }

    private fun getPackageLongVersionCode(pkgInfo: android.content.pm.PackageInfo): Long {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pkgInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            pkgInfo.versionCode.toLong()
        }
    }

    private fun verifyApkSignatureAndIdentity(filePath: String): Pair<Boolean, String?> {
        val file = File(filePath)
        if (!file.exists() || file.length() < 1024 * 1024) {
            return Pair(false, "Berkas APK tidak ditemukan atau ukurannya tidak valid")
        }

        val archiveInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageArchiveInfo(
                filePath,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong())
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            packageManager.getPackageArchiveInfo(filePath, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageArchiveInfo(filePath, PackageManager.GET_SIGNATURES)
        }

        if (archiveInfo == null) {
            return Pair(false, "Berkas APK korup atau tidak dapat diparsing oleh Android")
        }

        if (archiveInfo.packageName != applicationContext.packageName) {
            return Pair(
                false,
                "ID paket APK (${archiveInfo.packageName}) tidak cocok dengan aplikasi terpasang (${applicationContext.packageName})"
            )
        }

        val installedInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(
                applicationContext.packageName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong())
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(applicationContext.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(applicationContext.packageName, PackageManager.GET_SIGNATURES)
        }

        val archiveVersionCode = getPackageLongVersionCode(archiveInfo)
        val installedVersionCode = getPackageLongVersionCode(installedInfo)
        if (archiveVersionCode < installedVersionCode) {
            return Pair(
                false,
                "Versi kode APK ($archiveVersionCode) lebih rendah dari aplikasi terpasang ($installedVersionCode)"
            )
        }

        val archiveCerts = getPackageSigningSha256Set(archiveInfo)
        val installedCerts = getPackageSigningSha256Set(installedInfo)
        if (archiveCerts.isEmpty() || installedCerts.isEmpty() || archiveCerts.intersect(installedCerts).isEmpty()) {
            return Pair(false, "Sertifikat penanda tangan APK tidak cocok dengan aplikasi Mekaar terpasang")
        }

        return Pair(true, null)
    }

    private fun verifyApk(filePath: String, result: MethodChannel.Result) {
        try {
            val (isValid, reason) = verifyApkSignatureAndIdentity(filePath)
            if (!isValid && reason != null) {
                Log.w(TAG, "verifyApk menolak $filePath: $reason")
            }
            result.success(isValid)
        } catch (e: Exception) {
            Log.w(TAG, "Gagal memverifikasi APK di $filePath", e)
            result.success(false)
        }
    }

    private fun installApk(filePath: String, result: MethodChannel.Result) {
        try {
            val file = File(filePath)
            if (!file.exists()) {
                result.error("FILE_NOT_FOUND", "APK file does not exist at $filePath", null)
                return
            }

            // Validasi identitas paket, versionCode, dan sertifikat penanda tangan sebelum installer dibuka (U-01)
            val (isValid, reason) = verifyApkSignatureAndIdentity(filePath)
            if (!isValid) {
                val msg = reason ?: "Berkas APK gagal lolos verifikasi integritas/sertifikat"
                Log.e(TAG, "installApk menolak $filePath: $msg")
                result.error("SIGNATURE_MISMATCH", msg, null)
                return
            }

            // Dapatkan URI file dari FileProvider dengan fallback otomatis ke cacheDir
            val apkUri = try {
                FileProvider.getUriForFile(
                    applicationContext,
                    "${applicationContext.packageName}.fileprovider",
                    file
                )
            } catch (e: Exception) {
                Log.w(TAG, "FileProvider getUriForFile fallback ke cacheDir: ${e.message}")
                val cacheDirUpdates = File(applicationContext.cacheDir, "updates")
                if (!cacheDirUpdates.exists()) cacheDirUpdates.mkdirs()
                val targetFile = File(cacheDirUpdates, file.name)
                file.copyTo(targetFile, overwrite = true)
                FileProvider.getUriForFile(
                    applicationContext,
                    "${applicationContext.packageName}.fileprovider",
                    targetFile
                )
            }

            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(apkUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
                putExtra(Intent.EXTRA_NOT_UNKNOWN_SOURCE, true)
            }

            // Berikan grantUriPermission eksplisit ke semua paket yang dapat menangani intent
            val resInfoList = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.queryIntentActivities(
                    intent,
                    PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_DEFAULT_ONLY.toLong())
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.queryIntentActivities(intent, PackageManager.MATCH_DEFAULT_ONLY)
            }

            for (resolveInfo in resInfoList) {
                try {
                    grantUriPermission(
                        resolveInfo.activityInfo.packageName,
                        apkUri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                } catch (_: Exception) {}
            }

            // Berikan izin eksplisit ke installer paket bawaan sistem Android (Google & AOSP)
            val systemInstallers = listOf(
                "com.google.android.packageinstaller",
                "com.android.packageinstaller"
            )
            for (pkg in systemInstallers) {
                try {
                    grantUriPermission(pkg, apkUri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                } catch (_: Exception) {}
            }

            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            Log.e(TAG, "Gagal memasang APK dari $filePath", e)
            result.error("INSTALL_ERROR", e.message ?: "Gagal menjalankan installer APK", null)
        }
    }

    private fun exportToPublicDownloads(filePath: String, fileName: String, result: MethodChannel.Result) {
        try {
            val sourceFile = File(filePath)
            if (!sourceFile.exists()) {
                result.error("FILE_NOT_FOUND", "Source file not found at $filePath", null)
                return
            }

            var exportedPath: String? = null

            // 1. Simpan via MediaStore (Android 10 - 15+)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val resolver = applicationContext.contentResolver

                // Cek apakah berkas dengan nama dan ukuran yang sama sudah ada di MediaStore Downloads
                val projection = arrayOf(MediaStore.Downloads._ID, MediaStore.Downloads.SIZE)
                val selection = "${MediaStore.Downloads.DISPLAY_NAME} = ?"
                val selectionArgs = arrayOf(fileName)
                val cursor = resolver.query(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    projection,
                    selection,
                    selectionArgs,
                    null
                )

                var alreadyExists = false
                cursor?.use {
                    if (it.moveToFirst()) {
                        val sizeIndex = it.getColumnIndex(MediaStore.Downloads.SIZE)
                        if (sizeIndex != -1) {
                            val existingSize = it.getLong(sizeIndex)
                            if (existingSize == sourceFile.length()) {
                                alreadyExists = true
                                exportedPath = "Download/$fileName"
                            }
                        }
                    }
                }

                if (!alreadyExists) {
                    val contentValues = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                        put(MediaStore.Downloads.MIME_TYPE, "application/vnd.android.package-archive")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, contentValues)
                    if (uri != null) {
                        resolver.openOutputStream(uri)?.use { out ->
                            FileInputStream(sourceFile).use { input ->
                                input.copyTo(out)
                            }
                        }
                        contentValues.clear()
                        contentValues.put(MediaStore.Downloads.IS_PENDING, 0)
                        resolver.update(uri, contentValues, null, null)
                        exportedPath = "Download/$fileName"
                    }
                }
            }

            // 2. Fallback / Direct copy jika MediaStore tidak menghasilkan path (Android < 10)
            if (exportedPath == null) {
                val downloadsDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                if (!downloadsDir.exists()) {
                    downloadsDir.mkdirs()
                }
                val destFile = File(downloadsDir, fileName)
                if (!destFile.exists() || destFile.length() != sourceFile.length()) {
                    sourceFile.copyTo(destFile, overwrite = true)
                }
                exportedPath = destFile.absolutePath
            }

            result.success(exportedPath)
        } catch (e: Exception) {
            Log.e(TAG, "Error exporting APK to public downloads", e)
            result.error("EXPORT_ERROR", e.message, null)
        }
    }

    private fun openDownloadsFolder(result: MethodChannel.Result) {
        try {
            val intent = Intent(DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (intent.resolveActivity(packageManager) != null) {
                startActivity(intent)
                result.success(true)
            } else {
                val fallbackIntent = Intent(Intent.ACTION_GET_CONTENT).apply {
                    type = "*/*"
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallbackIntent)
                result.success(true)
            }
        } catch (_: Exception) {
            result.success(false)
        }
    }

    private fun exportFileToMekaarDownloads(
        filePath: String,
        fileName: String,
        mimeType: String?,
        result: MethodChannel.Result
    ) {
        try {
            val sourceFile = File(filePath)
            if (!sourceFile.exists()) {
                result.error("FILE_NOT_FOUND", "Source file not found at $filePath", null)
                return
            }

            var exportedPath: String? = null
            val resolvedMime = mimeType ?: "application/octet-stream"

            // 1. Simpan via MediaStore (Android 10 - 15+)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val resolver = applicationContext.contentResolver
                val contentValues = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                    put(MediaStore.Downloads.MIME_TYPE, resolvedMime)
                    put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Mekaar")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, contentValues)
                if (uri != null) {
                    resolver.openOutputStream(uri)?.use { out ->
                        FileInputStream(sourceFile).use { input ->
                            input.copyTo(out)
                        }
                    }
                    contentValues.clear()
                    contentValues.put(MediaStore.Downloads.IS_PENDING, 0)
                    resolver.update(uri, contentValues, null, null)
                    exportedPath = "Download/Mekaar/$fileName"
                }
            }

            // 2. Fallback untuk Android < 10
            if (exportedPath == null) {
                val mekaarDir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                    "Mekaar"
                )
                if (!mekaarDir.exists()) {
                    mekaarDir.mkdirs()
                }
                val destFile = File(mekaarDir, fileName)
                sourceFile.copyTo(destFile, overwrite = true)
                exportedPath = destFile.absolutePath
            }

            result.success(exportedPath)
        } catch (e: Exception) {
            Log.e(TAG, "Error exporting file to Mekaar downloads", e)
            result.error("EXPORT_ERROR", e.message, null)
        }
    }

    private fun openFileWithChooser(
        filePath: String,
        mimeType: String?,
        result: MethodChannel.Result
    ) {
        try {
            val file = File(filePath)
            if (!file.exists()) {
                result.error("FILE_NOT_FOUND", "File not found at $filePath", null)
                return
            }

            val uri = FileProvider.getUriForFile(
                applicationContext,
                "${applicationContext.packageName}.fileprovider",
                file
            )

            val resolvedMime = mimeType ?: "application/octet-stream"
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, resolvedMime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }

            val chooser = Intent.createChooser(intent, "Buka Berkas Dengan").apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(chooser)
            result.success(true)
        } catch (e: Exception) {
            Log.e(TAG, "Error opening file with chooser", e)
            result.error("OPEN_FILE_ERROR", e.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_RINGTONE_PICKER) {
            val result = pendingRingtoneResult
            pendingRingtoneResult = null

            if (resultCode == Activity.RESULT_OK && data != null) {
                val uri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    data.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    data.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI)
                }

                if (uri != null) {
                    try {
                        val ringtone = RingtoneManager.getRingtone(applicationContext, uri)
                        val title = ringtone?.getTitle(applicationContext) ?: "Ringtone Perangkat"
                        val localPath = copyRingtoneToInternalStorage(uri, title)
                        result?.success(mapOf(
                            "path" to localPath,
                            "title" to title,
                            "uri" to uri.toString()
                        ))
                    } catch (e: Exception) {
                        Log.e(TAG, "Gagal menyalin ringtone ke penyimpanan internal: ${e.message}", e)
                        result?.success(mapOf(
                            "path" to uri.toString(),
                            "title" to "Ringtone Perangkat",
                            "uri" to uri.toString()
                        ))
                    }
                } else {
                    result?.success(null)
                }
            } else {
                result?.success(null)
            }
        }
    }

    private fun copyRingtoneToInternalStorage(uri: Uri, title: String): String {
        val sanitizedTitle = title.replace(Regex("[^a-zA-Z0-9._-]"), "_")
        val soundsDir = File(applicationContext.filesDir, "custom_sounds").apply {
            if (!exists()) mkdirs()
        }

        val mimeType = applicationContext.contentResolver.getType(uri)
        val extFromMime = if (mimeType != null) {
            MimeTypeMap.getSingleton().getExtensionFromMimeType(mimeType)
        } else null

        val ext = when {
            !extFromMime.isNullOrEmpty() -> extFromMime
            mimeType?.contains("ogg") == true -> "ogg"
            mimeType?.contains("mp3") == true -> "mp3"
            mimeType?.contains("wav") == true -> "wav"
            mimeType?.contains("flac") == true -> "flac"
            mimeType?.contains("aac") == true -> "aac"
            else -> "m4a"
        }

        val targetFile = File(soundsDir, "${sanitizedTitle}_${System.currentTimeMillis()}.$ext")
        applicationContext.contentResolver.openInputStream(uri)?.use { input ->
            targetFile.outputStream().use { output ->
                input.copyTo(output)
            }
        } ?: throw IllegalStateException("Tidak dapat membaca stream audio dari URI: $uri")

        return targetFile.absolutePath
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeInstance = this
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setRecentsScreenshotEnabled(false)
        }
        handleCallIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        AegisNativeBridge.setAppInForeground(true)
    }

    override fun onPause() {
        super.onPause()
        AegisNativeBridge.setAppInForeground(false)
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
        }
        disableProximityWakeLock(waitForNoProximity = false)
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleCallIntent(intent)
    }

    private fun handleCallIntent(incomingIntent: Intent?) {
        val intentToProcess = incomingIntent ?: return
        val action = intentToProcess.action ?: return

        if (action.startsWith("com.mekaar.mekaar_chat.ACTION_") &&
            !AegisNativeBridge.verifyIntentNonce(this, intentToProcess)
        ) {
            AegisNativeBridge.debugLog(this, TAG, "Intent aksi kustom tanpa nonce valid ditolak")
            return
        }

        if (action == "com.mekaar.mekaar_chat.ACTION_VIEW_ROOM") {
            val roomId = intentToProcess.getStringExtra("roomId")
            val senderId = intentToProcess.getStringExtra("senderId")
            val senderName = intentToProcess.getStringExtra("senderName")
            if (roomId != null) {
                MekaarMessageNotificationManager.cancelMessageNotification(this, roomId)
                val payload: MutableMap<String, Any?> = mutableMapOf(
                    "action" to "view_room",
                    "roomId" to roomId,
                    "senderId" to senderId,
                    "senderName" to senderName
                )
                if (callIntentChannel != null) {
                    callIntentChannel?.invokeMethod("onMessageIntent", payload)
                } else {
                    pendingCallIntentData = payload
                }
            }
            return
        }

        if (action == "com.mekaar.mekaar_chat.ACTION_VIEW_SOS") {
            val sessionId = intentToProcess.getStringExtra("sessionId")
                ?: intentToProcess.getStringExtra("alertId")
            val userId = intentToProcess.getStringExtra("userId")
            val victimName = intentToProcess.getStringExtra("victimName")
                ?: intentToProcess.getStringExtra("senderName")
            if (!sessionId.isNullOrEmpty()) {
                MekaarSosNotificationManager.cancelSosAlert(this, sessionId)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    setShowWhenLocked(true)
                    setTurnScreenOn(true)
                } else {
                    @Suppress("DEPRECATION")
                    window.addFlags(
                        WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                        WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD
                    )
                }
                val payload: MutableMap<String, Any?> = mutableMapOf(
                    "action" to "view_sos",
                    "sessionId" to sessionId,
                    "userId" to userId,
                    "victimName" to victimName
                )
                if (callIntentChannel != null) {
                    callIntentChannel?.invokeMethod("onSosIntent", payload)
                } else {
                    pendingCallIntentData = payload
                }
            }
            return
        }

        if (action == "com.mekaar.mekaar_chat.ACTION_RETURN_TO_CALL") {
            val payload: MutableMap<String, Any?> = mutableMapOf(
                "action" to "return_to_call",
                "callId" to intentToProcess.getStringExtra("callId"),
                "roomId" to intentToProcess.getStringExtra("roomId"),
                "callType" to intentToProcess.getStringExtra("callType")
            )
            if (callIntentChannel != null) {
                callIntentChannel?.invokeMethod("onCallIntent", payload)
            } else {
                pendingCallIntentData = payload
            }
            return
        }

        if (action.startsWith("com.mekaar.mekaar_chat.ACTION_")) {
            val callId = intentToProcess.getStringExtra("callId")
            val roomId = intentToProcess.getStringExtra("roomId")
            val callerId = intentToProcess.getStringExtra("callerId")
            val callerName = intentToProcess.getStringExtra("callerName")
            val callType = intentToProcess.getStringExtra("callType")
            val callAction = intentToProcess.getStringExtra("callAction") ?: when (action) {
                "com.mekaar.mekaar_chat.ACTION_ANSWER_CALL" -> "answer"
                "com.mekaar.mekaar_chat.ACTION_VIEW_CALL" -> "view"
                "com.mekaar.mekaar_chat.ACTION_DECLINE_CALL" -> "decline"
                "com.mekaar.mekaar_chat.ACTION_CALLBACK_CALL" -> "callback"
                else -> null
            }

            if (callAction == "callback") {
                val missedNotifId = intentToProcess.getIntExtra("missedNotificationId", -1)
                if (missedNotifId != -1) {
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
                    nm.cancel(missedNotifId)
                }
            }

            if (callId != null || roomId != null) {
                val payload: MutableMap<String, Any?> = mutableMapOf(
                    "action" to callAction,
                    "callId" to callId,
                    "roomId" to roomId,
                    "callerId" to callerId,
                    "callerName" to callerName,
                    "callType" to callType
                )

                // Jika panggilan dijawab/dilihat, nyalakan layar jika terkunci
                if (intentToProcess.getBooleanExtra("isIncomingCall", false) || callAction == "answer" || callAction == "view") {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                        setShowWhenLocked(true)
                        setTurnScreenOn(true)
                    } else {
                        @Suppress("DEPRECATION")
                        window.addFlags(
                            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                            WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD
                        )
                    }
                }

                if (callIntentChannel != null) {
                    callIntentChannel?.invokeMethod("onCallIntent", payload)
                } else {
                    pendingCallIntentData = payload
                }
            }
        }
    }
}
