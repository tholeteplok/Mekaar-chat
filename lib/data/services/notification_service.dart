import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:logger/logger.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/constants/colors.dart';
import '../repositories/call_repository.dart';
import '../repositories/notification_preferences_repository.dart';
import '../repositories/trip_repository.dart';
import '../services/supabase_service.dart';
import 'alarm_service.dart';
import '../../core/navigation/app_navigator.dart';
import '../../core/services/session_visibility_gate.dart';
import '../../core/services/haptic_service.dart';
import '../../core/utils/call_history_presenter.dart';
import '../../core/widgets/mekaar_in_app_notification_banner.dart';

/// Jenis navigasi yang dihasilkan dari tap notifikasi.
enum NotificationRouteType { message, call, sos, chatRequests }

enum PostUnlockRouteTarget { openRoute, chatListSilent, deferVaultSosSilent }

/// Payload terstruktur untuk navigasi saat notifikasi diketuk.
///
/// Dikodekan sebagai JSON di field `payload` local notification maupun data
/// FCM sehingga tap selalu membuka layar yang tepat (chat, panggilan masuk,
/// atau viewer SOS) — bukan hanya membaca roomId.
class NotificationRoute {
  final NotificationRouteType type;

  // Message
  final String? roomId;
  final String? chatName;
  final String? chatAvatar;
  final String? chatAvatarUrl;
  final bool isGuardian;
  final String? otherUserId;
  final bool isGroup;
  final String? groupName;

  // Call
  final String? callId;
  final String? callerId;
  final String? callerName;
  final String? callerAvatarUrl;
  final String? callType;
  final bool isOutgoingCallback;

  // SOS
  final String? sessionId;
  final String? userId;
  final String? userName;

  const NotificationRoute({
    required this.type,
    this.roomId,
    this.chatName,
    this.chatAvatar,
    this.chatAvatarUrl,
    this.isGuardian = false,
    this.otherUserId,
    this.isGroup = false,
    this.groupName,
    this.callId,
    this.callerId,
    this.callerName,
    this.callerAvatarUrl,
    this.callType,
    this.isOutgoingCallback = false,
    this.sessionId,
    this.userId,
    this.userName,
  });

  Map<String, dynamic> toJson() => {
    'type': type.name,
    'roomId': roomId,
    'chatName': chatName,
    'chatAvatar': chatAvatar,
    'chatAvatarUrl': chatAvatarUrl,
    'isGuardian': isGuardian,
    'otherUserId': otherUserId,
    'isGroup': isGroup,
    'groupName': groupName,
    'callId': callId,
    'callerId': callerId,
    'callerName': callerName,
    'callerAvatarUrl': callerAvatarUrl,
    'callType': callType,
    'isOutgoingCallback': isOutgoingCallback,
    'sessionId': sessionId,
    'userId': userId,
    'userName': userName,
  };

  String encodePayload() => jsonEncode(toJson());

  static NotificationRoute? fromPayload(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, dynamic>) return null;
      final typeName = decoded['type'] as String?;
      NotificationRouteType? type;
      for (final t in NotificationRouteType.values) {
        if (t.name == typeName) {
          type = t;
          break;
        }
      }
      if (type == null) return null;
      return NotificationRoute(
        type: type,
        roomId: decoded['roomId'] as String?,
        chatName: decoded['chatName'] as String?,
        chatAvatar: decoded['chatAvatar'] as String?,
        chatAvatarUrl: decoded['chatAvatarUrl'] as String?,
        isGuardian: decoded['isGuardian'] == true,
        otherUserId: decoded['otherUserId'] as String?,
        isGroup: decoded['isGroup'] == true,
        groupName: decoded['groupName'] as String?,
        callId: decoded['callId'] as String?,
        callerId: decoded['callerId'] as String?,
        callerName: decoded['callerName'] as String?,
        callerAvatarUrl: decoded['callerAvatarUrl'] as String?,
        callType: decoded['callType'] as String?,
        isOutgoingCallback: decoded['isOutgoingCallback'] == true,
        sessionId: decoded['sessionId'] as String?,
        userId: decoded['userId'] as String?,
        userName: decoded['userName'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Top-level background notification action handler (terminated/background isolate).
/// Wajib anotasi `@pragma('vm:entry-point')` agar Flutter AOT compiler
/// mempertahankan simbol ini saat aplikasi tidak sedang berjalan.
@pragma('vm:entry-point')
Future<void> notificationTapBackground(NotificationResponse response) async {
  await NotificationService.handleBackgroundNotificationResponse(response);
}

class NotificationService {
  static PostUnlockRouteTarget resolvePostUnlockNotificationTarget({
    required NotificationRoute route,
    required SessionVisibilityGate gate,
    bool isCallStillRinging = true,
  }) {
    if (route.type == NotificationRouteType.message) {
      if (gate.isRoomHiddenInSession(
        roomId: route.roomId,
        otherUserId: route.otherUserId,
      )) {
        return PostUnlockRouteTarget.chatListSilent;
      }
      return PostUnlockRouteTarget.openRoute;
    }
    if (route.type == NotificationRouteType.call) {
      if (!route.isOutgoingCallback && !isCallStillRinging) {
        return PostUnlockRouteTarget.chatListSilent;
      }
      if (gate.isRoomHiddenInSession(
        roomId: route.roomId,
        otherUserId: route.callerId,
      )) {
        return PostUnlockRouteTarget.chatListSilent;
      }
      return PostUnlockRouteTarget.openRoute;
    }
    if (route.type == NotificationRouteType.sos) {
      if (gate.isRoomHiddenInSession(
        roomId: route.roomId,
        otherUserId: route.userId,
      )) {
        return PostUnlockRouteTarget.deferVaultSosSilent;
      }
      return PostUnlockRouteTarget.openRoute;
    }
    if (route.type == NotificationRouteType.chatRequests) {
      if (gate.isDuress) {
        return PostUnlockRouteTarget.chatListSilent;
      }
      return PostUnlockRouteTarget.openRoute;
    }
    return PostUnlockRouteTarget.openRoute;
  }
  static const int incomingCallNotificationId = 7001;
  static const int sosNotificationId = 999;
  static const int maskedVictimNotificationId = 888;
  static const String actionCallAccept = 'call_accept';
  static const String actionCallDecline = 'call_decline';

  @visibleForTesting
  static Future<void> Function(Map<String, dynamic> event)?
      debugNotificationSink;
  static const String messageChannelId = 'mekaar_message_channel_v3';
  static const String groupMessageChannelId = 'mekaar_group_message_channel_v1';
  static const String incomingCallChannelId = 'mekaar_calls_channel_v2';
  static const String missedCallChannelId = 'mekaar_missed_calls_channel_v2';
  static const String sosChannelId = 'mekaar_sos_channel_v2';
  static const String legacyCallChannelId = 'mekaar_call_channel';
  static const String legacySosChannelId = 'mekaar_sos_channel';
  static const String legacyMessageChannelId = 'mekaar_message_channel_v2';
  static const String legacyOldMessageChannelId = 'mekaar_message_channel';
  static const String _pendingBgActionsKey =
      'mekaar_pending_bg_notification_actions';
  static final Logger _logger = Logger();
  static final FlutterLocalNotificationsPlugin _localNotificationsPlugin =
      FlutterLocalNotificationsPlugin();
  static final Set<int> _activeMessageNotificationIds = <int>{};
  static final Set<int> _activeTripNotificationIds = <int>{};
  static final Set<int> _activeCallNotificationIds = <int>{};

  @visibleForTesting
  static Future<void> Function(int id)? debugCancelHook;

  @visibleForTesting
  static Set<int> get debugActiveMessageNotificationIds =>
      Set.unmodifiable(_activeMessageNotificationIds);

  @visibleForTesting
  static Set<int> get debugActiveTripNotificationIds =>
      Set.unmodifiable(_activeTripNotificationIds);

  @visibleForTesting
  static void debugTrackMessageNotificationId(int id) =>
      _activeMessageNotificationIds.add(id);

  @visibleForTesting
  static void debugTrackTripNotificationId(int id) =>
      _activeTripNotificationIds.add(id);

  @visibleForTesting
  static void debugResetTrackedIds() {
    _activeMessageNotificationIds.clear();
    _activeTripNotificationIds.clear();
  }

  // Notification Masking (blind spot #2): saat true, notifikasi di HP korban
  // disamarkan (teks benign) agar pelaku tidak curiga. Default aktif.
  static bool maskingEnabled = true;

  /// Callback untuk navigasi saat user mengetuk local notification.
  /// Menerima [NotificationRoute] terstruktur (message/call/sos).
  static Function(NotificationRoute route)? _onNotificationTap;

  @visibleForTesting
  static void setOnNotificationTapForTest(
    Function(NotificationRoute route)? handler,
  ) {
    _onNotificationTap = handler;
  }

  /// Callback navigasi khusus notifikasi konfirmasi kedatangan Auto
  /// Check-In (buka TripArrivalConfirmScreen).
  static Function(String tripId)? _onTripNotificationTap;

  /// Callback saat pengguna menekan action button LANGSUNG di notification
  /// tray ("Sudah Sampai"/"Tunda 15 Menit") tanpa membuka app.
  static Function(String tripId, {required bool arrived, int? snoozeMinutes})?
  _onTripAction;

  /// Callback khusus saat pengguna menekan tombol aksi "Jawab" atau "Tolak" pada notifikasi panggilan masuk.
  static Function(NotificationRoute route, {required bool accept})?
  _onCallAction;

  /// Prefix payload untuk membedakan notifikasi trip dari notifikasi chat biasa.
  static const String _tripPayloadPrefix = 'trip:';

  /// Kategori aksi iOS (DarwinNotificationCategory) agar tombol tray
  /// 'Sudah Sampai'/'Tunda 15 Menit' & 'Jawab'/'Tolak' tampil di iOS (N-15).
  @visibleForTesting
  static List<DarwinNotificationCategory> buildIosNotificationCategories() {
    return <DarwinNotificationCategory>[
      DarwinNotificationCategory(
        'trip_confirmation',
        actions: <DarwinNotificationAction>[
          DarwinNotificationAction.plain(
            'trip_confirm_arrived',
            'Sudah Sampai',
          ),
          DarwinNotificationAction.plain(
            'trip_snooze_15',
            'Tunda 15 Menit',
          ),
        ],
      ),
      DarwinNotificationCategory(
        'incoming_call',
        actions: <DarwinNotificationAction>[
          DarwinNotificationAction.plain(
            actionCallAccept,
            'Jawab',
            options: <DarwinNotificationActionOption>{
              DarwinNotificationActionOption.foreground,
            },
          ),
          DarwinNotificationAction.plain(
            actionCallDecline,
            'Tolak',
            options: <DarwinNotificationActionOption>{
              DarwinNotificationActionOption.destructive,
            },
          ),
        ],
      ),
    ];
  }

  static Future<void> initialize({
    Function(NotificationRoute route)? onNotificationTap,
    Function(String tripId)? onTripNotificationTap,
    Function(String tripId, {required bool arrived, int? snoozeMinutes})?
    onTripAction,
    Function(NotificationRoute route, {required bool accept})? onCallAction,
  }) async {
    _onNotificationTap = onNotificationTap;
    _onTripNotificationTap = onTripNotificationTap;
    _onTripAction = onTripAction;
    _onCallAction = onCallAction;
    try {
      const androidSettings = AndroidInitializationSettings(
        '@drawable/ic_stat_mekaar',
      );
      final iosSettings = DarwinInitializationSettings(
        requestAlertPermission: true,
        requestBadgePermission: true,
        requestSoundPermission: true,
        notificationCategories: buildIosNotificationCategories(),
      );
      final initSettings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );
      await _localNotificationsPlugin.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: _onDidReceiveNotificationResponse,
        onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
      );
      await _createNotificationChannels();

      // Minta izin notifikasi runtime Android 13+ (POST_NOTIFICATIONS)
      final androidImpl = _localNotificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidImpl?.requestNotificationsPermission();

      _logger.i(
        "Notification Service Initialized (Flutter Local Notifications)",
      );
    } catch (e) {
      _logger.w(
        "Notification Service: Gagal inisialisasi native driver (fallback aktif): $e",
      );
    }
  }

  /// Mendaftarkan Android Notification Channels secara eksplisit agar sistem OS
  /// memberikan prioritas tinggi, getaran, dan suara saat aplikasi di background/ditutup.
  static Future<void> _createNotificationChannels() async {
    final androidImpl = _localNotificationsPlugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (androidImpl == null) return;

    try {
      // Hapus channel legacy agar cache penting / entri ganda di setelan sistem dibersihkan (N-13 / N-14).
      // Kepemilikan konfigurasi channel utama (pesan, grup, panggilan, missed call, SOS) dipegang
      // penuh secara tunggal oleh layer Kotlin di MainActivity & masing-masing manager.
      for (final legacyId in const [
        legacyOldMessageChannelId,
        legacyMessageChannelId,
        legacyCallChannelId,
        legacySosChannelId,
      ]) {
        try {
          await androidImpl.deleteNotificationChannel(channelId: legacyId);
        } catch (_) {}
      }
    } catch (e) {
      _logger.w('Gagal membersihkan notification channels legacy Android: $e');
    }
  }

  /// Handler saat user mengetuk local notification ATAU menekan action button.
  static void _onDidReceiveNotificationResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;

    // Tangani aksi panggilan "Jawab" atau "Tolak" langsung dari notification tray
    if (response.actionId == actionCallAccept ||
        response.actionId == actionCallDecline) {
      final route = NotificationRoute.fromPayload(payload);
      if (route != null) {
        final isAccept = response.actionId == actionCallAccept;
        _logger.i(
          'Call notification action: ${isAccept ? "Accept" : "Decline"}, callId: ${route.callId}',
        );
        cancelIncomingCallNotification(callId: route.callId);
        _onCallAction?.call(route, accept: isAccept);
        return;
      }
    }

    if (payload.startsWith(_tripPayloadPrefix)) {
      final tripId = payload.substring(_tripPayloadPrefix.length);

      switch (response.actionId) {
        case 'trip_confirm_arrived':
          _logger.i("Trip action: konfirmasi tiba, tripId: $tripId");
          _onTripAction?.call(tripId, arrived: true);
          return;
        case 'trip_snooze_15':
          _logger.i("Trip action: tunda 15 menit, tripId: $tripId");
          _onTripAction?.call(tripId, arrived: false, snoozeMinutes: 15);
          return;
      }

      _logger.i("Local notification tapped, tripId: $tripId");
      _onTripNotificationTap?.call(tripId);
      return;
    }

    _logger.i("Local notification tapped, roomId: $payload");

    // Coba decode payload terstruktur terlebih dahulu.
    final route = NotificationRoute.fromPayload(payload);
    if (route != null) {
      _logger.i("Local notification tapped → ${route.type}");
      _onNotificationTap?.call(route);
      return;
    }

    // Fallback legacy: payload adalah roomId pesan chat.
    _onNotificationTap?.call(
      NotificationRoute(type: NotificationRouteType.message, roomId: payload),
    );
  }

  /// Algoritma hashing 32-bit yang identik dengan `java.lang.String.hashCode()`.
  /// Memastikan hasil integer hash antara Dart dan Kotlin Android menghasilkan ID yang sama.
  static int _javaHashCode(String s) {
    var h = 0;
    for (var i = 0; i < s.length; i++) {
      h = (31 * h + s.codeUnitAt(i)) & 0xFFFFFFFF;
    }
    if (h >= 0x80000000) {
      h -= 0x100000000;
    }
    return h;
  }

  /// Menghitung ID notifikasi deterministik berbasis roomId atau route.
  /// Memastikan notifikasi baru dalam percakapan yang sama saling menimpa
  /// (in-place update) di status bar dan tidak memunculkan notifikasi ganda.
  static int getMessageNotificationId(
    String? roomId, [
    NotificationRoute? route,
  ]) {
    final effectiveKey = (roomId != null && roomId.isNotEmpty)
        ? 'room_$roomId'
        : (route?.roomId != null && route!.roomId!.isNotEmpty)
        ? 'room_${route.roomId}'
        : (route?.chatName ?? 'mekaar_msg');
    final rawId = _javaHashCode(effectiveKey).abs() % (1 << 31);
    return rawId == 0 ? 1 : rawId;
  }

  /// Override status izin notifikasi sistem OS (khusus unit/widget testing).
  @visibleForTesting
  static bool? overrideNotificationsEnabled;

  /// Memeriksa apakah notifikasi aplikasi diizinkan oleh sistem operasi Android/iOS.
  static Future<bool> areNotificationsEnabled() async {
    if (overrideNotificationsEnabled != null) {
      return overrideNotificationsEnabled!;
    }

    try {
      if (Platform.isAndroid) {
        final androidImpl = _localNotificationsPlugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        final areEnabled = await androidImpl?.areNotificationsEnabled();
        if (areEnabled != null) return areEnabled;
        return await Permission.notification.status.isGranted;
      } else if (Platform.isIOS) {
        return await Permission.notification.status.isGranted;
      }
      return true;
    } catch (e) {
      _logger.w('Gagal memeriksa status izin notifikasi OS: $e');
      return true;
    }
  }

  /// Memastikan pemanggilan `show()` aman meski driver platform lokal belum
  /// terinisialisasi (mis. pada unit/widget test atau platform non-mobile).
  static Future<void> _safeShowNotification({
    required int id,
    required String title,
    required String body,
    required NotificationDetails notificationDetails,
    required String contextLabel,
    String? payload,
  }) async {
    try {
      await _localNotificationsPlugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: notificationDetails,
        payload: payload,
      );
    } catch (e) {
      _logger.e("NotificationService: Gagal menampilkan $contextLabel: $e");
    }
  }

  /// Memastikan pemanggilan `cancel()` aman meski driver platform lokal belum
  /// terinisialisasi (mis. `LateInitializationError` di widget test).
  static Future<void> _safeCancelNotification(int id) async {
    final hook = debugCancelHook;
    if (hook != null) {
      await hook(id);
      return;
    }
    try {
      await _localNotificationsPlugin.cancel(id: id);
    } catch (_) {}
  }

  /// Batalkan notifikasi pesan untuk [roomId] tertentu (misal saat room dibuka).
  static Future<void> cancelMessageNotification(String roomId) async {
    final notificationId = getMessageNotificationId(roomId);
    _activeMessageNotificationIds.remove(notificationId);
    await _safeCancelNotification(notificationId);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('cancelMessageNotification', {'roomId': roomId});
      } catch (_) {}
    }
  }

  /// Batalkan seluruh notifikasi pesan (misal saat seluruh pesan terbaca / badge 0).
  ///
  /// Sengaja **terbatas hanya ke notifikasi pesan** (tidak pernah memanggil
  /// `cancelAll()`) agar alert SOS, konfirmasi trip, panggilan, dan masking
  /// tetap aman di tray sistem.
  static Future<void> cancelAllMessageNotifications() async {
    final idsToCancel = _activeMessageNotificationIds.toList();
    _activeMessageNotificationIds.clear();
    for (final id in idsToCancel) {
      if (id == sosNotificationId ||
          id == maskedVictimNotificationId ||
          id == incomingCallNotificationId ||
          _activeCallNotificationIds.contains(id) ||
          _activeTripNotificationIds.contains(id)) {
        continue;
      }
      await _safeCancelNotification(id);
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('cancelAllMessageNotifications');
      } catch (_) {}
    }
  }

  /// Membatalkan seluruh notifikasi non-SOS (pesan, panggilan, trip) + dering panggilan
  /// tanpa pernah memanggil `cancelAll()` atau mematikan alarm SOS aktif.
  static Future<void> cancelNonSosNotifications() async {
    await AlarmService.stopCallRingtone();
    final idsToCancel = <int>{
      ..._activeMessageNotificationIds,
      ..._activeCallNotificationIds,
      ..._activeTripNotificationIds,
      incomingCallNotificationId,
    };
    _activeMessageNotificationIds.clear();
    _activeCallNotificationIds.clear();
    _activeTripNotificationIds.clear();
    for (final id in idsToCancel) {
      if (id == sosNotificationId || id == maskedVictimNotificationId) {
        continue;
      }
      await _safeCancelNotification(id);
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('cancelNonSosNotifications');
      } catch (_) {}
    }
  }

  /// Sapu bersih seluruh notifikasi aktif di tray OS (misal saat Mode Duress diaktifkan).
  static Future<void> cancelAllNotifications() async {
    await AlarmService.stopCallRingtone();
    await AlarmService.stopSOSAlarm();
    _activeMessageNotificationIds.clear();
    _activeCallNotificationIds.clear();
    _activeTripNotificationIds.clear();
    try {
      await _localNotificationsPlugin.cancelAll();
    } catch (_) {}
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('cancelAllNotifications');
      } catch (_) {}
    }
  }

  static Future<bool> _ensureSupabaseInitializedInBackground() async {
    if (SupabaseService.isInitialized) return true;
    const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
    const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
    if (supabaseUrl.isEmpty || supabaseAnonKey.isEmpty) return false;
    try {
      await Supabase.initialize(
        url: supabaseUrl,
        publishableKey: supabaseAnonKey,
      );
      SupabaseService.markInitialized();
      return true;
    } catch (_) {
      return SupabaseService.isInitialized;
    }
  }

  static Future<void> _enqueuePendingBackgroundAction(
    Map<String, dynamic> action,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existingRaw = prefs.getString(_pendingBgActionsKey);
      final List<Map<String, dynamic>> queue = <Map<String, dynamic>>[];
      if (existingRaw != null && existingRaw.isNotEmpty) {
        final decoded = jsonDecode(existingRaw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              queue.add(Map<String, dynamic>.from(item));
            }
          }
        }
      }
      queue.add(action);
      await prefs.setString(_pendingBgActionsKey, jsonEncode(queue));
    } catch (e) {
      _logger.w('Gagal menyimpan antrean aksi notifikasi background: $e');
    }
  }

  /// Memproses tombol aksi notifikasi saat aplikasi di background/terminated.
  /// Jika isolat atau jaringan gagal, aksi diantrekan ke [SharedPreferences]
  /// untuk disinkronkan ulang saat aplikasi dibuka ([flushPendingBackgroundActions]).
  static Future<void> handleBackgroundNotificationResponse(
    NotificationResponse response, {
    Future<void> Function(
      String tripId, {
      required bool arrived,
      int? snoozeMinutes,
    })?
    tripExecutor,
    Future<void> Function(String callId)? callDeclineExecutor,
    Future<bool> Function(String callId)? callDeclineResultExecutor,
  }) async {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;

    if (response.actionId == actionCallDecline) {
      final route = NotificationRoute.fromPayload(payload);
      final callId = route?.callId;
      if (callId == null || callId.isEmpty) return;
      await cancelIncomingCallNotification(callId: callId);

      try {
        bool accepted = false;
        if (callDeclineResultExecutor != null) {
          accepted = await callDeclineResultExecutor(callId);
        } else if (callDeclineExecutor != null) {
          await callDeclineExecutor(callId);
          accepted = true;
        } else {
          WidgetsFlutterBinding.ensureInitialized();
          final ready = await _ensureSupabaseInitializedInBackground();
          if (!ready) {
            throw StateError('Supabase tidak tersedia di background isolate');
          }
          accepted = await CallRepository(SupabaseService().client)
              .updateCallStatus(
                callId,
                'declined',
                endedAt: DateTime.now().toUtc(),
              );
        }
        if (!accepted) {
          await _enqueuePendingBackgroundAction({
            'kind': 'call_decline',
            'callId': callId,
            'ts': DateTime.now().toUtc().toIso8601String(),
          });
        }
      } catch (e) {
        _logger.w('Antrekan tolak panggilan background ($callId): $e');
        await _enqueuePendingBackgroundAction({
          'kind': 'call_decline',
          'callId': callId,
          'ts': DateTime.now().toUtc().toIso8601String(),
        });
      }
      return;
    }

    if (payload.startsWith(_tripPayloadPrefix)) {
      final tripId = payload.substring(_tripPayloadPrefix.length);
      final isArrived = response.actionId == 'trip_confirm_arrived';
      final isSnooze = response.actionId == 'trip_snooze_15';
      if (!isArrived && !isSnooze) return;

      await cancelTripConfirmationNotification(tripId);
      final snoozeMinutes = isSnooze ? 15 : null;

      try {
        if (tripExecutor != null) {
          await tripExecutor(
            tripId,
            arrived: isArrived,
            snoozeMinutes: snoozeMinutes,
          );
        } else {
          WidgetsFlutterBinding.ensureInitialized();
          final ready = await _ensureSupabaseInitializedInBackground();
          if (!ready) {
            throw StateError('Supabase tidak tersedia di background isolate');
          }
          final repo = TripRepository(SupabaseService());
          if (isArrived) {
            await repo.confirmArrivalManually(tripId);
          } else if (snoozeMinutes != null) {
            await repo.snoozeTrip(tripId, snoozeMinutes);
          }
        }
      } catch (e) {
        _logger.w('Antrekan aksi trip background ($tripId): $e');
        await _enqueuePendingBackgroundAction({
          'kind': 'trip_action',
          'tripId': tripId,
          'arrived': isArrived,
          'snoozeMinutes': snoozeMinutes,
          'ts': DateTime.now().toUtc().toIso8601String(),
        });
      }
    }
  }

  /// Menyinkronkan antrean aksi notifikasi background yang sempat tertunda saat offline.
  static Future<int> flushPendingBackgroundActions({
    Future<void> Function(
      String tripId, {
      required bool arrived,
      int? snoozeMinutes,
    })?
    tripExecutor,
    Future<void> Function(String callId)? callDeclineExecutor,
    Future<bool> Function(String callId)? callDeclineResultExecutor,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existingRaw = prefs.getString(_pendingBgActionsKey);
      if (existingRaw == null || existingRaw.isEmpty) return 0;

      final decoded = jsonDecode(existingRaw);
      if (decoded is! List || decoded.isEmpty) {
        await prefs.remove(_pendingBgActionsKey);
        return 0;
      }

      final now = DateTime.now().toUtc();
      final remaining = <Map<String, dynamic>>[];
      int flushedCount = 0;

      for (final rawItem in decoded) {
        if (rawItem is! Map) continue;
        final item = Map<String, dynamic>.from(rawItem);
        final ts = DateTime.tryParse(item['ts'] as String? ?? '');
        if (ts != null && now.difference(ts.toUtc()).inHours >= 24) {
          continue;
        }

        final kind = item['kind'] as String?;
        try {
          if (kind == 'call_decline') {
            final callId = item['callId'] as String?;
            if (callId == null || callId.isEmpty) continue;
            bool accepted = false;
            if (callDeclineResultExecutor != null) {
              accepted = await callDeclineResultExecutor(callId);
            } else if (callDeclineExecutor != null) {
              await callDeclineExecutor(callId);
              accepted = true;
            } else {
              if (!SupabaseService.isInitialized) {
                throw StateError('Supabase belum siap');
              }
              accepted = await CallRepository(SupabaseService().client)
                  .updateCallStatus(
                    callId,
                    'declined',
                    endedAt: DateTime.now().toUtc(),
                  );
            }
            if (accepted) {
              flushedCount++;
            } else {
              remaining.add(item);
            }
          } else if (kind == 'trip_action') {
            final tripId = item['tripId'] as String?;
            if (tripId == null || tripId.isEmpty) continue;
            final arrived = item['arrived'] == true;
            final snoozeMinutes = (item['snoozeMinutes'] as num?)?.toInt();
            if (tripExecutor != null) {
              await tripExecutor(
                tripId,
                arrived: arrived,
                snoozeMinutes: snoozeMinutes,
              );
            } else {
              if (!SupabaseService.isInitialized) {
                throw StateError('Supabase belum siap');
              }
              final repo = TripRepository(SupabaseService());
              if (arrived) {
                await repo.confirmArrivalManually(tripId);
              } else if (snoozeMinutes != null) {
                await repo.snoozeTrip(tripId, snoozeMinutes);
              }
            }
            flushedCount++;
          }
        } catch (_) {
          remaining.add(item);
        }
      }

      if (remaining.isEmpty) {
        await prefs.remove(_pendingBgActionsKey);
      } else {
        await prefs.setString(_pendingBgActionsKey, jsonEncode(remaining));
      }
      return flushedCount;
    } catch (e) {
      _logger.w('Gagal menyinkronkan antrean aksi notifikasi background: $e');
      return 0;
    }
  }

  /// Membuka halaman Pengaturan Notifikasi Sistem Android untuk aplikasi atau channel pesan.
  /// Memungkinkan pengguna mengatur nada dering dan preferensi notifikasi langsung di pengaturan OS.
  static Future<bool> openSystemNotificationSettings({String? channelId}) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final result = await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('openNotificationSettings', {
          'channelId': channelId ?? messageChannelId,
        });
        return result == true;
      } catch (e) {
        _logger.w('Gagal membuka pengaturan notifikasi sistem: $e');
        return false;
      }
    }
    return false;
  }

  /// Menentukan apakah notifikasi pesan/missed-call harus disajikan lewat
  /// `MekaarInAppNotificationBanner` (aplikasi di depan & bukan background isolate).
  @visibleForTesting
  static bool shouldUseInAppBanner({required bool allowInAppBanner}) {
    if (!allowInAppBanner) return false;
    if (AppNavigator.currentContext == null) return false;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  static Future<void> showMessageNotification({
    required String title,
    required String body,
    String? roomId,
    NotificationRoute? route,
    String? groupKey,
    bool isGroup = false,
    String? groupName,
    String? senderName,
    bool isVaultLocked = false,
    bool allowInAppBanner = true,
    bool inAppOnly = false,
  }) async {
    if (debugNotificationSink != null) {
      await debugNotificationSink!(<String, dynamic>{
        'kind': 'message',
        'title': title,
        'body': body,
        'roomId': roomId,
        'groupName': groupName,
        'senderName': senderName,
        'isVaultLocked': isVaultLocked,
        'isGroup': isGroup,
        'inAppOnly': inAppOnly,
        'route': route?.toJson(),
      });
      return;
    }
    // 1. Jika ini notifikasi grup, hormati preferensi switch on/off grup pengguna
    if (isGroup) {
      try {
        final prefs = await NotificationPreferencesRepository().load();
        if (!prefs.groupNotificationsEnabled) {
          _logger.d(
            'Notifikasi grup dinonaktifkan oleh pengguna. Drop notifikasi untuk room $roomId.',
          );
          return;
        }
      } catch (_) {}
    }

    final effectiveRoute =
        route ??
        NotificationRoute(
          type: NotificationRouteType.message,
          roomId: roomId,
          isGroup: isGroup,
          groupName: groupName,
        );

    if (shouldUseInAppBanner(allowInAppBanner: allowInAppBanner)) {
      MekaarInAppNotificationBanner.show(
        title: title,
        body: body,
        avatarInitial: effectiveRoute.chatAvatar,
        avatarUrl: effectiveRoute.chatAvatarUrl,
        isGroup: isGroup,
        groupName: groupName,
        onTap: () {
          _onNotificationTap?.call(effectiveRoute);
        },
      );
      unawaited(HapticService.trigger(MekaarHapticIntent.selection));
      return;
    }

    if (inAppOnly) {
      return;
    }

    final systemNotificationsEnabled = await areNotificationsEnabled();
    if (!systemNotificationsEnabled) {
      return;
    }

    // Suara notifikasi pesan murni mengikuti nada dering default sistem Android OS
    // melalui NotificationChannel terpisah, tidak diputar manual
    // via AlarmService agar patuh pada pengaturan nada & profil suara sistem ponsel.
    await HapticService.trigger(MekaarHapticIntent.success);

    final notificationId = getMessageNotificationId(roomId, route);
    _activeMessageNotificationIds.add(notificationId);
    final targetChannelId =
        isGroup ? groupMessageChannelId : messageChannelId;
    final targetChannelName = isGroup ? 'Pesan Grup Mekaar' : 'Pesan Mekaar';
    final targetChannelDesc = isGroup
        ? 'Saluran notifikasi obrolan grup'
        : 'Saluran notifikasi pesan masuk pribadi';

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        targetChannelId,
        targetChannelName,
        channelDescription: targetChannelDesc,
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
        category: AndroidNotificationCategory.message,
        visibility: isVaultLocked
            ? NotificationVisibility.secret
            : NotificationVisibility.private,
        color: MekaarColors.primary,
        styleInformation: BigTextStyleInformation(
          body,
          contentTitle: title,
          summaryText: isGroup ? (groupName ?? 'Grup Mekaar') : 'Mekaar',
        ),
      ),
      iOS: const DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      ),
    );

    await _safeShowNotification(
      id: notificationId,
      title: title,
      body: body,
      notificationDetails: details,
      payload: effectiveRoute.encodePayload(),
      contextLabel: 'notifikasi pesan',
    );
  }

  static Future<void> showMissedCallNotification({
    required String callerName,
    required String callType,
    String? roomId,
    String? callId,
    String? callerId,
    bool allowInAppBanner = true,
    bool? isMasked,
  }) async {
    final isVideo = callType == 'video';
    final isGenericName = callerName.trim().isEmpty ||
        callerName.trim() == 'Mekaar' ||
        callerName.trim() == 'Panggilan Masuk';
    final effectiveMasked = isMasked ?? isGenericName;
    final missedTitle = effectiveMasked
        ? 'Panggilan tak terjawab'
        : CallHistoryPresenter.missedCallNotificationTitle(
            isVideo: isVideo,
          );
    final missedBody = CallHistoryPresenter.missedCallNotificationBody(
      callerName: effectiveMasked ? 'Mekaar' : callerName,
      isVideo: effectiveMasked ? false : isVideo,
      isMasked: effectiveMasked,
    );

    if (shouldUseInAppBanner(allowInAppBanner: allowInAppBanner)) {
      final route = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: roomId,
        chatName: effectiveMasked ? null : callerName,
        otherUserId: effectiveMasked ? null : callerId,
      );
      MekaarInAppNotificationBanner.show(
        title: missedTitle,
        body: missedBody,
        avatarInitial: effectiveMasked
            ? 'M'
            : (callerName.isNotEmpty ? callerName[0].toUpperCase() : 'M'),
        onTap: () {
          _onNotificationTap?.call(route);
        },
      );
      unawaited(HapticService.trigger(MekaarHapticIntent.warning));
      return;
    }

    final systemNotificationsEnabled = await areNotificationsEnabled();
    if (!systemNotificationsEnabled) {
      return;
    }

    await HapticService.trigger(MekaarHapticIntent.warning);

    final notificationId = getMissedCallNotificationId(callId);

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        missedCallChannelId,
        CallHistoryPresenter.missedCallChannelName,
        channelDescription: 'Notifikasi saat ada panggilan Mekaar yang tidak terjawab',
        importance: Importance.defaultImportance,
        priority: Priority.defaultPriority,
        playSound: true,
        enableVibration: true,
        category: AndroidNotificationCategory.missedCall,
        visibility: effectiveMasked
            ? NotificationVisibility.secret
            : NotificationVisibility.private,
        color: const Color(0xFFFF3B30),
      ),
      iOS: const DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      ),
    );

    await _safeShowNotification(
      id: notificationId,
      title: missedTitle,
      body: missedBody,
      notificationDetails: details,
      payload: NotificationRoute(
        type: NotificationRouteType.message,
        roomId: roomId,
        chatName: effectiveMasked ? null : callerName,
        otherUserId: effectiveMasked ? null : callerId,
      ).encodePayload(),
      contextLabel: 'notifikasi panggilan tak terjawab',
    );
  }

  static Future<void> showNormalNotification({
    required String title,
    required String body,
    NotificationRoute? route,
  }) => showMessageNotification(title: title, body: body, route: route);

  /// Notifikasi lokal generik untuk undangan grup pending baru tanpa
  /// membocorkan nama grup maupun pengundang, dan menavigasi ke Permintaan Chat.
  static Future<void> showGroupInvitationNotification({
    bool allowInAppBanner = true,
  }) => showMessageNotification(
    title: 'Undangan Grup Baru',
    body: 'Buka Permintaan Chat untuk meninjau undangan.',
    route: const NotificationRoute(type: NotificationRouteType.chatRequests),
    allowInAppBanner: allowInAppBanner,
  );

  static int _tripNotificationId(String tripId) => 0x54524950 ^ tripId.hashCode;

  static Future<void> showTripConfirmationNotification({
    required String tripId,
    required String destinationLabel,
    required int graceMinutes,
  }) async {
    await HapticService.trigger(MekaarHapticIntent.warning);

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        'mekaar_trip_channel',
        'Auto Check-In',
        channelDescription: 'Konfirmasi kedatangan rute perjalanan',
        importance: Importance.high,
        priority: Priority.high,
        actions: const [
          AndroidNotificationAction(
            'trip_confirm_arrived',
            'Sudah Sampai',
            showsUserInterface: false,
          ),
          AndroidNotificationAction(
            'trip_snooze_15',
            'Tunda 15 Menit',
            showsUserInterface: false,
          ),
        ],
      ),
      iOS: const DarwinNotificationDetails(
        categoryIdentifier: 'trip_confirmation',
      ),
    );

    final tripNotifId = _tripNotificationId(tripId);
    _activeTripNotificationIds.add(tripNotifId);
    await _safeShowNotification(
      id: tripNotifId,
      title: '📍 Konfirmasi Tiba di $destinationLabel',
      body:
          'Waktu perkiraan tiba Anda telah lewat $graceMinutes menit. '
          'Apakah Anda sudah sampai?',
      notificationDetails: details,
      payload: '$_tripPayloadPrefix$tripId',
      contextLabel: 'notifikasi konfirmasi trip',
    );
  }

  static Future<void> cancelTripConfirmationNotification(String tripId) {
    final tripNotifId = _tripNotificationId(tripId);
    _activeTripNotificationIds.remove(tripNotifId);
    return _safeCancelNotification(tripNotifId);
  }

  /// ID deterministik panggilan masuk (selaras dengan Kotlin: 400000..449999, stride 4) (N-16).
  static int getIncomingCallNotificationId(String? callId) {
    if (callId != null && callId.isNotEmpty) {
      return 400000 + (((_javaHashCode('call_$callId') & 0x7fffffff) % 12500) * 4);
    }
    return incomingCallNotificationId;
  }

  /// ID deterministik panggilan tak terjawab (selaras dengan Kotlin: 500000..549999, stride 4) (N-16).
  static int getMissedCallNotificationId(String? callId) {
    if (callId != null && callId.isNotEmpty) {
      return 500000 + (((_javaHashCode('missed_$callId') & 0x7fffffff) % 12500) * 4);
    }
    return 500000;
  }

  /// Membaca & menyinkronkan flag penolakan panggilan native (`declined_call_<callId>`)
  /// yang ditulis [MekaarCallActionReceiver] saat aplikasi tidak aktif (N-05).
  /// Memakai pola peek -> updateCallStatus -> ack sehingga entri tidak hilang
  /// atau di-ack sukses bila DB gagal/menolak (mis. panggilan sudah `answered`).
  static Future<int> consumeAndSyncNativeDeclinedCalls({
    Future<List<String>> Function()? fetchDeclinedIds,
    Future<void> Function(String callId)? declineExecutor,
    Future<bool> Function(String callId)? declineResultExecutor,
    Future<void> Function(List<String> ids)? ackDeclinedIds,
  }) async {
    try {
      final useNativePeekAck = fetchDeclinedIds == null &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android;
      final List<String> declinedIds;
      if (fetchDeclinedIds != null) {
        declinedIds = await fetchDeclinedIds();
      } else if (useNativePeekAck) {
        final raw = await const MethodChannel(
          'com.mekaar.mekaar_chat/call_intent',
        ).invokeListMethod<String>('peekPendingDeclinedCalls');
        declinedIds = raw ?? const <String>[];
      } else {
        return 0;
      }

      if (declinedIds.isEmpty) return 0;

      int syncedCount = 0;
      final ackedIds = <String>[];
      for (final callId in declinedIds) {
        if (callId.isEmpty) continue;
        try {
          bool accepted = false;
          if (declineResultExecutor != null) {
            accepted = await declineResultExecutor(callId);
          } else if (declineExecutor != null) {
            await declineExecutor(callId);
            accepted = true;
          } else {
            if (!SupabaseService.isInitialized) {
              throw StateError('Supabase belum siap');
            }
            accepted = await CallRepository(SupabaseService().client)
                .updateCallStatus(
                  callId,
                  'declined',
                  endedAt: DateTime.now().toUtc(),
                );
          }
          if (accepted) {
            syncedCount++;
            ackedIds.add(callId);
          } else {
            _logger.w(
              'Penolakan panggilan native ($callId) ditolak server; tidak di-ack sukses.',
            );
          }
        } catch (e) {
          _logger.w('Gagal sinkronisasi tolak panggilan native ($callId): $e');
          if (fetchDeclinedIds != null) {
            await _enqueuePendingBackgroundAction({
              'kind': 'call_decline',
              'callId': callId,
              'ts': DateTime.now().toUtc().toIso8601String(),
            });
          }
        }
      }

      if (ackedIds.isNotEmpty) {
        if (ackDeclinedIds != null) {
          await ackDeclinedIds(ackedIds);
        } else if (useNativePeekAck) {
          try {
            await const MethodChannel(
              'com.mekaar.mekaar_chat/call_intent',
            ).invokeMethod('ackPendingDeclinedCalls', {'ids': ackedIds});
          } catch (_) {}
        }
      }
      return syncedCount;
    } catch (e) {
      _logger.w('Gagal membaca antrean tolak panggilan native: $e');
      return 0;
    }
  }

  /// Membaca & menyinkronkan aksi "Tandai dibaca" native (`mark_read_<roomId>`)
  /// yang ditekan dari notifikasi saat aplikasi di background/mati (NU-04).
  static Future<int> consumeAndSyncNativeMarkReadRooms({
    Future<List<String>> Function()? fetchRoomIds,
    Future<void> Function(String roomId)? markReadExecutor,
  }) async {
    try {
      final useNativePeekAck = fetchRoomIds == null &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android;
      final List<String> roomIds;
      if (fetchRoomIds != null) {
        roomIds = await fetchRoomIds();
      } else if (useNativePeekAck) {
        final raw = await const MethodChannel(
          'com.mekaar.mekaar_chat/call_intent',
        ).invokeListMethod<String>('peekPendingMarkReadRooms');
        roomIds = raw ?? const <String>[];
      } else {
        return 0;
      }

      if (roomIds.isEmpty) return 0;

      int syncedCount = 0;
      final ackedRoomIds = <String>[];
      for (final roomId in roomIds) {
        if (roomId.trim().isEmpty) continue;
        try {
          if (markReadExecutor != null) {
            await markReadExecutor(roomId);
          } else {
            if (!SupabaseService.isInitialized) {
              throw StateError('Supabase belum siap');
            }
            final client = SupabaseService().client;
            final userId = client.auth.currentUser?.id;
            if (userId == null) {
              throw StateError('Pengguna belum masuk');
            }
            try {
              await client.rpc(
                'mark_room_read',
                params: {'room_uuid': roomId},
              );
            } catch (_) {
              await client
                  .from('room_participants')
                  .update({
                    'last_read_at': DateTime.now().toUtc().toIso8601String(),
                  })
                  .eq('room_id', roomId)
                  .eq('profile_id', userId);
            }
          }
          syncedCount++;
          ackedRoomIds.add(roomId);
        } catch (e) {
          _logger.w('Gagal sinkronisasi tandai dibaca native ($roomId): $e');
        }
      }
      if (useNativePeekAck && ackedRoomIds.isNotEmpty) {
        try {
          await const MethodChannel(
            'com.mekaar.mekaar_chat/call_intent',
          ).invokeMethod('ackPendingMarkReadRooms', {'ids': ackedRoomIds});
        } catch (_) {}
      }
      return syncedCount;
    } catch (e) {
      _logger.w('Gagal membaca antrean tandai dibaca native: $e');
      return 0;
    }
  }

  static Future<void> showIncomingCallNotification({
    required String callerName,
    required String callType,
    String? roomId,
    String? callId,
    String? callerId,
    String? callerAvatarUrl,
    NotificationRoute? route,
    bool? isMasked,
  }) async {
    final effectiveMasked = isMasked ??
        (callerName.trim().isEmpty ||
            callerName.trim() == 'Panggilan Masuk' ||
            callerName.trim() == 'Mekaar');
    final safePayloadRoute = effectiveMasked
        ? NotificationRoute(
            type: NotificationRouteType.call,
            callId: callId,
          )
        : (route ??
            NotificationRoute(
              type: NotificationRouteType.call,
              roomId: roomId,
              callId: callId,
              callerId: callerId,
              callerName: callerName,
              callerAvatarUrl: callerAvatarUrl,
              callType: callType,
            ));
    if (debugNotificationSink != null) {
      await debugNotificationSink!(<String, dynamic>{
        'kind': 'call',
        'callerName': effectiveMasked ? 'Panggilan Masuk' : callerName,
        'callType': effectiveMasked ? 'voice' : callType,
        'roomId': effectiveMasked ? null : roomId,
        'callId': callId,
        'callerId': effectiveMasked ? null : callerId,
        'callerAvatarUrl': effectiveMasked ? null : callerAvatarUrl,
        'isMasked': effectiveMasked,
        'route': safePayloadRoute.toJson(),
      });
      return;
    }
    await AlarmService.startCallRingtone(callId: callId);
    final notificationId = getIncomingCallNotificationId(callId);
    _activeCallNotificationIds.add(notificationId);
    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        incomingCallChannelId,
        'Panggilan Masuk Mekaar',
        channelDescription:
            'Notifikasi dan dering prioritas tinggi untuk panggilan suara dan video Mekaar',
        importance: Importance.max,
        priority: Priority.high,
        category: AndroidNotificationCategory.call,
        visibility: effectiveMasked
            ? NotificationVisibility.secret
            : NotificationVisibility.private,
        ongoing: true,
        autoCancel: false,
        playSound: true,
        enableVibration: true,
        vibrationPattern: Int64List.fromList([0, 1000, 1000, 1000, 1000]),
        fullScreenIntent: true,
        actions: const [
          AndroidNotificationAction(
            actionCallAccept,
            'Jawab',
            showsUserInterface: true,
            cancelNotification: true,
          ),
          AndroidNotificationAction(
            actionCallDecline,
            'Tolak',
            showsUserInterface: false,
            cancelNotification: true,
          ),
        ],
      ),
      iOS: const DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        categoryIdentifier: 'incoming_call',
      ),
    );
    await _safeShowNotification(
      id: notificationId,
      title: effectiveMasked
          ? 'Panggilan masuk'
          : (callType == 'video' ? 'Panggilan video masuk' : 'Panggilan masuk'),
      body: effectiveMasked ? 'Panggilan Masuk' : callerName,
      notificationDetails: details,
      payload: safePayloadRoute.encodePayload(),
      contextLabel: 'notifikasi panggilan masuk',
    );
  }

  static Future<void> cancelIncomingCallNotification({String? callId}) async {
    final cleanId = callId?.trim() ?? '';
    if (cleanId.isEmpty) {
      // Fail-safe: jangan pernah membatalkan seluruh notifikasi panggilan aktif
      // bila pemanggil tidak menyertakan callId ber-token.
      return;
    }
    await AlarmService.stopCallRingtone(callId: cleanId);
    final resolvedId = getIncomingCallNotificationId(cleanId);
    _activeCallNotificationIds.remove(resolvedId);
    await _safeCancelNotification(resolvedId);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('com.mekaar.mekaar_chat/call_intent')
            .invokeMethod('cancelCallNotification', {'callId': cleanId});
      } catch (_) {}
    }
  }

  /// Membatalkan notifikasi darurat SOS (Dart ID 999 & native Android) serta
  /// menghentikan alarm darurat saat sesi SOS berakhir (`SG-07`).
  static Future<void> cancelLocalSOSNotification({String? sessionId}) async {
    await AlarmService.stopSOSAlarm();
    await _safeCancelNotification(sosNotificationId);
    if (sessionId != null &&
        sessionId.isNotEmpty &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel(
          'com.mekaar.mekaar_chat/call_intent',
        ).invokeMethod('cancelSosNotification', {'sessionId': sessionId});
      } catch (_) {}
    }
  }

  static Future<void> showLocalSOSNotification({
    required String title,
    required String body,
    Map<String, dynamic>? data,
    NotificationRoute? route,
  }) async {
    if (debugNotificationSink != null) {
      await debugNotificationSink!(<String, dynamic>{
        'kind': 'sos',
        'title': title,
        'body': body,
        'data': data,
        'route': route?.toJson(),
      });
      return;
    }
    final isMasked = maskingEnabled;
    final isVictim = data != null && data['role'] == 'victim';

    if (isMasked && isVictim) {
      _logger.w("🚨 ALARM MASKED (HP KORBAN): menyamarkan notifikasi darurat.");
      await showMaskedVictimNotification();
      return;
    }

    _logger.w("🚨 ALARM PUSH RECEIVED (GUARDIAN): $title - $body. Data: $data");
    await AlarmService.playSOSAlarm();

    const androidDetails = AndroidNotificationDetails(
      sosChannelId,
      'Sinyal Darurat SOS Mekaar',
      channelDescription: 'Peringatan darurat instan dan alarm bahaya SOS Mekaar',
      importance: Importance.max,
      priority: Priority.high,
      playSound: false,
      silent: true,
    );
    const iosDetails = DarwinNotificationDetails(presentSound: false);
    const details = NotificationDetails(
      android: androidDetails,
      iOS: iosDetails,
    );

    await _safeShowNotification(
      id: 999,
      title: title,
      body: body,
      notificationDetails: details,
      payload:
          (route ??
                  NotificationRoute(
                    type: NotificationRouteType.sos,
                    sessionId: data?['sessionId'] as String?,
                    userId: data?['userId'] as String?,
                    userName:
                        (data?['victimName'] ?? data?['userName']) as String?,
                  ))
              .encodePayload(),
      contextLabel: 'notifikasi SOS',
    );
  }

  static Future<void> showMaskedVictimNotification() async {
    _logger.i("System notification masked (benign OS-update style)");

    const androidDetails = AndroidNotificationDetails(
      'mekaar_masked_channel',
      'Sinkronisasi Sistem',
      channelDescription: 'Saluran untuk penyamaran notifikasi korban',
      importance: Importance.low,
      priority: Priority.low,
      playSound: false,
    );
    const iosDetails = DarwinNotificationDetails(presentSound: false);
    const details = NotificationDetails(
      android: androidDetails,
      iOS: iosDetails,
    );

    await _safeShowNotification(
      id: 888,
      title: maskedVictimTitle,
      body: maskedVictimBody,
      notificationDetails: details,
      contextLabel: 'notifikasi masking korban',
    );
  }

  static const String maskedVictimTitle = 'Pembaruan Sistem Selesai';
  static const String maskedVictimBody = 'Perangkat Anda telah disinkronkan.';

  static Future<void> sendSOSNotification({
    required String guardianId,
    required String sessionId,
    required bool gps,
    required bool mic,
    required bool video,
  }) async {
    try {
      final client = SupabaseService().client;
      await client.rpc(
        'log_sos_event',
        params: {
          'target_session_id': sessionId,
          'target_event_type': 'guardian_alert_sent',
          'event_details': {
            'guardian_id': guardianId,
            'gps_enabled': gps,
            'mic_enabled': mic,
            'video_enabled': video,
          },
        },
      );
      _logger.i(
        "SOS alert dikirim ke Guardian $guardianId (session $sessionId)",
      );
    } catch (e) {
      _logger.e("Gagal mengirim SOS alert ke Guardian $guardianId: $e");
    }
  }

  /// Notifikasi pembatalan jujur ke Guardian bila SOS terlanjur terkirim sesudah
  /// korban menekan batal (Keputusan §5).
  static Future<void> sendSOSCancelledNotification({
    required String guardianId,
    required String sessionId,
    String reason = 'cancelled_after_dispatch',
  }) async {
    try {
      final client = SupabaseService().client;
      await client.rpc(
        'log_sos_event',
        params: {
          'target_session_id': sessionId,
          'target_event_type': 'guardian_alert_cancelled',
          'event_details': {
            'guardian_id': guardianId,
            'reason': reason,
          },
        },
      );
      _logger.i(
        "Pembatalan SOS dikirim ke Guardian $guardianId (session $sessionId, reason=$reason)",
      );
    } catch (e) {
      _logger.e("Gagal mengirim pembatalan SOS ke Guardian $guardianId: $e");
    }
  }

  static Future<void> handleAppLaunchNotification() async {
    try {
      final details = await _localNotificationsPlugin
          .getNotificationAppLaunchDetails();
      if (details != null &&
          details.didNotificationLaunchApp &&
          details.notificationResponse != null) {
        _onDidReceiveNotificationResponse(details.notificationResponse!);
      }
    } catch (e) {
      _logger.w('Error checking app launch notification: $e');
    }
  }
}
