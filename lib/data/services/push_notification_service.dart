import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/services/locked_notification_policy.dart';
import '../../core/services/session_visibility_gate.dart';
import '../../features/chat/providers/call_state_provider.dart';
import '../../features/chat/providers/private_vault_provider.dart';
import '../../features/chat/utils/call_ownership_coordinator.dart';
import 'notification_service.dart';
import 'opaque_notification_queue_service.dart';
import 'supabase_service.dart';
import 'notification_dedup_service.dart';
import '../repositories/call_repository.dart';
import '../repositories/device_repository.dart';
import '../repositories/notification_preferences_repository.dart';
import '../repositories/private_contact_repository.dart';
import 'device_command_handler.dart';
import 'turn_credentials_service.dart';

/// Top-level background message handler dipanggil oleh Firebase Messaging OS
/// saat aplikasi di-background atau ditutup (terminated state).
@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    if (message.notification == null && message.data.isEmpty) {
      return;
    }
    WidgetsFlutterBinding.ensureInitialized();
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await Firebase.initializeApp();
    await NotificationService.initialize();

    final data = message.data;
    final type = data['type'] as String? ?? 'message';
    final roomId = data['roomId'] as String? ?? data['room_id'] as String?;
    final sessionMode = await PushNotificationService.getSessionUnlockMode();

    if (defaultTargetPlatform == TargetPlatform.android && type == 'call') {
      // Panggilan masuk sudah ditangani 0ms secara native oleh MekaarFirebaseMessagingReceiver di Android.
      // Hindari duplikasi dering atau crash di Dart background isolate.
      return;
    }

    if (type == 'call') {
      final callId = data['callId'] as String? ?? data['call_id'] as String?;
      final callStatus = data['status'] as String? ?? 'calling';
      final isCallCancelled = callStatus == 'missed' ||
          callStatus == 'ended' ||
          callStatus == 'failed' ||
          callStatus == 'declined' ||
          callStatus == 'busy';

      if (isCallCancelled) {
        await NotificationService.cancelIncomingCallNotification(callId: callId);
        if (callStatus == 'missed' && callId != null && callId.isNotEmpty) {
          if (await PushNotificationService.isRoomMuted(roomId)) {
            return;
          }
          final callerId =
              data['callerId'] as String? ?? data['caller_id'] as String?;
          final isVaultRoom = await PushNotificationService._isVaultRestricted(
            roomId: roomId,
            actorId: callerId,
          );
          final isLocked = await PushNotificationService.isAppLockedPersisted();
          final lockedEnabled =
              await PushNotificationService.getLockedNotificationsEnabledOrNull();
          final action = LockedNotificationPolicy.evaluate(
            isLocked: isLocked,
            lockedNotificationsEnabled: lockedEnabled,
            kind: LockedNotificationKind.call,
            isVaultRestricted: isVaultRoom,
            sessionMode: sessionMode,
          );
          if (action == LockedNotificationAction.suppressSilent) {
            return;
          }
          final dedupKey = 'missed_$callId';
          if (!await NotificationDedupService.isDuplicateAsync(dedupKey)) {
            NotificationDedupService.markNotified(dedupKey);
            final callType = data['callType'] as String? ?? 'voice';
            final isMasked =
                isVaultRoom || action == LockedNotificationAction.showGeneric;
            final resolvedCallerName =
                await PushNotificationService.resolveLocalCallerName(
                  roomId: roomId,
                  callerId: callerId,
                  isVaultLocked: isMasked,
                );
            await NotificationService.showMissedCallNotification(
              callerName: resolvedCallerName,
              callType: callType,
              roomId: roomId,
              callId: callId,
              callerId: isMasked ? null : callerId,
              allowInAppBanner: false,
              isMasked: isMasked,
            );
          }
        }
        return;
      }

      if (await PushNotificationService.isRoomMuted(roomId)) {
        return;
      }
      final callerId =
          data['callerId'] as String? ?? data['caller_id'] as String?;
      final isVaultRoom = await PushNotificationService._isVaultRestricted(
        roomId: roomId,
        actorId: callerId,
      );
      final isLocked = await PushNotificationService.isAppLockedPersisted();
      final lockedEnabled =
          await PushNotificationService.getLockedNotificationsEnabledOrNull();
      final callAction = LockedNotificationPolicy.evaluate(
        isLocked: isLocked,
        lockedNotificationsEnabled: lockedEnabled,
        kind: LockedNotificationKind.call,
        isVaultRestricted: isVaultRoom,
        sessionMode: sessionMode,
      );
      if (callAction == LockedNotificationAction.suppressSilent) {
        return;
      }

      // Deduplikasi panggilan masuk dengan prefix seragam `call_` (N-09)
      if (callId != null && callId.isNotEmpty) {
        if (NotificationDedupService.isDuplicate('call_$callId')) {
          return;
        }
        NotificationDedupService.markNotified('call_$callId');
      }

      final callType = data['callType'] as String? ?? 'voice';
      final isMasked =
          isVaultRoom || callAction == LockedNotificationAction.showGeneric;
      final callerName = await PushNotificationService.resolveLocalCallerName(
        roomId: roomId,
        callerId: callerId,
        isVaultLocked: isMasked,
        isIncoming: true,
      );

      await NotificationService.showIncomingCallNotification(
        callerName: callerName,
        callType: callType,
        roomId: roomId,
        callId: callId,
        callerId: isMasked ? null : callerId,
        isMasked: isMasked,
        route: isMasked
            ? NotificationRoute(
                type: NotificationRouteType.call,
                callId: callId,
              )
            : NotificationRoute(
                type: NotificationRouteType.call,
                roomId: roomId,
                callId: callId,
                callerId: callerId,
                callerName: callerName,
                callType: callType,
              ),
      );
    } else if (type == 'sos') {
      await PushNotificationService._handleIncomingSosPush(
        data: data,
        sessionMode: sessionMode,
        isBackground: true,
      );
    } else if (type == 'sos_ended') {
      final sessionId =
          data['sessionId'] as String? ?? data['session_id'] as String?;
      await NotificationService.cancelLocalSOSNotification(
        sessionId: sessionId,
      );
    } else if (type == 'trip_confirm' || type == 'trip_delayed') {
      await PushNotificationService._handleTripPush(
        type: type,
        data: data,
        sessionMode: sessionMode,
      );
    } else if (type == 'device_command') {
      await DeviceCommandHandler.handle(data);
    } else if (type == 'message') {
      // 1. Jika pesan FCM sudah menyertakan blok notification (Hybrid payload),
      // sistem operasi Android OS (Google Play Services) sudah menampilkannya secara native
      // di status bar. Lewati showMessageNotification agar kartu notifikasi tidak ganda.
      if (message.notification != null) {
        return;
      }

      if (await PushNotificationService.isRoomMuted(roomId)) {
        return;
      }
      final senderId = data['senderId'] as String? ?? data['sender_id'] as String?;
      final msgType = data['msgType'] as String? ?? data['msg_type'] as String?;
      final isVaultRoom = await PushNotificationService._isVaultRestricted(
        roomId: roomId,
        actorId: senderId,
      );
      final isLocked = await PushNotificationService.isAppLockedPersisted();
      final lockedEnabled =
          await PushNotificationService.getLockedNotificationsEnabledOrNull();
      final msgAction = LockedNotificationPolicy.evaluate(
        isLocked: isLocked,
        lockedNotificationsEnabled: lockedEnabled,
        kind: LockedNotificationKind.message,
        isVaultRestricted: isVaultRoom,
        sessionMode: sessionMode,
      );
      if (msgAction == LockedNotificationAction.suppressSilent) {
        if (isLocked && !(lockedEnabled ?? false)) {
          final messageId = data['id'] as String? ?? data['messageId'] as String?;
          if (messageId != null &&
              messageId.isNotEmpty &&
              roomId != null &&
              roomId.isNotEmpty) {
            await OpaqueNotificationQueueService.instance.enqueue(
              OpaqueQueueEnvelope(
                envelopeId: messageId,
                roomId: roomId,
                senderId: senderId ?? '',
                receivedAtUtc: DateTime.now().toUtc(),
              ),
            );
          }
        }
        return;
      }

      // 2. Dedup ID pesan dengan prefix seragam `msg_` (N-09)
      final messageId = data['id'] as String? ?? data['messageId'] as String?;
      if (messageId != null && messageId.isNotEmpty) {
        final dedupKey = 'msg_$messageId';
        if (NotificationDedupService.isDuplicate(dedupKey)) {
          return;
        }
        NotificationDedupService.markNotified(dedupKey);
      }

      final isMasked =
          isVaultRoom || msgAction == LockedNotificationAction.showGeneric;
      final resolved =
          await PushNotificationService.resolveLocalMessageDisplay(
            roomId: roomId,
            senderId: senderId,
            msgType: msgType,
            isVaultLocked: isMasked,
          );

      if (resolved.isGroup) {
        try {
          final prefs = await NotificationPreferencesRepository().load();
          if (!prefs.groupNotificationsEnabled) {
            return; // Notifikasi grup dimatikan secara global oleh pengguna
          }
        } catch (_) {}
      }

      await NotificationService.showMessageNotification(
        title: resolved.title,
        body: resolved.body,
        roomId: roomId,
        isGroup: resolved.isGroup,
        groupName: isMasked ? null : resolved.groupName,
        senderName: isMasked ? null : resolved.senderName,
        isVaultLocked: isMasked,
        allowInAppBanner: false,
        route: NotificationRoute(
          type: NotificationRouteType.message,
          roomId: roomId,
          chatName: isMasked ? null : resolved.title,
          otherUserId: isMasked ? null : senderId,
          isGroup: resolved.isGroup,
          groupName: isMasked ? null : resolved.groupName,
        ),
      );
    } else {
      // Fail-closed: tipe tidak dikenal diabaikan secara senyap.
      return;
    }
  } catch (e) {
    Logger().w('Background messaging handler error: $e');
  }
}

class PushNotificationService {
  static final Logger _logger = Logger();
  static FirebaseMessaging? _messaging;

  static Future<void> initialize({
    required Function(NotificationRoute route) onNotificationClick,
  }) async {
    // FCM Push notifications hanya didukung di Android & iOS secara native
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      _logger.i('PushNotificationService: Platform desktop/web, FCM dilewati.');
      return;
    }

    try {
      await Firebase.initializeApp();
      _messaging = FirebaseMessaging.instance;

      // Registrasi handler pesan di latar belakang (background/terminated)
      FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

      // Minta izin notifikasi (iOS & Android 13+)
      final settings = await _messaging?.requestPermission(
        alert: true,
        badge: true,
        sound: true,
        provisional: false,
      );

      _logger.i('FCM Permission status: ${settings?.authorizationStatus}');

      // Ambil token FCM perangkat dan daftarkan ke Supabase
      final token = await _messaging?.getToken();
      if (token != null) {
        await updateFcmTokenInSupabase(token);
      }

      // Dengarkan pembaruan token FCM
      _messaging?.onTokenRefresh.listen((newToken) {
        updateFcmTokenInSupabase(newToken);
      });

      // Re-registrasi token setiap kali user login
      // Mengatasi skenario: fresh install → buka app → login → token belum teregistrasi
      try {
        SupabaseService().client.auth.onAuthStateChange.listen((data) async {
          if (data.event == AuthChangeEvent.signedIn ||
              data.event == AuthChangeEvent.initialSession ||
              data.event == AuthChangeEvent.tokenRefreshed) {
            final token = await _messaging?.getToken();
            if (token != null) {
              await updateFcmTokenInSupabase(token);
              _logger.i('FCM token registered on auth event: ${data.event.name}');
            }
          }
        });
      } catch (e) {
        _logger.w('Gagal setup auth state listener untuk FCM: $e');
      }

      // Penanganan pesan saat aplikasi aktif di layar (Foreground)
      FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
        if (message.notification == null && message.data.isEmpty) {
          return;
        }
        final data = message.data;
        final type = data['type'] as String? ?? 'message';
        final sessionMode = await getSessionUnlockMode();

        if (type == 'call') {
          await handleForegroundCallPush(data, sessionMode: sessionMode);
        } else if (type == 'sos') {
          await _handleIncomingSosPush(
            data: data,
            sessionMode: sessionMode,
            isBackground: false,
          );
        } else if (type == 'sos_ended') {
          final sessionId =
              data['sessionId'] as String? ?? data['session_id'] as String?;
          await NotificationService.cancelLocalSOSNotification(
            sessionId: sessionId,
          );
        } else if (type == 'trip_confirm' || type == 'trip_delayed') {
          await _handleTripPush(
            type: type,
            data: data,
            sessionMode: sessionMode,
          );
        } else if (type == 'device_command') {
          DeviceCommandHandler.handle(data);
        } else {
          // type == 'message'
          // Di Foreground, notifikasi pesan masuk dikelola secara eksklusif oleh
          // MessageNotificationListener via Supabase Realtime channel.
          // MessageNotificationListener memiliki akses lengkap ke Riverpod state:
          // 1. Mengetahui apakah user sedang membuka room yang sama (activeRoomIdProvider).
          // 2. Mengetahui apakah slot kontak vault sedang dibuka/unlocked di memori UI.
          // 3. Mendekripsi pesan E2EE dan menampilkan cuplikan teks terdekripsi yang akurat.
          //
          // Notifikasi FCM di foreground disupresi untuk mencegah notifikasi ganda
          // dan mencegah penimpaan judul menjadi "MEKAAR: Pesan baru masuk" saat slot
          // kontak vault sedang dibuka oleh user.
          _logger.d(
            'PushNotificationService: Foreground FCM message disupresi '
            '(ditangani MessageNotificationListener via Realtime).',
          );
        }
      });

      // Penanganan saat notifikasi diketuk (aplikasi terbuka dari background)
      FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
        final route = _routeFromMessage(message);
        if (_routeHasTarget(route)) {
          onNotificationClick(route);
        }
      });

      // Penanganan saat notifikasi diketuk (aplikasi terbuka dari mati/terminated)
      final initialMessage = await _messaging?.getInitialMessage();
      if (initialMessage != null) {
        final route = _routeFromMessage(initialMessage);
        if (_routeHasTarget(route)) {
          onNotificationClick(route);
        }
      }

      // Hubungkan listener intent native Android (Call Notification Actions: Answer/View)
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        _setupNativeCallIntentChannel(onNotificationClick);
      }
    } catch (e) {
      _logger.w('PushNotificationService: Inisialisasi fallback (Firebase belum dikonfigurasi native): $e');
    }
  }

  static const MethodChannel _callIntentChannel =
      MethodChannel('com.mekaar.mekaar_chat/call_intent');

  /// Callback opsional dari panel notifikasi panggilan berlangsung (return / hangup).
  static VoidCallback? onReturnToActiveCall;
  static VoidCallback? onHangupOngoingCall;

  static Future<void> _setupNativeCallIntentChannel(
    Function(NotificationRoute route) onNotificationClick,
  ) async {
    _callIntentChannel.setMethodCallHandler((call) async {
      if (call.method == 'onCallIntent') {
        final args = call.arguments;
        if (args is Map) {
          _handleCallIntentPayload(Map<String, dynamic>.from(args), onNotificationClick);
        }
      } else if (call.method == 'onOngoingCallHangup') {
        onHangupOngoingCall?.call();
      } else if (call.method == 'onMessageIntent') {
        final args = call.arguments;
        if (args is Map) {
          _handleMessageIntentPayload(Map<String, dynamic>.from(args), onNotificationClick);
        }
      } else if (call.method == 'onSosIntent') {
        final args = call.arguments;
        if (args is Map) {
          handleSosIntentPayload(Map<String, dynamic>.from(args), onNotificationClick);
        }
      }
    });

    try {
      final initialData =
          await _callIntentChannel.invokeMethod<Map>('getInitialCallIntent');
      if (initialData != null) {
        final map = Map<String, dynamic>.from(initialData);
        if (map['action'] == 'view_room') {
          _handleMessageIntentPayload(map, onNotificationClick);
        } else if (map['action'] == 'view_sos') {
          handleSosIntentPayload(map, onNotificationClick);
        } else {
          _handleCallIntentPayload(
            map,
            onNotificationClick,
          );
        }
      }
    } catch (e) {
      _logger.d('Tidak ada initial call intent atau channel native belum siap: $e');
    }
  }

  /// Mengonversi intent SOS dari native (`ACTION_VIEW_SOS`) menjadi rute navigasi viewer SOS.
  @visibleForTesting
  static void handleSosIntentPayload(
    Map<String, dynamic> data,
    Function(NotificationRoute route) onNotificationClick,
  ) {
    final sessionId =
        (data['sessionId'] ?? data['session_id'] ?? data['alertId']) as String?;
    if (sessionId == null || sessionId.isEmpty) return;

    final route = NotificationRoute(
      type: NotificationRouteType.sos,
      sessionId: sessionId,
      userId: (data['userId'] ?? data['user_id']) as String?,
      userName:
          (data['victimName'] ?? data['victim_name'] ?? data['senderName'])
              as String?,
    );
    onNotificationClick(route);
  }

  static void _handleMessageIntentPayload(
    Map<String, dynamic> data,
    Function(NotificationRoute route) onNotificationClick,
  ) {
    final roomId = data['roomId'] as String?;
    if (roomId != null && roomId.isNotEmpty) {
      final route = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: roomId,
        chatName: data['senderName'] as String?,
        otherUserId: data['senderId'] as String?,
      );
      onNotificationClick(route);
    }
  }

  static void _handleCallIntentPayload(
    Map<String, dynamic> data,
    Function(NotificationRoute route) onNotificationClick,
  ) {
    final action = data['action'] as String?;
    final callId = data['callId'] as String?;
    final roomId = data['roomId'] as String?;
    final callerId = data['callerId'] as String?;
    final callerName = data['callerName'] as String?;
    final callType = data['callType'] as String? ?? 'voice';

    if (action == 'return_to_call') {
      onReturnToActiveCall?.call();
      return;
    }

    if (action == 'decline' && callId != null) {
      _callIntentChannel.invokeMethod('cancelCallNotification', {'callId': callId});
      return;
    }

    final route = NotificationRoute(
      type: NotificationRouteType.call,
      roomId: roomId,
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      callType: callType,
      isOutgoingCallback: action == 'callback',
    );
    onNotificationClick(route);
  }

  static const String sessionUnlockModeKey = 'mekaar_session_unlock_mode_v1';
  static const String _prefCallActive = 'mekaar_call_active_v1';
  static const String _prefRoomNames = 'mekaar_notif_room_names_v1';
  static const String _prefRoomIsGroup = 'mekaar_notif_room_is_group_v1';
  static const String _prefSenderNames = 'mekaar_notif_sender_names_v1';
  static const String _prefMutedRooms = 'mekaar_notif_muted_rooms_v1';

  static String normalizeSessionUnlockMode(String? mode) {
    if (mode == 'duress') return 'duress';
    if (mode == 'decoy') return 'decoy';
    return 'master';
  }

  static String? _activeCallOwnerToken;
  static String? _activeOngoingOwnerToken;

  /// Callback opsional dari `CallInvitationListener` agar push foreground
  /// memeriksa kepemilikan/busy yang sama sebelum notifikasi berdering.
  static Future<bool> Function(String callId, String? roomId)?
      foregroundBusyHandler;

  @visibleForTesting
  static void resetCallTokensForTest() {
    _activeCallOwnerToken = null;
    _activeOngoingOwnerToken = null;
  }

  /// Handler push panggilan foreground yang dapat diuji langsung.
  /// Memeriksa busy sebelum notifikasi berdering/tampil dan menyamarkan payload.
  @visibleForTesting
  static Future<bool> handleForegroundCallPush(
    Map<String, dynamic> data, {
    required String sessionMode,
    Future<void> Function(String callId)? busyWriterOverride,
    Future<bool> Function(String callId)? isCallRingingOverride,
  }) async {
    final roomId = data['roomId'] as String? ?? data['room_id'] as String?;
    final callStatus = data['status'] as String? ?? 'calling';
    final callId =
        (data['callId'] ?? data['call_id'] ?? data['id']) as String?;
    final isCallCancelled = callStatus == 'missed' ||
        callStatus == 'ended' ||
        callStatus == 'failed' ||
        callStatus == 'declined' ||
        callStatus == 'busy';

    if (isCallCancelled) {
      await NotificationService.cancelIncomingCallNotification(
        callId: callId,
      );
      if (callStatus == 'missed' && callId != null && callId.isNotEmpty) {
        if (await isRoomMuted(roomId)) {
          return false;
        }
        final callerId =
            data['callerId'] as String? ?? data['caller_id'] as String?;
        final isVaultRoom = await _isVaultRestricted(
          roomId: roomId,
          actorId: callerId,
        );
        final lockedEnabled = await getLockedNotificationsEnabledOrNull();
        final action = LockedNotificationPolicy.evaluate(
          isLocked: _isAppLocked,
          lockedNotificationsEnabled: lockedEnabled,
          kind: LockedNotificationKind.call,
          isVaultRestricted: isVaultRoom,
          sessionMode: sessionMode,
        );
        if (action != LockedNotificationAction.suppressSilent) {
          final dedupKey = 'missed_$callId';
          if (!await NotificationDedupService.isDuplicateAsync(dedupKey)) {
            NotificationDedupService.markNotified(dedupKey);
            final callType = data['callType'] as String? ?? 'voice';
            final isMasked =
                isVaultRoom || action == LockedNotificationAction.showGeneric;
            final resolvedCallerName = await resolveLocalCallerName(
              roomId: roomId,
              callerId: callerId,
              isVaultLocked: isMasked,
            );
            await NotificationService.showMissedCallNotification(
              callerName: resolvedCallerName,
              callType: callType,
              roomId: roomId,
              callId: callId,
              callerId: isMasked ? null : callerId,
              isMasked: isMasked,
            );
          }
        }
      }
      return false;
    }

    // §2: Periksa kepemilikan/busy SEBELUM notifikasi berdering atau tampil.
    final activeOwner = CallOwnershipCoordinator.instance.activeToken;
    var isBusy = activeOwner != null &&
        !activeOwner.matchesTarget(
          callId: callId,
          roomId: roomId ?? '',
          isOutgoing: false,
        );
    if (!isBusy &&
        callId != null &&
        callId.isNotEmpty &&
        foregroundBusyHandler != null) {
      isBusy = await foregroundBusyHandler!(callId, roomId);
    }
    if (isBusy) {
      await NotificationService.cancelIncomingCallNotification(callId: callId);
      if (callId != null && callId.isNotEmpty) {
        try {
          await CallTerminalCoordinator.instance.runOnce(
            callId: callId,
            action: () async {
              final stillRinging = isCallRingingOverride != null
                  ? await isCallRingingOverride(callId)
                  : (SupabaseService.isInitialized
                      ? CallRepository.isCallRecordActivelyBusy(
                          await CallRepository(SupabaseService().client)
                              .getCall(callId),
                        )
                      : false);
              if (!stillRinging) return;
              if (busyWriterOverride != null) {
                await busyWriterOverride(callId);
              } else if (SupabaseService.isInitialized) {
                await CallRepository(SupabaseService().client)
                    .updateCallStatus(callId, 'busy');
              }
            },
          );
        } catch (e) {
          _logger.w('Gagal menulis busy dari push foreground ($callId): $e');
        }
      }
      return false;
    }

    if (await isRoomMuted(roomId)) {
      return false;
    }
    final callerId = data['callerId'] as String? ?? data['caller_id'] as String?;
    final isVaultRoom = await _isVaultRestricted(
      roomId: roomId,
      actorId: callerId,
    );
    final lockedEnabled = await getLockedNotificationsEnabledOrNull();
    final callAction = LockedNotificationPolicy.evaluate(
      isLocked: _isAppLocked,
      lockedNotificationsEnabled: lockedEnabled,
      kind: LockedNotificationKind.call,
      isVaultRestricted: isVaultRoom,
      sessionMode: sessionMode,
    );
    if (callAction == LockedNotificationAction.suppressSilent) {
      return false;
    }
    TurnCredentialsService.prewarm();

    final dedupKey = _getDedupKey('call', data);
    if (dedupKey != null && NotificationDedupService.isDuplicate(dedupKey)) {
      return false;
    }

    final callType = data['callType'] as String? ?? 'voice';
    var isMasked =
        isVaultRoom || callAction == LockedNotificationAction.showGeneric;
    var callerName = await resolveLocalCallerName(
      roomId: roomId,
      callerId: callerId,
      isVaultLocked: isMasked,
      isIncoming: true,
    );

    // W1a: Cek ulang busy, vault, mute, dan mode sesi SESUDAH await nama & sebelum tampil.
    final activeOwnerAfter = CallOwnershipCoordinator.instance.activeToken;
    var isBusyAfter = activeOwnerAfter != null &&
        !activeOwnerAfter.matchesTarget(
          callId: callId,
          roomId: roomId ?? '',
          isOutgoing: false,
        );
    if (!isBusyAfter &&
        callId != null &&
        callId.isNotEmpty &&
        foregroundBusyHandler != null) {
      isBusyAfter = await foregroundBusyHandler!(callId, roomId);
    }
    if (isBusyAfter) {
      await NotificationService.cancelIncomingCallNotification(callId: callId);
      if (callId != null && callId.isNotEmpty) {
        try {
          await CallTerminalCoordinator.instance.runOnce(
            callId: callId,
            action: () async {
              final stillRinging = isCallRingingOverride != null
                  ? await isCallRingingOverride(callId)
                  : (SupabaseService.isInitialized
                      ? CallRepository.isCallRecordActivelyBusy(
                          await CallRepository(SupabaseService().client)
                              .getCall(callId),
                        )
                      : false);
              if (!stillRinging) return;
              if (busyWriterOverride != null) {
                await busyWriterOverride(callId);
              } else if (SupabaseService.isInitialized) {
                await CallRepository(SupabaseService().client)
                    .updateCallStatus(callId, 'busy');
              }
            },
          );
        } catch (e) {
          _logger.w('Gagal menulis busy pasca-await nama ($callId): $e');
        }
      }
      return false;
    }
    if (await isRoomMuted(roomId)) {
      return false;
    }
    final latestVaultRoom = await _isVaultRestricted(
      roomId: roomId,
      actorId: callerId,
    );
    final latestLockedEnabled = await getLockedNotificationsEnabledOrNull();
    final latestSessionMode = await getSessionUnlockMode();
    final latestAction = LockedNotificationPolicy.evaluate(
      isLocked: _isAppLocked,
      lockedNotificationsEnabled: latestLockedEnabled,
      kind: LockedNotificationKind.call,
      isVaultRestricted: latestVaultRoom,
      sessionMode: latestSessionMode,
    );
    if (latestAction == LockedNotificationAction.suppressSilent) {
      return false;
    }
    final latestMasked =
        latestVaultRoom || latestAction == LockedNotificationAction.showGeneric;
    if (latestMasked && !isMasked) {
      isMasked = true;
      callerName = 'Panggilan Masuk';
    }
    if (dedupKey != null) {
      NotificationDedupService.markNotified(dedupKey);
    }

    await NotificationService.showIncomingCallNotification(
      callerName: callerName,
      callType: callType,
      roomId: roomId,
      callId: callId,
      callerId: isMasked ? null : callerId,
      isMasked: isMasked,
      route: isMasked
          ? NotificationRoute(
              type: NotificationRouteType.call,
              callId: callId,
            )
          : NotificationRoute(
              type: NotificationRouteType.call,
              roomId: roomId,
              callId: callId,
              callerId: callerId,
              callerName: callerName,
              callType: callType,
            ),
    );
    return true;
  }

  /// Menyinkronkan bendera status panggilan aktif ke SharedPreferences Dart dan
  /// layer native Android (`AegisNativeBridge.syncCallActive`) untuk mode senyap (T29-2).
  /// Bersifat ber-token agar sesi basi tidak menghapus bendera sesi baru.
  static Future<void> syncCallActive(bool active, {String? ownerToken}) async {
    final cleanToken = ownerToken?.trim();
    if (active) {
      if (cleanToken != null && cleanToken.isNotEmpty) {
        _activeCallOwnerToken = cleanToken;
      }
    } else {
      if (cleanToken != null &&
          cleanToken.isNotEmpty &&
          _activeCallOwnerToken != null &&
          _activeCallOwnerToken != cleanToken) {
        return;
      }
      if ((cleanToken == null || cleanToken.isEmpty) &&
          CallOwnershipCoordinator.instance.hasActiveClaim) {
        return;
      }
      _activeCallOwnerToken = null;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefCallActive, active);
    } catch (_) {}

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('syncCallActive', {
          'active': active,
        });
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal menyinkronkan status panggilan aktif ke native: $e');
        }
      }
    }
  }

  /// Menampilkan notifikasi persisten panel panggilan berlangsung (`CallStyle.forOngoingCall`).
  static Future<void> startOngoingCallNotification({
    required String callId,
    required String roomId,
    required String callerName,
    required String callType,
    int? connectedAtEpochMs,
    String? peerId,
    bool isVaulted = false,
    String? ownerToken,
  }) async {
    final cleanToken = ownerToken?.trim();
    _activeOngoingOwnerToken = (cleanToken != null && cleanToken.isNotEmpty)
        ? cleanToken
        : (callId.isNotEmpty ? callId : null);
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _callIntentChannel.invokeMethod('startOngoingCallNotification', {
        'callId': callId,
        'roomId': roomId,
        'callerName': callerName,
        'callType': callType,
        'connectedAtEpochMs': connectedAtEpochMs ?? 0,
        if (peerId != null && peerId.isNotEmpty) 'peerId': peerId,
        'isVaulted': isVaulted,
      });
    } catch (e) {
      if (e is! MissingPluginException &&
          !e.toString().contains('MissingPluginException')) {
        _logger.w('Gagal memulai notifikasi panggilan berlangsung: $e');
      }
    }
  }

  /// Memperbarui notifikasi panel panggilan berlangsung (mis. saat tersambung & mulai chronometer).
  static Future<void> updateOngoingCallNotification({
    required String callId,
    required String roomId,
    required String callerName,
    required String callType,
    int? connectedAtEpochMs,
    String? peerId,
    bool isVaulted = false,
    bool vaultExplicitlyUnlocked = false,
    String? ownerToken,
  }) async {
    final cleanToken = ownerToken?.trim();
    if (cleanToken != null &&
        cleanToken.isNotEmpty &&
        _activeOngoingOwnerToken != null &&
        _activeOngoingOwnerToken != cleanToken) {
      return;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _callIntentChannel.invokeMethod('updateOngoingCallNotification', {
        'callId': callId,
        'roomId': roomId,
        'callerName': callerName,
        'callType': callType,
        'connectedAtEpochMs': connectedAtEpochMs ?? 0,
        if (peerId != null && peerId.isNotEmpty) 'peerId': peerId,
        'isVaulted': isVaulted,
        'vaultExplicitlyUnlocked': vaultExplicitlyUnlocked,
      });
    } catch (e) {
      if (e is! MissingPluginException &&
          !e.toString().contains('MissingPluginException')) {
        _logger.w('Gagal memperbarui notifikasi panggilan berlangsung: $e');
      }
    }
  }

  /// Menghentikan Foreground Service & menghapus notifikasi panggilan berlangsung.
  /// Bersifat ber-token agar sesi basi tidak mematikan ongoing panggilan baru.
  static Future<void> stopOngoingCallNotification({String? ownerToken}) async {
    final cleanToken = ownerToken?.trim();
    if (cleanToken != null &&
        cleanToken.isNotEmpty &&
        _activeOngoingOwnerToken != null &&
        _activeOngoingOwnerToken != cleanToken) {
      return;
    }
    if ((cleanToken == null || cleanToken.isEmpty) &&
        CallOwnershipCoordinator.instance.hasActiveClaim) {
      return;
    }
    _activeOngoingOwnerToken = null;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _callIntentChannel.invokeMethod('stopOngoingCallNotification');
    } catch (e) {
      if (e is! MissingPluginException &&
          !e.toString().contains('MissingPluginException')) {
        _logger.w('Gagal menghentikan notifikasi panggilan berlangsung: $e');
      }
    }
  }

  /// Mengambil antrean callId yang ditekan native karena panggilan aktif,
  /// lalu menulis `busy` via koordinator tunggal bila panggilan masih berdering.
  /// Memakai pola peek -> updateCallStatus -> ack agar item tidak hilang saat DB gagal.
  static Future<int> consumePendingNativeBusyCalls({
    Future<List<String>> Function()? fetchBusyIds,
    Future<void> Function(List<String> ids)? ackBusyIds,
    Future<Map<String, dynamic>?> Function(String callId)? getCallOverride,
    Future<void> Function(String callId)? markBusyOverride,
    Future<bool> Function(String callId)? markBusyResultOverride,
  }) async {
    final useNativePeekAck = fetchBusyIds == null &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android;
    List<String> busyIds;
    try {
      if (fetchBusyIds != null) {
        busyIds = await fetchBusyIds();
      } else if (useNativePeekAck) {
        final raw = await _callIntentChannel
            .invokeListMethod<String>('peekPendingBusyCallIds');
        busyIds = raw ?? const <String>[];
      } else {
        return 0;
      }
    } catch (_) {
      return 0;
    }
    var count = 0;
    final ackedIds = <String>[];
    for (final rawId in busyIds) {
      final callId = rawId.trim();
      if (callId.isEmpty) continue;
      try {
        var shouldAck = false;
        var wroteBusy = false;
        await CallTerminalCoordinator.instance.runOnce(
          callId: callId,
          action: () async {
            final row = getCallOverride != null
                ? await getCallOverride(callId)
                : (SupabaseService.isInitialized
                    ? await CallRepository(SupabaseService().client)
                        .getCall(callId)
                    : null);
            if (!CallRepository.isCallRecordActivelyBusy(row)) {
              // Sudah terminal/zombie: aman di-ack agar tidak berulang.
              shouldAck = row != null;
              return;
            }
            bool accepted = false;
            if (markBusyResultOverride != null) {
              accepted = await markBusyResultOverride(callId);
            } else if (markBusyOverride != null) {
              await markBusyOverride(callId);
              accepted = true;
            } else if (SupabaseService.isInitialized) {
              accepted = await CallRepository(SupabaseService().client)
                  .updateCallStatus(callId, 'busy');
            }
            if (accepted) {
              wroteBusy = true;
              shouldAck = true;
            } else {
              // Ditolak server (status sudah berubah): lempar agar koordinator
              // tidak menandai sukses tanpa konfirmasi.
              shouldAck = false;
            }
          },
        );
        if (wroteBusy) count++;
        if (shouldAck) ackedIds.add(callId);
      } catch (e) {
        _logger.w('Gagal sinkronisasi busy native ($callId): $e');
      }
    }
    if (ackedIds.isNotEmpty) {
      if (ackBusyIds != null) {
        await ackBusyIds(ackedIds);
      } else if (useNativePeekAck) {
        try {
          await _callIntentChannel
              .invokeMethod('ackPendingBusyCallIds', {'ids': ackedIds});
        } catch (_) {}
      }
    }
    return count;
  }

  /// Menyinkronkan mode unlock sesi ('master', 'decoy', atau 'duress')
  /// ke SharedPreferences Dart dan layer native Android (`AegisNativeBridge`).
  static Future<void> syncSessionUnlockMode(String mode) async {
    final normalized = normalizeSessionUnlockMode(mode);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(sessionUnlockModeKey, normalized);
    } catch (_) {}

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('syncSessionMode', {
          'mode': normalized,
        });
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal menyinkronkan session mode ke native: $e');
        }
      }
    }
  }

  static Future<String> getSessionUnlockMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return normalizeSessionUnlockMode(prefs.getString(sessionUnlockModeKey));
    } catch (_) {
      return 'master';
    }
  }

  static bool _isAppLocked = true;
  static bool get isAppLocked => _isAppLocked;

  static const String _prefAppLocked = 'mekaar_app_locked_v1';
  static const String _prefLockedNotificationsEnabledPrefix =
      'locked_notifications_enabled_v1';
  static const String _prefLockedNotifActiveOwner =
      'mekaar_locked_notif_active_owner_v1';

  /// Menyinkronkan saklar "Notifikasi saat aplikasi terkunci" per-UID (bawaan Aktif)
  /// ke SharedPreferences & layer native Android beserta pemilik UID-nya.
  static Future<void> syncLockedNotificationsEnabled(
    bool enabled, {
    String? ownerUserId,
  }) async {
    final resolvedUid = ownerUserId ??
        (SupabaseService.isInitialized ? SupabaseService().currentUserId : null);
    final hasOwner = resolvedUid != null && resolvedUid.isNotEmpty;
    final effectiveEnabled = hasOwner ? enabled : true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(_prefLockedNotificationsEnabledPrefix)) {
        await prefs.remove(_prefLockedNotificationsEnabledPrefix);
      }
      await prefs.setString(
        _prefLockedNotifActiveOwner,
        hasOwner ? resolvedUid : '',
      );
      if (hasOwner) {
        await prefs.setBool(
          '${_prefLockedNotificationsEnabledPrefix}_$resolvedUid',
          effectiveEnabled,
        );
      }
    } catch (_) {}

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('syncLockedNotificationsEnabled', {
          'enabled': effectiveEnabled,
          'userId': hasOwner ? resolvedUid : '',
        });
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w(
            'Gagal menyinkronkan saklar notifikasi terkunci ke native: $e',
          );
        }
      }
    }
    if (_isAppLocked && !effectiveEnabled) {
      unawaited(NotificationService.cancelNonSosNotifications());
    }
  }

  static Future<void> resetLockedNotificationOwnerOnLogout() =>
      syncLockedNotificationsEnabled(true, ownerUserId: '');

  static Future<bool> getLockedNotificationsEnabled({String? userId}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final uid = userId ??
          (SupabaseService.isInitialized
              ? SupabaseService().currentUserId
              : null) ??
          prefs.getString(_prefLockedNotifActiveOwner);
      if (uid == null || uid.isEmpty) return true;
      return prefs.getBool('${_prefLockedNotificationsEnabledPrefix}_$uid') ??
          true;
    } catch (_) {
      return true;
    }
  }

  /// Versi fail-closed untuk evaluasi kebijakan terkunci: mengembalikan `null`
  /// bila UID pemilik atau SharedPreferences tidak terbaca.
  static Future<bool?> getLockedNotificationsEnabledOrNull({
    String? userId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final uid = userId ??
          (SupabaseService.isInitialized
              ? SupabaseService().currentUserId
              : null) ??
          prefs.getString(_prefLockedNotifActiveOwner);
      if (uid == null || uid.isEmpty) return null;
      return prefs.getBool('${_prefLockedNotificationsEnabledPrefix}_$uid') ??
          true;
    } catch (_) {
      return null;
    }
  }

  /// Menyinkronkan status kunci aplikasi ke layer native Android (`AegisNativeBridge.syncAppLocked`).
  static Future<void> syncAppLocked(bool locked) async {
    _isAppLocked = locked;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAppLocked, locked);
    } catch (_) {}

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('syncAppLocked', {
          'locked': locked,
        });
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal menyinkronkan status kunci aplikasi ke native: $e');
        }
      }
    }
  }

  static Future<bool> isAppLockedPersisted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefAppLocked) ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Mengambil salinan amplop buram dari staging native terenkripsi (`peekNativeOpaqueEnvelopes`),
  /// memasukkannya ke [OpaqueNotificationQueueService] terenkripsi D-17, lalu melakukan
  /// ack dua-tahap (`ackNativeOpaqueEnvelopes`) hanya untuk ID yang berhasil diproses.
  static Future<int> ingestNativeOpaqueEnvelopes({
    Future<String?> Function()? peekOverride,
    Future<bool> Function(List<String> ids)? ackOverride,
    OpaqueNotificationQueueService? queueOverride,
  }) async {
    if (peekOverride == null &&
        (kIsWeb || defaultTargetPlatform != TargetPlatform.android)) {
      return 0;
    }
    try {
      final raw = peekOverride != null
          ? await peekOverride()
          : await _callIntentChannel.invokeMethod<String>(
              'peekNativeOpaqueEnvelopes',
            );
      if (raw == null || raw.isEmpty || raw == '[]') return 0;
      final list = jsonDecode(raw);
      if (list is! List) return 0;

      final queue = queueOverride ?? OpaqueNotificationQueueService.instance;
      final ackIds = <String>[];
      var enqueuedCount = 0;
      for (final item in list) {
        if (item is Map) {
          final env = OpaqueQueueEnvelope.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (env.envelopeId.isEmpty) continue;
          final added = await queue.enqueue(env);
          if (added) enqueuedCount++;
          // Baik baru ditambahkan maupun sudah terdedup di antrean, aman di-ack dari staging.
          ackIds.add(env.envelopeId);
        }
      }
      if (ackIds.isNotEmpty) {
        if (ackOverride != null) {
          await ackOverride(ackIds);
        } else {
          await _callIntentChannel.invokeMethod('ackNativeOpaqueEnvelopes', {
            'ids': ackIds,
          });
        }
      }
      return enqueuedCount;
    } catch (_) {
      return 0;
    }
  }

  /// Menguras antrean buram D-17 secara kronologis untuk sesi terbuka [gate].
  static Future<OpaqueDrainReport> drainOpaqueQueueForActiveSession({
    required SessionVisibilityGate gate,
    required bool Function() isStillUnlocked,
    Future<OpaqueDrainVisibility> Function(OpaqueQueueEnvelope env)?
        resolverOverride,
    OpaqueNotificationQueueService? queueOverride,
    DateTime? nowUtc,
  }) async {
    final queue = queueOverride ?? OpaqueNotificationQueueService.instance;
    return queue.drainForUnlockedSession(
      nowUtc: nowUtc,
      shouldStop: () => !isStillUnlocked(),
      decryptAndClassify: (env) async {
        if (resolverOverride != null) {
          return await resolverOverride(env);
        }
        if (gate.isRoomHiddenInSession(
          roomId: env.roomId,
          otherUserId: env.senderId,
        )) {
          return OpaqueDrainVisibility.deferredForOtherSession;
        }
        return OpaqueDrainVisibility.visible;
      },
    );
  }

  /// Menangani push FCM check-in rute dari server (`trip_confirm` / `trip_delayed`) (`SG-01` & `EF-04`).
  static Future<void> _handleTripPush({
    required String type,
    required Map<String, dynamic> data,
    required String sessionMode,
  }) async {
    final tripId = data['tripId'] as String? ?? data['trip_id'] as String?;
    final isLocked = await isAppLockedPersisted();
    final lockedEnabled = await getLockedNotificationsEnabledOrNull();

    if (type == 'trip_confirm') {
      final userId = data['userId'] as String? ?? data['user_id'] as String?;
      final roomId = data['roomId'] as String? ?? data['room_id'] as String?;
      final isVaultRestricted = await _isVaultRestricted(
        roomId: roomId,
        actorId: userId,
      );
      final action = LockedNotificationPolicy.evaluate(
        isLocked: isLocked,
        lockedNotificationsEnabled: lockedEnabled,
        kind: LockedNotificationKind.trip,
        isVaultRestricted: isVaultRestricted,
        sessionMode: sessionMode,
      );
      if (action == LockedNotificationAction.suppressSilent) {
        return;
      }
      if (tripId == null || tripId.isEmpty) return;
      final isGeneric =
          isVaultRestricted || action == LockedNotificationAction.showGeneric;
      await NotificationService.showTripConfirmationNotification(
        tripId: tripId,
        destinationLabel: isGeneric ? 'Mekaar' : 'tujuan Anda',
        graceMinutes: 0,
      );
      return;
    }

    if (type == 'trip_delayed') {
      final userId = data['userId'] as String? ?? data['user_id'] as String?;
      final isVaultRestricted = await _isVaultRestricted(
        roomId: null,
        actorId: userId,
      );
      final action = LockedNotificationPolicy.evaluate(
        isLocked: isLocked,
        lockedNotificationsEnabled: lockedEnabled,
        kind: LockedNotificationKind.trip,
        isVaultRestricted: isVaultRestricted,
        sessionMode: sessionMode,
      );
      if (action == LockedNotificationAction.suppressSilent) {
        return;
      }
      if (isVaultRestricted || action == LockedNotificationAction.showGeneric) {
        await NotificationService.showNormalNotification(
          title: 'Mekaar',
          body: 'Peringatan perjalanan baru',
        );
        return;
      }
      final resolvedLocal = await resolveLocalCallerName(
        roomId: null,
        callerId: userId,
        isVaultLocked: isVaultRestricted,
      );
      final ownerName = resolvedLocal != 'Mekaar' ? resolvedLocal : 'Seseorang';
      await NotificationService.showNormalNotification(
        title: '⚠️ Terlambat Check-In — $ownerName',
        body: '$ownerName belum mengonfirmasi kedatangan perjalanan sesuai jadwal.',
      );
    }
  }

  /// Menangani push FCM bertipe `sos` secara seragam di background/foreground:
  /// - SG-13: hormati kebijakan decoy untuk kontak Vault.
  /// - SG-06: selesaikan nama korban secara lokal bila payload FCM minimal.
  static Future<void> _handleIncomingSosPush({
    required Map<String, dynamic> data,
    required String sessionMode,
    required bool isBackground,
  }) async {
    final userId = data['userId'] as String? ?? data['user_id'] as String?;
    final isVaultRestricted = await _isVaultRestricted(
      roomId: null,
      actorId: userId,
    );
    final isLocked =
        isBackground ? await isAppLockedPersisted() : _isAppLocked;
    final lockedEnabled = await getLockedNotificationsEnabledOrNull();
    final action = LockedNotificationPolicy.evaluate(
      isLocked: isLocked,
      lockedNotificationsEnabled: lockedEnabled,
      kind: LockedNotificationKind.sos,
      isVaultRestricted: isVaultRestricted,
      sessionMode: sessionMode,
    );
    if (action == LockedNotificationAction.suppressSilent) {
      return;
    }
    if (isBackground && !kIsWeb && Platform.isAndroid) {
      return;
    }

    final sessionId =
        data['sessionId'] as String? ?? data['session_id'] as String?;
    final dedupKey = _getDedupKey('sos', data);
    if (dedupKey != null && NotificationDedupService.isDuplicate(dedupKey)) {
      return;
    }
    if (dedupKey != null) {
      NotificationDedupService.markNotified(dedupKey);
    }

    final isGeneric = action == LockedNotificationAction.showGeneric;
    final rawName = data['victimName'] as String?;
    final resolvedLocal = isGeneric
        ? 'Mekaar'
        : await resolveLocalCallerName(
            roomId: null,
            callerId: userId,
            isVaultLocked: false,
          );
    final victimName = isGeneric
        ? null
        : ((rawName != null && rawName.trim().isNotEmpty)
            ? rawName.trim()
            : (resolvedLocal != 'Mekaar' ? resolvedLocal : 'Seseorang'));
    final title = isGeneric
        ? 'Mekaar'
        : ((data['title'] as String?)?.trim().isNotEmpty == true
            ? data['title'] as String
            : '🚨 DARURAT — $victimName');
    final body = isGeneric
        ? 'Peringatan darurat baru'
        : ((data['body'] as String?)?.trim().isNotEmpty == true
            ? data['body'] as String
            : '$victimName memicu sinyal darurat SOS! Tap untuk melihat lokasi.');

    await NotificationService.showLocalSOSNotification(
      title: title,
      body: body,
      data: data,
      route: NotificationRoute(
        type: NotificationRouteType.sos,
        sessionId: sessionId,
        userId: userId,
        userName: victimName,
      ),
    );
  }

  /// Kebijakan Opsi 2 + Fase 4:
  /// - `duress`: senyap total 100% untuk semua notifikasi (kecuali `device_command`).
  /// - `decoy`: membungkam pesan, panggilan, & SOS kontak Vault saja; non-Vault normal.
  /// - `master`: seluruh notifikasi berjalan normal.
  static bool shouldSuppressNotificationForSessionMode({
    required String sessionMode,
    required String type,
    required bool isVaultRestricted,
  }) {
    final kind = LockedNotificationPolicy.kindFromTypeString(type);
    if (kind == LockedNotificationKind.deviceCommand) {
      return false;
    }
    final action = LockedNotificationPolicy.evaluate(
      isLocked: false,
      lockedNotificationsEnabled: true,
      kind: kind,
      isVaultRestricted: isVaultRestricted,
      sessionMode: sessionMode,
    );
    return action == LockedNotificationAction.suppressSilent;
  }

  static Future<bool> _isVaultRestricted({
    required String? roomId,
    required String? actorId,
  }) async {
    final cleanRoomId = roomId?.trim() ?? '';
    final cleanActorId = actorId?.trim() ?? '';
    // W2f fail-closed: bila ID ruang maupun aktor sama-sama kosong, anggap unknown/restricted.
    if (cleanRoomId.isEmpty && cleanActorId.isEmpty) {
      return true;
    }
    try {
      final repo = PrivateContactRepository();
      if (!repo.isNativeVaultSynced) {
        return true;
      }
      final sets = await repo.readHiddenSetsStrict();
      if (cleanRoomId.isNotEmpty && sets.hiddenRooms.contains(cleanRoomId)) {
        return true;
      }
      if (cleanActorId.isNotEmpty &&
          sets.hiddenContacts.contains(cleanActorId)) {
        return true;
      }
      return false;
    } catch (_) {
      // Fail-closed: error baca storage vault dianggap restricted (generik).
      return true;
    }
  }

  /// Menyinkronkan peta nama lokal (hanya untuk ruang & kontak NON-cloaked)
  /// serta peta bisu per-ruang (`roomId -> mutedUntilEpochMs`) ke SharedPreferences Dart
  /// dan layer native Android (`AegisNativeBridge`).
  /// Mengembalikan `true` hanya bila sinkronisasi lokal & native berhasil.
  static Future<bool> syncNotificationNameMap({
    required Map<String, String> roomNames,
    required Map<String, bool> roomIsGroup,
    required Map<String, String> senderNames,
    Map<String, int>? mutedRooms,
    Map<String, String>? avatarUrls,
  }) async {
    var localOk = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefRoomNames, jsonEncode(roomNames));
      await prefs.setString(_prefRoomIsGroup, jsonEncode(roomIsGroup));
      await prefs.setString(_prefSenderNames, jsonEncode(senderNames));
      if (mutedRooms != null) {
        await prefs.setString(_prefMutedRooms, jsonEncode(mutedRooms));
      }
      localOk = true;
    } catch (_) {
      return false;
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final res = await _callIntentChannel.invokeMethod(
          'syncNotificationNameMap',
          {
            'roomNames': roomNames,
            'roomIsGroup': roomIsGroup,
            'senderNames': senderNames,
            'mutedRooms': ?mutedRooms,
            'avatarUrls': ?avatarUrls,
          },
        );
        return localOk && (res == null || res == true);
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal menyinkronkan peta nama notifikasi ke native: $e');
        }
        return false;
      }
    }
    return localOk;
  }

  /// Memperbarui status bisu satu ruang di cache lokal & native seketika
  /// setelah pengguna men-toggle mute tanpa menunggu refresh inbox penuh.
  static Future<void> updateSingleRoomMuteCache({
    required String roomId,
    required bool isMuted,
    DateTime? mutedUntil,
  }) async {
    if (roomId.isEmpty) return;
    final updated = <String, int>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefMutedRooms);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final k = entry.key.toString();
            final v = entry.value;
            if (v is num) {
              updated[k] = v.toInt();
            }
          }
        }
      }
      if (!isMuted) {
        updated.remove(roomId);
      } else if (mutedUntil == null) {
        updated[roomId] = 0;
      } else {
        updated[roomId] = mutedUntil.toUtc().millisecondsSinceEpoch;
      }
      await prefs.setString(_prefMutedRooms, jsonEncode(updated));
    } catch (_) {
      return;
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('syncNotificationNameMap', {
          'mutedRooms': updated,
        });
      } catch (_) {}
    }
  }

  /// Memeriksa apakah ruang sedang dibisukan dari cache lokal
  /// (`0` = permanen, `> 0` = belum kedaluwarsa terhadap `now`).
  static Future<bool> isRoomMuted(String? roomId, {DateTime? now}) async {
    if (roomId == null || roomId.isEmpty) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefMutedRooms);
      if (raw == null || raw.isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || !decoded.containsKey(roomId)) return false;
      final val = decoded[roomId];
      if (val is! num) return false;
      final untilMs = val.toInt();
      if (untilMs == 0) return true;
      if (untilMs > 0) {
        final nowMs = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
        return nowMs < untilMs;
      }
    } catch (_) {}
    return false;
  }

  /// Menyusun cuplikan isi notifikasi lokal dari kode tipe pesan (`msgType`).
  static String composeBodyFromMsgType(String? msgType) {
    switch (msgType?.toLowerCase()) {
      case 'image':
        return '📷 Gambar';
      case 'video':
        return '🎥 Video';
      case 'audio':
      case 'voice':
        return '🎵 Pesan Suara';
      case 'file':
      case 'document':
        return '📄 Dokumen';
      case 'location':
        return '📍 Lokasi';
      default:
        return 'Pesan baru masuk';
    }
  }

  /// Menyelesaikan judul & isi notifikasi pesan secara lokal dari peta nama
  /// (mengabaikan field nama di payload push, mengutamakan gerbang [isVaultLocked]).
  static Future<
    ({
      String title,
      String body,
      bool isGroup,
      String? groupName,
      String? senderName,
    })
  >
  resolveLocalMessageDisplay({
    required String? roomId,
    required String? senderId,
    required String? msgType,
    required bool isVaultLocked,
  }) async {
    if (isVaultLocked) {
      return (
        title: 'Mekaar',
        body: 'Pesan baru masuk',
        isGroup: false,
        groupName: null,
        senderName: null,
      );
    }

    String? roomName;
    String? senderName;
    bool isGroup = false;

    try {
      final prefs = await SharedPreferences.getInstance();
      final roomRaw = prefs.getString(_prefRoomNames);
      if (roomRaw != null && roomId != null && roomId.isNotEmpty) {
        final decoded = jsonDecode(roomRaw);
        if (decoded is Map && decoded[roomId] is String) {
          final v = (decoded[roomId] as String).trim();
          if (v.isNotEmpty) roomName = v;
        }
      }
      final groupRaw = prefs.getString(_prefRoomIsGroup);
      if (groupRaw != null && roomId != null && roomId.isNotEmpty) {
        final decoded = jsonDecode(groupRaw);
        if (decoded is Map && decoded[roomId] == true) {
          isGroup = true;
        }
      }
      final senderRaw = prefs.getString(_prefSenderNames);
      if (senderRaw != null && senderId != null && senderId.isNotEmpty) {
        final decoded = jsonDecode(senderRaw);
        if (decoded is Map && decoded[senderId] is String) {
          final v = (decoded[senderId] as String).trim();
          if (v.isNotEmpty) senderName = v;
        }
      }
    } catch (_) {}

    final bodySnippet = composeBodyFromMsgType(msgType);

    if (isGroup && roomName != null) {
      return (
        title: roomName,
        body: senderName != null ? '$senderName: $bodySnippet' : bodySnippet,
        isGroup: true,
        groupName: roomName,
        senderName: senderName,
      );
    }

    final resolvedTitle = roomName ?? senderName;
    if (resolvedTitle != null) {
      return (
        title: resolvedTitle,
        body: bodySnippet,
        isGroup: false,
        groupName: null,
        senderName: senderName,
      );
    }

    return (
      title: 'Mekaar',
      body: 'Pesan baru masuk',
      isGroup: false,
      groupName: null,
      senderName: null,
    );
  }

  /// Menyelesaikan nama pemanggil panggilan secara lokal (peta nama -> generik).
  static Future<String> resolveLocalCallerName({
    required String? roomId,
    required String? callerId,
    required bool isVaultLocked,
    bool isIncoming = false,
  }) async {
    final fallback = isIncoming ? 'Panggilan Masuk' : 'Mekaar';
    if (isVaultLocked) return fallback;
    try {
      final prefs = await SharedPreferences.getInstance();
      final roomRaw = prefs.getString(_prefRoomNames);
      if (roomRaw != null && roomId != null && roomId.isNotEmpty) {
        final decoded = jsonDecode(roomRaw);
        if (decoded is Map && decoded[roomId] is String) {
          final v = (decoded[roomId] as String).trim();
          if (v.isNotEmpty) return v;
        }
      }
      final senderRaw = prefs.getString(_prefSenderNames);
      if (senderRaw != null && callerId != null && callerId.isNotEmpty) {
        final decoded = jsonDecode(senderRaw);
        if (decoded is Map && decoded[callerId] is String) {
          final v = (decoded[callerId] as String).trim();
          if (v.isNotEmpty) return v;
        }
      }
    } catch (_) {}
    return fallback;
  }

  /// Sinkronisasi daftar kontak & room rahasia (Vault) ke layer native Android.
  /// Ini memungkinkan penyamaran notifikasi 0ms tanpa membangunkan Dart VM.
  /// Mengembalikan `true` hanya bila channel native mengonfirmasi sukses.
  static Future<bool> syncVaultState({
    required List<String> hiddenRoomIds,
    required List<String> hiddenContactUserIds,
    required bool isVaultUnlocked,
  }) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final res = await _callIntentChannel.invokeMethod('syncVaultState', {
          'hiddenRoomIds': hiddenRoomIds,
          'hiddenContactUserIds': hiddenContactUserIds,
          'isVaultUnlocked': isVaultUnlocked,
        });
        return res == null || res == true;
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal menyinkronkan status vault ke native: $e');
        }
        return false;
      }
    }
    return true;
  }

  /// Menghapus seluruh state native (prefs vault & peta nama) saat logout/hapus akun (P-05).
  static Future<void> clearNativeNotificationState() async {
    resetNativeVaultSyncSignatures();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _callIntentChannel.invokeMethod('clearNativeNotificationState');
      } catch (e) {
        if (e is! MissingPluginException &&
            !e.toString().contains('MissingPluginException')) {
          _logger.w('Gagal membersihkan state notifikasi native: $e');
        }
      }
    }
  }

  /// Mengirim push notifikasi cadangan via Supabase Edge Function 'send-push-notification'.
  /// Dipanggil dari client saat mengirim pesan / panggilan agar penerima tetap
  /// menerima notifikasi meskipun webhook database belum/tidak terkonfigurasi.
  static Future<void> dispatchPushFallback({
    required String type,
    required Map<String, dynamic> record,
  }) async {
    try {
      final client = SupabaseService().client;
      if (client.auth.currentUser == null) return;

      final tableName = type == 'call' ? 'calls' : 'messages';
      final payload = {
        'type': 'INSERT',
        'table': tableName,
        'schema': 'public',
        'record': record,
      };

      // Panggil Edge Function 'send-push-notification'
      final response = await client.functions.invoke(
        'send-push-notification',
        body: payload,
      );

      _logger.d('Push fallback dispatch status ($type): ${response.status}');
    } catch (e) {
      // Fallback diam: tidak memblokir alur utama jika Edge Function offline / belum dideploy
      _logger.d('Push fallback dispatch dilewati: $e');
    }
  }

  static Future<void> updateFcmTokenInSupabase(String token) async {
    try {
      final client = SupabaseService().client;
      final userId = client.auth.currentUser?.id;
      if (userId != null) {
        // 1. Registrasi device + FCM token ke tabel user_devices
        final repo = DeviceRepository(client);
        await repo.registerDevice(fcmToken: token, forUserId: userId);

        // 2. Direct fallback update ke profiles.fcm_token untuk memastikan
        // query Edge Function selalu menemukan token penerima
        try {
          await client.from('profiles').update({
            'fcm_token': token,
            'fcm_token_updated_at': DateTime.now().toIso8601String(),
          }).eq('id', userId);
        } catch (_) {}

        _logger.i('FCM token registered via DeviceRepository & profiles (length: ${token.length})');
      }
    } catch (e) {
      _logger.w('Gagal menyimpan token FCM ke Supabase: $e');
    }
  }

  /// Bangun [NotificationRoute] dari data FCM untuk navigasi tap notifikasi.
  static NotificationRoute _routeFromMessage(RemoteMessage message) {
    final data = message.data;
    final type = data['type'] as String? ?? 'message';
    switch (type) {
      case 'call':
        return NotificationRoute(
          type: NotificationRouteType.call,
          roomId: data['roomId'] as String? ?? data['room_id'] as String?,
          callId: data['callId'] as String? ?? data['call_id'] as String?,
          callerId: data['callerId'] as String? ?? data['caller_id'] as String?,
          callType: data['callType'] as String?,
        );
      case 'sos':
        return NotificationRoute(
          type: NotificationRouteType.sos,
          sessionId: data['sessionId'] as String? ?? data['session_id'] as String?,
          userId: data['userId'] as String? ?? data['user_id'] as String?,
          userName: data['victimName'] as String?,
        );
      default:
        return NotificationRoute(
          type: NotificationRouteType.message,
          roomId: data['roomId'] as String? ?? data['room_id'] as String?,
        );
    }
  }

  @visibleForTesting
  static bool isValidRouteTarget(NotificationRoute route) =>
      _routeHasTarget(route);

  @visibleForTesting
  static void handleCallIntentPayloadForTest(
    Map<String, dynamic> data,
    Function(NotificationRoute route) onNotificationClick,
  ) =>
      _handleCallIntentPayload(data, onNotificationClick);

  static bool _routeHasTarget(NotificationRoute route) {
    switch (route.type) {
      case NotificationRouteType.message:
        return route.roomId != null && route.roomId!.isNotEmpty;
      case NotificationRouteType.call:
        if (route.isOutgoingCallback) {
          return route.roomId != null && route.callerId != null;
        }
        return route.callId != null && route.callId!.isNotEmpty;
      case NotificationRouteType.sos:
        return route.sessionId != null && route.sessionId!.isNotEmpty;
      case NotificationRouteType.chatRequests:
        return true;
    }
  }

  /// Generate dedup key berdasarkan tipe notifikasi.
  /// Digunakan untuk mencegah notifikasi ganda dari Realtime + FCM.
  static String? _getDedupKey(String type, Map<String, dynamic> data) {
    switch (type) {
      case 'message':
        final msgId = (data['messageId'] ?? data['message_id'] ?? data['id']) as String?;
        if (msgId != null && msgId.isNotEmpty) return 'msg_$msgId';
        // Fallback: gunakan roomId + timestamp
        final roomId = (data['roomId'] ?? data['room_id']) as String?;
        return (roomId != null && roomId.isNotEmpty)
            ? 'msg_fcm_${roomId}_${DateTime.now().millisecondsSinceEpoch ~/ 1000}'
            : null;
      case 'call':
        final callId = (data['callId'] ?? data['call_id'] ?? data['id']) as String?;
        if (callId != null && callId.isNotEmpty) return 'call_$callId';
        final roomId = (data['roomId'] ?? data['room_id']) as String?;
        return (roomId != null && roomId.isNotEmpty) ? 'call_$roomId' : null;
      case 'sos':
        final sessionId = (data['sessionId'] ?? data['session_id'] ?? data['id']) as String?;
        return (sessionId != null && sessionId.isNotEmpty) ? 'sos_$sessionId' : null;
      default:
        return null;
    }
  }
}
