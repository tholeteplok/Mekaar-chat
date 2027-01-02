import 'dart:async';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../data/repositories/chat_request_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_key_distribution_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../screens/chat_requests_screen.dart';
import '../../auth/providers/auth_provider.dart' hide AuthState;
import '../../auth/providers/auto_lock_provider.dart';
import '../../auth/providers/password_change_alert_listener.dart';
import '../../auth/services/new_device_clean_slate_service.dart';
import '../../guardian/providers/guardian_provider.dart';
import 'call_invitation_listener.dart';
import 'message_notification_listener.dart';
import '../services/group_key_recovery_coordinator.dart';
import 'private_vault_provider.dart';
import 'sos_alert_listener.dart';
import 'chat_provider.dart';

/// Channel Realtime global terpadu untuk seluruh listener notifikasi berbasis
/// database (`messages`, `calls`, `sos_sessions`, `profiles`).
///
/// Sebelumnya keempat listener punya channel masing-masing yang subscribe
/// bersamaan saat app start → rebutan slot koneksi/rate-limit join Supabase
/// Realtime → latensi acak dan lebih rentan `RealtimeSubscribeException(timedOut)`.
///
/// Channel typing indicator (`room_typing:$roomId`) dan stream messages
/// per-room tetap terpisah — scope-nya memang per-chat.
class AppRealtimeListener {
  final Ref _ref;
  final Logger _log = Logger();
  RealtimeChannel? _channel;
  StreamSubscription<AuthState>? _authSub;
  String? _subscribedUserId;
  Timer? _reconnectTimer;
  Timer? _periodicPurgeTimer;
  Timer? _heartbeatTimer;
  int _reconnectAttempts = 0;
  bool _isPaused = false;

  AppRealtimeListener(this._ref) {
    _initAuthListener();
  }

  void _initAuthListener() {
    final supabase = _ref.read(supabaseServiceProvider);
    _authSub = supabase.client.auth.onAuthStateChange.listen((data) {
      final user = data.session?.user;
      if (user != null) {
        if (_subscribedUserId != user.id || _channel == null) {
          _log.i('AppRealtimeListener: Auth state update (user: ${user.id}), starting listener...');
          start(force: true);
        }
      } else {
        _stopChannel();
      }
    });
  }

  void _stopChannel() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _periodicPurgeTimer?.cancel();
    _periodicPurgeTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectAttempts = 0;
    if (_channel != null) {
      final supabaseService = _ref.read(supabaseServiceProvider);
      try {
        supabaseService.client.removeChannel(_channel!);
      } catch (_) {
        _channel?.unsubscribe();
      }
      _channel = null;
    }
    _subscribedUserId = null;
    GroupKeyDistributionService.instance.guestCloakGuard = null;
    GroupKeyRecoveryCoordinator.instance.isGuestChecker = null;
    GroupKeyDistributionService.instance.pendingRetrySessionGuard = null;
    GroupKeyDistributionService.instance.onKeyUnavailableReceived = null;
    GroupKeyDistributionService.instance.pendingPlaintextProbe = null;
    E2eeKeyTrustService.instance.onRecipientIdentityChanged = null;
    ProtocolV2Service.instance.onRecipientIdentityChanged = null;
    _log.i('AppRealtimeListener: channel dihentikan (user logged out / no session).');
  }

  void _scheduleReconnect() {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null) return;

    _reconnectTimer?.cancel();
    _reconnectAttempts++;
    final delaySeconds = (_reconnectAttempts * 2).clamp(2, 30);
    _log.w(
      'AppRealtimeListener: menjadwalkan koneksi ulang channel dalam $delaySeconds detik '
      '(percobaan ke-$_reconnectAttempts)...',
    );
    _reconnectTimer = Timer(Duration(seconds: delaySeconds), () {
      if (_ref.read(supabaseServiceProvider).currentUserId == userId) {
        OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
          channelType: 'app',
          event: 'reconnect',
        );
        start(force: true);
      }
    });
  }

  Future<void> _runPurgeAndSyncRooms() async {
    try {
      final purged =
          await _ref.read(chatRepositoryProvider).purgeExpiredMessages();
      if (purged > 0) {
        await _ref
            .read(chatRoomsProvider.notifier)
            .reloadFromLocalCache(syncRemoteInBackground: true);
      }
    } catch (_) {}
  }

  /// Memverifikasi dan memulihkan koneksi channel jika mati atau terputus
  /// (misalnya saat aplikasi kembali ke foreground / resumed).
  void reconnectIfNeeded() {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null) return;

    if (_channel == null || _subscribedUserId != userId) {
      _log.i('AppRealtimeListener: reconnecting realtime channel on demand (lifecycle resume)...');
      OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
        channelType: 'app',
        event: 'reconnect',
      );
      start(force: true);
    }
  }

  void start({bool force = false}) {
    final supabaseService = _ref.read(supabaseServiceProvider);
    final userId = supabaseService.currentUserId;
    if (userId == null) {
      _log.w('AppRealtimeListener: user belum login, skip.');
      return;
    }

    if (!force && _channel != null && _subscribedUserId == userId) {
      return; // Sudah tersubscribe untuk user yang sama
    }

    _reconnectTimer?.cancel();

    // Bersihkan channel lama secara menyeluruh jika ada
    if (_channel != null) {
      try {
        supabaseService.client.removeChannel(_channel!);
      } catch (_) {
        _channel?.unsubscribe();
      }
      _channel = null;
    }
    _subscribedUserId = userId;

    // Pastikan identitas E2EE lokal (termasuk publikasi ed25519_identity_key
    // ke profil) langsung berjalan saat sesi aktif, termasuk bila pengguna
    // hanya memakai ruang 1:1 Protokol v2 tanpa membuka ruang v1.
    // C19: satu sumber sesi yang sama untuk suppress trust pemulihan grup.
    GroupKeyRecoveryCoordinator.instance.isGuestChecker =
        () => _ref.read(authProvider).isGuestActive;
    GroupKeyDistributionService.instance.guestCloakGuard =
        (String roomId, String senderId) {
      final isGuestActive = _ref.read(authProvider).isGuestActive;
      if (!isGuestActive) return false;
      return VaultIsolationHelper.isRoomCloaked(
        _ref,
        roomId: roomId,
        otherUserId: senderId,
      );
    };
    // Adendum 4 / R6 (C15): Guard sesi runner pending durabel agar tidak
    // mengirim saat guest/decoy, terkunci, logout, atau clean-slate armed.
    GroupKeyDistributionService.instance.pendingRetrySessionGuard =
        (String uid) {
      final activeUid = _ref.read(supabaseServiceProvider).currentUserId;
      if (activeUid == null || activeUid != uid) return false;
      if (_ref.read(authProvider).isGuestActive) return false;
      if (LocalMessageDatabase.instance.isDecoy) return false;
      final lock = _ref.read(autoLockControllerProvider);
      if (!lock.isSessionUnlocked || lock.isLockScreenActive) return false;
      if (NewDeviceCleanSlateService.instance.isOnboardingArmed(uid)) {
        return false;
      }
      return true;
    };
    // C17: terminal durabel di-await pemanggil; kegagalan merambat sebagai
    // transient, bukan unawaited senyap.
    GroupKeyDistributionService.instance.onKeyUnavailableReceived = ({
      required String groupId,
      required String senderId,
      required int requestedKeyId,
    }) {
      return _ref.read(chatRepositoryProvider).markGroupMessagesKeyUnavailable(
            roomId: groupId,
            senderId: senderId,
            keyId: requestedKeyId,
          );
    };
    // C15: probe dekripsi runner pending — mencoba dekripsi tuple tanpa
    // room terbuka sebelum attempt/terminal dipertimbangkan.
    GroupKeyDistributionService.instance.pendingPlaintextProbe = ({
      required String groupId,
      required String senderId,
      required int keyId,
    }) {
      return _ref.read(chatRepositoryProvider).retryTargetedGroupMessages(
            roomId: groupId,
            senderId: senderId,
            keyId: keyId,
          );
    };
    // C14: invalidasi identitas penerima -> redistribusi segera awaited.
    Future<void> redistributeAfterIdentityChange({
      required String memberId,
      required String currentUserId,
    }) async {
      await GroupKeyDistributionService.instance
          .invalidateAndRedistributeForMember(
        memberId: memberId,
        currentUserId: currentUserId,
      );
    }

    E2eeKeyTrustService.instance.onRecipientIdentityChanged =
        redistributeAfterIdentityChange;
    ProtocolV2Service.instance.onRecipientIdentityChanged =
        redistributeAfterIdentityChange;
    final autoLock = _ref.read(autoLockControllerProvider);
    if (!LocalMessageDatabase.instance.isDecoy &&
        autoLock.isSessionUnlocked &&
        !autoLock.isLockScreenActive) {
      unawaited(() async {
        final skip = await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit(userId);
        if (skip) return;
        if (!_ref.read(autoLockControllerProvider).isSessionUnlocked ||
            _ref.read(autoLockControllerProvider).isLockScreenActive) {
          return;
        }
        await E2eeService.instance.ensureIdentity();
      }().catchError((_) {}));
    }

    // Setup non-channel (auth state lokal & prefetch owner IDs)
    _ref.read(passwordChangeAlertListenerProvider).startAuthListener();
    _ref.read(sosAlertListenerProvider).startPrefetch();

    final messageListener = _ref.read(messageNotificationListenerProvider);
    final callListener = _ref.read(callInvitationListenerProvider);
    final sosListener = _ref.read(sosAlertListenerProvider);
    final passwordListener = _ref.read(passwordChangeAlertListenerProvider);

    // Satu channel dengan beberapa binding onPostgresChanges, bukan 4 channel
    // yang subscribe bersamaan di window waktu yang sama.
    if (!_isPaused) {
      _startPeriodicPurgeTimer();
      _startHeartbeatTimer();
    }
    unawaited(_runPurgeAndSyncRooms());

    _channel = supabaseService.client
        .channel('public:app_events_$userId')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'messages',
          callback: messageListener.handleInsert,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'messages',
          callback: messageListener.handleMessageChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'calls',
          callback: callListener.handleInsertCall,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'calls',
          callback: callListener.handleUpdateCall,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'sos_sessions',
          callback: sosListener.handleInsertSOS,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'sos_sessions',
          callback: sosListener.handleUpdateSOS,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'profiles',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'id',
            value: userId,
          ),
          callback: passwordListener.handleProfileUpdated,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'guardians',
          callback: (payload) {
            final record = payload.newRecord.isNotEmpty
                ? payload.newRecord
                : payload.oldRecord;
            final ownerId = record['owner_id'] as String?;
            final guardianId = record['guardian_id'] as String?;
            if (ownerId == userId || guardianId == userId) {
              _log.i(
                '[REALTIME] Perubahan relasi guardian terdeteksi '
                '(event: ${payload.eventType.name}), memperbarui daftar guardian...',
              );
              _ref.read(whoAddedMeProvider.notifier).refresh();
              _ref.read(guardianProvider.notifier).refreshGuardians();
            }
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'room_participants',
          callback: handleRoomParticipantMembershipChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'room_participants',
          callback: (payload) {
            final record = payload.newRecord;
            if (record['deleted_at'] == null) {
              handleRoomParticipantMembershipChange(payload);
            }
            final roomId = record['room_id'] as String?;
            final profileId = record['profile_id'] as String?;
            final lastReadRaw = record['last_read_at'] as String?;
            if (roomId == null ||
                profileId == null ||
                profileId == userId ||
                lastReadRaw == null) {
              return;
            }
            final readAt = DateTime.tryParse(lastReadRaw)?.toUtc();
            if (readAt == null) return;

            _ref
                .read(chatRoomsProvider.notifier)
                .updateOtherLastReadLocally(roomId, readAt);
            if (_ref.read(activeRoomIdProvider) == roomId &&
                _ref.exists(otherParticipantLastReadProvider(roomId))) {
              _ref
                  .read(otherParticipantLastReadProvider(roomId).notifier)
                  .updateReadAt(readAt);
            }
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_requests',
          callback: handleChatRequestInsertOrDelete,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chat_requests',
          callback: handleChatRequestUpdate,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chat_requests',
          callback: handleChatRequestInsertOrDelete,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'group_invitations',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'invitee_id',
            value: userId,
          ),
          callback: handleGroupInvitationChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'group_invitations',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'invitee_id',
            value: userId,
          ),
          callback: handleGroupInvitationChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'group_invitations',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'invitee_id',
            value: userId,
          ),
          callback: handleGroupInvitationChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'user_contacts',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'user_id',
            value: userId,
          ),
          callback: handleUserContactsChange,
        )
        .subscribe((status, [error]) {
          if (status == RealtimeSubscribeStatus.subscribed) {
            _reconnectAttempts = 0;
            _log.i(
              '[REALTIME][app_events_$userId] Status: SUBSCRIBED '
              '(messages, calls, sos_sessions, profiles, guardians, room_participants, '
              'chat_requests, group_invitations, user_contacts aktif).',
            );
          } else if (status == RealtimeSubscribeStatus.channelError) {
            _log.e(
              '[REALTIME][app_events_$userId] Status: CHANNEL_ERROR! '
              'Gagal berlangganan channel: $error',
            );
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'app',
              event: 'error',
            );
            _scheduleReconnect();
          } else if (status == RealtimeSubscribeStatus.timedOut) {
            _log.w(
              '[REALTIME][app_events_$userId] Status: TIMED_OUT! '
              'Timeout saat berlangganan channel: $error',
            );
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'app',
              event: 'timeout',
            );
            _scheduleReconnect();
          } else if (status == RealtimeSubscribeStatus.closed) {
            _log.w('[REALTIME][app_events_$userId] Status: CLOSED (channel ditutup).');
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'app',
              event: 'closed',
            );
            _scheduleReconnect();
          } else {
            _log.i('[REALTIME][app_events_$userId] Status: $status, error: $error');
          }
        });

    _log.i(
      'AppRealtimeListener: mendaftarkan subscription channel global public:app_events_$userId '
      '(menunggu konfirmasi websocket)...',
    );
  }

  /// R2b: Menjalankan distribusi SKDM untuk anggota baru dari event realtime
  /// tanpa memajukan penanda lebih dulu dan tanpa membuang laporan kegagalan.
  @visibleForTesting
  static Future<SkdmDistributionReport> syncRealtimeNewGroupMember({
    required String roomId,
    required String profileId,
    required String currentUserId,
    required GroupKeyDistributionService distributionService,
    Logger? logger,
  }) async {
    final report = await distributionService.distributeSenderKeyToGroupMembers(
      groupId: roomId,
      currentUserId: currentUserId,
      memberUserIds: [profileId],
      forceResend: false,
    );
    if (report.hasAnyFailure) {
      logger?.w(
        '[REALTIME] Distribusi SKDM anggota baru belum tuntas '
        '(room=$roomId, profile=$profileId, '
        'identityPublished=${report.identityPublished}, '
        'succeeded=${report.succeeded}, failed=${report.failed}, '
        'ledgerPersistFailed=${report.ledgerPersistFailed})',
      );
    }
    return report;
  }

  /// Handler realtime `room_participants` INSERT / rejoin agar anggota lama
  /// non-pengundang mendistribusikan sender key aktifnya ke anggota baru
  /// secara realtime tanpa memajukan penanda sebelum distribusi berhasil.
  void handleRoomParticipantMembershipChange(PostgresChangePayload payload) {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null || LocalMessageDatabase.instance.isDecoy) return;
    final record = payload.newRecord;
    final roomId = record['room_id'] as String?;
    final profileId = record['profile_id'] as String?;
    if (roomId == null ||
        profileId == null ||
        profileId == userId ||
        record['deleted_at'] != null) {
      return;
    }

    unawaited(() async {
      try {
        final chatRepo = _ref.read(chatRepositoryProvider);
        final isGroup = await chatRepo.isGroupRoom(roomId);
        if (!isGroup) return;
        final encVersion = await chatRepo.getRoomEncryptionVersion(roomId);
        if (encVersion < 1) return;

        await syncRealtimeNewGroupMember(
          roomId: roomId,
          profileId: profileId,
          currentUserId: userId,
          distributionService: GroupKeyDistributionService.instance,
          logger: _log,
        );
      } catch (e) {
        _log.w(
          '[REALTIME] Gagal sinkron SKDM anggota baru '
          '(room=$roomId, profile=$profileId): ${e.runtimeType}',
        );
      }
    }());
  }

  void _invalidateRequestProviders({bool includeGroupInvitations = false}) {
    if (_ref.exists(pendingRequestsCountStreamProvider)) {
      _ref.invalidate(pendingRequestsCountStreamProvider);
    }
    if (includeGroupInvitations && _ref.exists(pendingGroupInvitationsProvider)) {
      _ref.invalidate(pendingGroupInvitationsProvider);
    }
    if (_ref.exists(incomingRequestsProvider)) {
      _ref.invalidate(incomingRequestsProvider);
    }
    if (_ref.exists(outgoingRealRequestsProvider)) {
      _ref.invalidate(outgoingRealRequestsProvider);
    }
    if (_ref.exists(chatRequestsOverviewProvider)) {
      _ref.invalidate(chatRequestsOverviewProvider);
    }
  }

  /// Handler realtime `chat_requests` INSERT / DELETE agar banner gabungan
  /// dan layar Permintaan Chat langsung segar tanpa menunggu reopen layar.
  void handleChatRequestInsertOrDelete(PostgresChangePayload payload) {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null || LocalMessageDatabase.instance.isDecoy) return;
    final record = payload.newRecord.isNotEmpty
        ? payload.newRecord
        : payload.oldRecord;
    final senderId = record['sender_id'] as String?;
    final receiverId = record['receiver_id'] as String?;
    final isDelete = payload.eventType == PostgresChangeEvent.delete;
    // Pada DELETE tanpa REPLICA IDENTITY FULL, sender_id/receiver_id bisa kosong;
    // tetap lakukan invalidasi ringan agar banner & daftar tidak basi.
    if (!isDelete && senderId != userId && receiverId != userId) return;
    if (isDelete &&
        (senderId != null || receiverId != null) &&
        senderId != userId &&
        receiverId != userId) {
      return;
    }

    _invalidateRequestProviders();
  }

  /// Handler realtime `chat_requests` UPDATE agar pengirim & penerima langsung
  /// menyegarkan banner, daftar permintaan, kontak, dan daftar obrolan saat status berubah.
  void handleChatRequestUpdate(PostgresChangePayload payload) {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null || LocalMessageDatabase.instance.isDecoy) return;
    final record = payload.newRecord;
    final status = record['status'] as String?;
    final senderId = record['sender_id'] as String?;
    final receiverId = record['receiver_id'] as String?;
    if (senderId != userId && receiverId != userId) return;
    if (!const {'accepted', 'rejected', 'blocked', 'expired'}.contains(status)) {
      return;
    }

    _invalidateRequestProviders();

    if (status != 'accepted') return;

    final peerId = senderId == userId ? receiverId : senderId;
    if (peerId != null && peerId.isNotEmpty) {
      ProtocolV2Service.instance.clearPeerPendingApproval(peerId);
    }

    _log.i(
      '[REALTIME] chat_requests disetujui terdeteksi, menyegarkan kontak & daftar obrolan...',
    );
    unawaited(
      _ref.read(userContactsProvider.notifier).refreshContacts(
            forceLoading: false,
          ),
    );
    unawaited(
      _ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
    );
  }

  /// Handler realtime `group_invitations` (INSERT/UPDATE/DELETE) agar banner
  /// gabungan, daftar undangan grup, dan notifikasi lokal tetap sinkron serta
  /// mematuhi gerbang visibilitas sesi (Master / Guest / Decoy).
  void handleGroupInvitationChange(PostgresChangePayload payload) {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null || LocalMessageDatabase.instance.isDecoy) return;

    final isDelete = payload.eventType == PostgresChangeEvent.delete;
    final record = payload.newRecord.isNotEmpty
        ? payload.newRecord
        : payload.oldRecord;
    final inviteeId = record['invitee_id'] as String?;
    if (inviteeId != userId) return;

    _invalidateRequestProviders(includeGroupInvitations: true);

    if (isDelete) return;

    final gate = _ref.read(sessionVisibilityGateProvider);
    final inviterId = record['inviter_id'] as String?;
    final roomId = record['room_id'] as String?;
    if (gate.isDuress ||
        gate.isUserHiddenInSession(inviterId) ||
        gate.isRoomHiddenInSession(roomId: roomId, isGroup: true)) {
      return;
    }

    unawaited(
      NotificationService.showGroupInvitationNotification().catchError((_) {}),
    );
  }

  /// Handler realtime `user_contacts` agar perubahan daftar kontak langsung
  /// tercermin tanpa keluar-masuk layar atau restart aplikasi.
  void handleUserContactsChange(PostgresChangePayload payload) {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null || LocalMessageDatabase.instance.isDecoy) return;
    final record = payload.newRecord.isNotEmpty
        ? payload.newRecord
        : payload.oldRecord;
    final ownerId = record['user_id'] as String?;
    if (ownerId != userId) return;
    _log.i(
      '[REALTIME] Perubahan user_contacts terdeteksi '
      '(event: ${payload.eventType.name}), menyegarkan kontak, banner & daftar obrolan...',
    );
    // Bila event realtime chat_requests hilang, perubahan user_contacts tetap menyegarkan banner.
    _invalidateRequestProviders();
    unawaited(
      _ref.read(userContactsProvider.notifier).refreshContacts(
            forceLoading: false,
          ),
    );
    unawaited(
      _ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
    );
  }

  void _startPeriodicPurgeTimer() {
    _periodicPurgeTimer?.cancel();
    _periodicPurgeTimer = Timer.periodic(const Duration(minutes: 10), (_) {
      unawaited(_runPurgeAndSyncRooms());
    });
  }

  void _startHeartbeatTimer() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      final userId = _ref.read(supabaseServiceProvider).currentUserId;
      if (userId == null) return;

      // Cek apakah channel masih eksis dan berstatus subscribed
      if (_channel == null || _subscribedUserId != userId) {
        _log.w('AppRealtimeListener: heartbeat mendeteksi channel mati, auto-healing...');
        start(force: true);
      }

      // Adendum 4 / R6: Jalankan retry pending durabel tanpa menuntut room terbuka.
      if (!LocalMessageDatabase.instance.isDecoy) {
        final lock = _ref.read(autoLockControllerProvider);
        if (lock.isSessionUnlocked && !lock.isLockScreenActive) {
          unawaited(
            GroupKeyDistributionService.instance
                .processDuePendingKeyRequests(currentUserId: userId)
                .catchError((_) => 0),
          );
        }
      }
    });
  }

  /// Hentikan timer periodik saat aplikasi di background untuk menghemat baterai.
  void pauseBackgroundTimers() {
    _isPaused = true;
    _periodicPurgeTimer?.cancel();
    _periodicPurgeTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  /// Aktifkan kembali timer periodik saat aplikasi kembali ke foreground.
  void resumeBackgroundTimers() {
    _isPaused = false;
    if (_subscribedUserId != null) {
      _startPeriodicPurgeTimer();
      _startHeartbeatTimer();
    }
  }

  void dispose() {
    _authSub?.cancel();
    _authSub = null;
    _periodicPurgeTimer?.cancel();
    _periodicPurgeTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _stopChannel();
  }
}

/// Provider untuk listener global terpadu agar lifecycle terikat ke widget root.
final appRealtimeListenerProvider = Provider<AppRealtimeListener>((ref) {
  final listener = AppRealtimeListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});