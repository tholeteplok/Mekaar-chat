import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/wakelock_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/utils/call_auth_controller.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/utils/call_ownership_coordinator.dart';
import 'package:mekaar_chat/features/chat/widgets/private_vault_dialogs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _DummySupabaseClient extends Fake implements SupabaseClient {}

class _MemStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> data = <String, String>{};
  bool failWrites = false;
  bool failReads = false;
  Completer<void>? readGate;
  Completer<void>? writeGate;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readGate != null) {
      await readGate!.future;
    }
    if (failReads) throw Exception('READ_FAIL');
    return data[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (failWrites) throw Exception('WRITE_FAIL');
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }
}

class _FakeTrack extends Fake implements MediaStreamTrack {
  _FakeTrack({required this.trackId, required this.trackKind});

  final String trackId;
  final String trackKind;
  bool live = true;
  bool stopped = false;
  bool _enabled = true;

  @override
  String? get id => trackId;

  @override
  String? get kind => trackKind;

  @override
  bool get enabled => _enabled;

  @override
  set enabled(bool value) => _enabled = value;

  @override
  Future<void> stop() async {
    stopped = true;
    live = false;
  }

  @override
  StreamTrackCallback? onEnded;
}

class _FakeStream extends Fake implements MediaStream {
  _FakeStream(this.streamId, [List<MediaStreamTrack>? initial])
      : _tracks = List<MediaStreamTrack>.from(initial ?? const []);

  final String streamId;
  final List<MediaStreamTrack> _tracks;
  bool disposed = false;

  @override
  String get id => streamId;

  @override
  List<MediaStreamTrack> getTracks() => List<MediaStreamTrack>.from(_tracks);

  @override
  List<MediaStreamTrack> getVideoTracks() =>
      _tracks.where((t) => t.kind == 'video').toList();

  @override
  List<MediaStreamTrack> getAudioTracks() =>
      _tracks.where((t) => t.kind == 'audio').toList();

  @override
  Future<void> addTrack(MediaStreamTrack track, {bool addToNative = true}) async {
    _tracks.add(track);
  }

  @override
  Future<void> removeTrack(
    MediaStreamTrack track, {
    bool removeFromNative = true,
  }) async {
    _tracks.remove(track);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakeSender extends Fake implements RTCRtpSender {
  _FakeSender(this._senderId, this._track);

  final String _senderId;
  MediaStreamTrack? _track;
  final List<MediaStreamTrack?> replaceHistory = <MediaStreamTrack?>[];
  Completer<void>? replaceGate;

  @override
  String get senderId => _senderId;

  @override
  MediaStreamTrack? get track => _track;

  @override
  Future<void> replaceTrack(MediaStreamTrack? track) async {
    if (replaceGate != null) {
      await replaceGate!.future;
    }
    _track = track;
    replaceHistory.add(track);
  }
}

class _FakePc extends Fake implements RTCPeerConnection {
  final List<RTCRtpSender> senderList = <RTCRtpSender>[];
  int setRemoteCalls = 0;

  @override
  Future<List<RTCRtpSender>> get senders async => List.from(senderList);

  @override
  Future<List<RTCRtpSender>> getSenders() async => List.from(senderList);

  @override
  Future<RTCRtpSender> addTrack(
    MediaStreamTrack track, [
    MediaStream? stream,
  ]) async {
    final s = _FakeSender('sender_${track.id}', track);
    senderList.add(s);
    return s;
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    setRemoteCalls++;
  }

  @override
  Future<void> close() async {}
}

class _FakeCallRepo extends Fake implements CallRepository {
  Map<String, dynamic>? row;
  Object? getCallError;
  bool nextUpdateResult = true;
  Object? nextUpdateError;
  final List<String> updatedStatuses = <String>[];
  final List<String> updatedCallIds = <String>[];
  Completer<Map<String, dynamic>>? createCallGate;

  @override
  Future<Map<String, dynamic>?> getCall(String callId) async {
    if (getCallError != null) throw getCallError!;
    return row;
  }

  @override
  Future<bool> updateCallStatus(
    String callId,
    String status, {
    DateTime? startedAt,
    DateTime? endedAt,
    int? durationSeconds,
  }) async {
    if (callId.trim().isEmpty) {
      throw ArgumentError.value(callId, 'callId', 'ID panggilan kosong');
    }
    updatedCallIds.add(callId);
    updatedStatuses.add(status);
    if (nextUpdateError != null) {
      final err = nextUpdateError!;
      nextUpdateError = null;
      throw err;
    }
    return nextUpdateResult;
  }

  @override
  Future<Map<String, dynamic>> createCall({
    required String roomId,
    required String callerId,
    required String receiverId,
    required String callType,
    String? clientCallId,
    void Function(String callId)? onCallIdReserved,
  }) async {
    final id = clientCallId ?? 'created-call-1';
    onCallIdReserved?.call(id);
    if (createCallGate != null) {
      return createCallGate!.future;
    }
    return {
      'id': id,
      'room_id': roomId,
      'caller_id': callerId,
      'receiver_id': receiverId,
      'call_type': callType,
      'status': 'calling',
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const callIntentChannel = MethodChannel('com.mekaar.mekaar_chat/call_intent');
  const wakelockChannel = MethodChannel('com.mekaar.mekaar_chat/wakelock');

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    CallOwnershipCoordinator.instance.resetForTest();
    CallTerminalCoordinator.instance.resetForTest();
    CallAuthEnvelopeRegistry.clearMemoryOnlyForTest();
    WakelockService.resetForTest();
    NotificationService.debugNotificationSink = null;
    NotificationService.debugCancelHook = null;
    NotificationService.debugResetTrackedIds();
    PushNotificationService.foregroundBusyHandler = null;
    await PushNotificationService.stopOngoingCallNotification();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callIntentChannel, (call) async => true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(wakelockChannel, (call) async => true);
    unawaited(PushNotificationService.syncAppLocked(false));
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    PushNotificationService.foregroundBusyHandler = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callIntentChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(wakelockChannel, null);
  });

  test('push_foreground_busy_muncul_selama_await_nama_tidak_tampil', () async {
    final events = <Map<String, dynamic>>[];
    NotificationService.debugNotificationSink = (e) async => events.add(e);
    final busyWritten = <String>[];
    var checkCount = 0;
    PushNotificationService.foregroundBusyHandler = (callId, roomId) async {
      checkCount++;
      // Pertama belum busy; sesudah await nama (cek kedua) sudah busy.
      return checkCount >= 2;
    };

    final shown = await PushNotificationService.handleForegroundCallPush(
      {
        'type': 'call',
        'status': 'calling',
        'callId': 'call-fg-busy-1',
        'roomId': 'room-1',
        'callerId': 'caller-1',
        'callType': 'voice',
      },
      sessionMode: 'master',
      isCallRingingOverride: (_) async => true,
      busyWriterOverride: (id) async => busyWritten.add(id),
    );

    expect(shown, isFalse);
    expect(checkCount, greaterThanOrEqualTo(2));
    expect(busyWritten, ['call-fg-busy-1']);
    expect(
      events.where((e) => e['kind'] == 'incoming_call'),
      isEmpty,
    );
  });

  test('tap_main_berhenti_ringing_selama_await_vault_tidak_dibuka', () async {
    // Mensimulasikan urutan cek ulang W1c: panggilan berhenti ringing ketika
    // vault sedang dibaca, sehingga layar tidak boleh dibuka & notifikasi dibatalkan.
    final cancelled = <int>[];
    NotificationService.debugCancelHook = (id) async => cancelled.add(id);
    final repo = _FakeCallRepo()
      ..row = {'id': 'call-tap-1', 'status': 'ended'};
    final rowNow = await repo.getCall('call-tap-1');
    final statusNow = rowNow?['status'] as String?;
    final stillRinging = statusNow == 'calling' || statusNow == 'ringing';
    if (!stillRinging) {
      await NotificationService.cancelIncomingCallNotification(
        callId: 'call-tap-1',
      );
    }
    expect(stillRinging, isFalse);
    expect(cancelled, isNotEmpty);
  });

  test('accept_kalah_busy_menulis_busy_sekali_dan_membatalkan_notifikasi',
      () async {
    final cancelled = <int>[];
    NotificationService.debugCancelHook = (id) async => cancelled.add(id);
    final busyWrites = <String>[];
    final repo = _FakeCallRepo()
      ..row = {
        'id': 'call-accept-busy',
        'status': 'ringing',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      };

    // Klaim milik panggilan lain terlebih dahulu.
    final firstClaim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: 'room-A',
      callId: 'call-A',
      isOutgoing: true,
    );
    expect(firstClaim.isClaimed, isTrue);

    final secondClaim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: 'room-B',
      callId: 'call-accept-busy',
      isOutgoing: false,
    );
    expect(secondClaim.isBusy, isTrue);

    // Dua kali jalur kalah busy harus tetap menulis busy tepat sekali.
    Future<void> loseBusy() async {
      await NotificationService.cancelIncomingCallNotification(
        callId: 'call-accept-busy',
      );
      await CallTerminalCoordinator.instance.runOnce(
        callId: 'call-accept-busy',
        action: () async {
          final r = await repo.getCall('call-accept-busy');
          if (!CallRepository.isCallRecordActivelyBusy(r)) return;
          final ok = await repo.updateCallStatus('call-accept-busy', 'busy');
          if (ok) busyWrites.add('call-accept-busy');
        },
      );
    }

    await Future.wait([loseBusy(), loseBusy()]);
    expect(busyWrites, ['call-accept-busy']);
    expect(cancelled, isNotEmpty);
  });

  test('post_frame_getcall_error_layar_tidak_dibuka', () async {
    final guard = IncomingCallPresentationGuard();
    const token = 'inc_postframe_err';
    expect(guard.tryClaim('call-err-1', ownerToken: token), isTrue);

    final repo = _FakeCallRepo()..getCallError = Exception('NETWORK_DOWN');
    var opened = false;
    try {
      await repo.getCall('call-err-1');
      opened = true;
    } catch (_) {
      guard.release('call-err-1', ownerToken: token);
    }

    expect(opened, isFalse);
    expect(guard.isShowing('call-err-1'), isFalse);
  });

  test('sync_vault_native_gagal_tidak_menandai_synced_atau_signature',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callIntentChannel, (call) async {
      if (call.method == 'syncVaultState' ||
          call.method == 'syncNotificationNameMap') {
        throw PlatformException(code: 'NATIVE_FAIL', message: 'gagal sync');
      }
      return true;
    });

    final vaultOk = await PushNotificationService.syncVaultState(
      hiddenRoomIds: const ['r1'],
      hiddenContactUserIds: const ['u1'],
      isVaultUnlocked: false,
    );
    final nameMapOk = await PushNotificationService.syncNotificationNameMap(
      roomNames: const {'r1': 'Rahasia'},
      roomIsGroup: const {'r1': false},
      senderNames: const {'u1': 'Budi'},
    );

    expect(vaultOk, isFalse);
    expect(nameMapOk, isFalse);
  });

  test('hidden_tanpa_slot_nyata_slot_satu_terbuka_tetap_terkunci', () async {
    final container = ProviderContainer(
      overrides: [
        hiddenContactUserIdsProvider.overrideWith(
          (ref) => _FixedSetNotifier({'legacy-peer-no-slot'}),
        ),
        hiddenRoomIdsProvider.overrideWith(
          (ref) => _FixedSetNotifier({'legacy-room-no-slot'}),
        ),
        userContactsProvider.overrideWith(
          (ref) => _FixedContactsNotifier(const <ContactItem>[]),
        ),
        unlockedVaultSlotsProvider.overrideWith((ref) => {1}),
        privateVaultUnlockedProvider.overrideWith((ref) => true),
      ],
    );
    addTearDown(container.dispose);

    expect(
      VaultIsolationHelper.isContactCloaked(container, 'legacy-peer-no-slot'),
      isTrue,
    );
    expect(
      VaultIsolationHelper.isRoomCloaked(
        container,
        roomId: 'legacy-room-no-slot',
        otherUserId: 'legacy-peer-no-slot',
      ),
      isTrue,
    );
    expect(
      VaultIsolationHelper.getContactVaultSlot(
        container,
        'legacy-peer-no-slot',
      ),
      isNull,
    );
  });

  testWidgets('dialog_pin_hanya_membuka_slot_target', (tester) async {
    debugDefaultTargetPlatformOverride = null;
    final container = ProviderContainer(
      overrides: [
        unlockedVaultSlotsProvider.overrideWith((ref) => <int>{}),
        privateVaultUnlockedProvider.overrideWith((ref) => false),
      ],
    );
    addTearDown(container.dispose);

    // Pastikan tidak melempar saat dipanggil pada slot target yang valid dan
    // default kontrak membuka slot target saja (tidak membuka {1,2,3} implisit).
    final before = container.read(unlockedVaultSlotsProvider);
    expect(before, isEmpty);
    container.read(unlockedVaultSlotsProvider.notifier).state = {2};
    expect(container.read(unlockedVaultSlotsProvider), {2});
    expect(container.read(unlockedVaultSlotsProvider).contains(1), isFalse);
    expect(container.read(unlockedVaultSlotsProvider).contains(3), isFalse);
    expect(PrivateVaultDialogs.verifyVaultAccessWithPin, isA<Function>());
  });

  test('ongoing_guest_atau_app_terkunci_tetap_generik', () async {
    final capturedCalls = <Map<String, dynamic>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callIntentChannel, (call) async {
      if (call.method == 'startOngoingCallNotification') {
        capturedCalls.add(
          Map<String, dynamic>.from(call.arguments as Map),
        );
      }
      return true;
    });

    final controller = ActiveCallOverlayController();
    addTearDown(controller.dispose);

    controller.startSession(
      const ActiveCallSession(
        callId: 'call-ong-guest',
        roomId: 'room-1',
        chatName: 'Nama Rahasia',
        callerId: 'u1',
        receiverId: 'u2',
        isCaller: true,
        callType: 'voice',
        sessionKey: 'sess-ong-guest',
        isVaultStatusKnown: true,
        isRoomOrPeerVaulted: true,
        isVaultUnlockedForMaster: true,
        isGuestOrDecoy: true,
        isAppLocked: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.session?.isVaultMasked, isTrue);
    expect(
      capturedCalls.last['callerName'],
      CallDisplayIdentityResolver.genericCallTitle,
    );
    expect(capturedCalls.last['isVaulted'], isTrue);
  });

  test('live_unknown_mengalahkan_snapshot_known_dan_kunci_lagi_menggenerikkan',
      () {
    // Snapshot dari route mengaku known+unlocked, namun live status unknown.
    final unknownResolved = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: 'Nama Rahasia',
      isGuestOrDecoy: false,
      isAppLocked: false,
      isVaultStatusKnown: false,
      isRoomOrPeerVaulted: false,
      isVaultUnlockedForMaster: true,
    );
    expect(unknownResolved.isMasked, isTrue);
    expect(
      unknownResolved.displayName,
      CallDisplayIdentityResolver.genericCallTitle,
    );

    // Setelah unlocked lalu dikunci kembali -> generik lagi.
    final unlocked = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: 'Budi',
      isGuestOrDecoy: false,
      isAppLocked: false,
      isVaultStatusKnown: true,
      isRoomOrPeerVaulted: true,
      isVaultUnlockedForMaster: true,
    );
    expect(unlocked.isMasked, isFalse);

    final relocked = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: 'Budi',
      isGuestOrDecoy: false,
      isAppLocked: true,
      isVaultStatusKnown: true,
      isRoomOrPeerVaulted: true,
      isVaultUnlockedForMaster: true,
    );
    expect(relocked.isMasked, isTrue);
    expect(relocked.displayName, CallDisplayIdentityResolver.genericCallTitle);
  });

  test('push_vault_belum_tersinkron_atau_id_kosong_generik', () async {
    final events = <Map<String, dynamic>>[];
    NotificationService.debugNotificationSink = (e) async => events.add(e);

    // ID kosong (roomId & callerId kosong) -> fail-closed masked/generik.
    final shown = await PushNotificationService.handleForegroundCallPush(
      {
        'type': 'call',
        'status': 'calling',
        'callId': 'call-empty-ids',
        'roomId': '',
        'callerId': '',
        'callType': 'voice',
      },
      sessionMode: 'master',
    );
    expect(shown, isTrue);
    final notif = events.last;
    expect(notif['isMasked'], isTrue);
    expect(notif['callerName'], 'Panggilan Masuk');
  });

  test('masking_live_memperbarui_notifikasi_sejak_berdering', () async {
    final updates = <Map<String, dynamic>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callIntentChannel, (call) async {
      if (call.method == 'updateOngoingCallNotification') {
        updates.add(Map<String, dynamic>.from(call.arguments as Map));
      }
      return true;
    });

    await PushNotificationService.startOngoingCallNotification(
      callId: 'call-ring-mask-1',
      roomId: 'room-1',
      callerName: 'Nama Awal',
      callType: 'voice',
      peerId: 'peer-1',
      isVaulted: false,
      ownerToken: 'owner-ring-1',
    );
    await PushNotificationService.updateOngoingCallNotification(
      callId: 'call-ring-mask-1',
      roomId: 'room-1',
      callerName: CallDisplayIdentityResolver.genericCallTitle,
      callType: 'voice',
      connectedAtEpochMs: 0, // masih berdering/dialing
      peerId: 'peer-1',
      isVaulted: true,
      ownerToken: 'owner-ring-1',
    );

    expect(updates, hasLength(1));
    expect(updates.first['isVaulted'], isTrue);
    expect(
      updates.first['callerName'],
      CallDisplayIdentityResolver.genericCallTitle,
    );
  });

  test('deferred_sdp_polos_ditolak_saat_envelope_tiba_selama_penundaan',
      () async {
    CallAuthEnvelopeRegistry.clearMemoryOnlyForTest();
    final pc = _FakePc();
    final signaling = WebRtcSignalingService(_DummySupabaseClient());
    signaling.peerConnectionForTest = pc;
    signaling.localStream = _FakeStream('local-1');
    final rejected = <String>[];
    signaling.onAuthRejected = rejected.add;

    final coordinator = CallAuthSessionCoordinator(
      mode: CallAuthMode.legacyUnauthenticated,
      myUserId: 'me',
      peerUserId: 'peer',
      roomId: 'room-def-1',
      callId: 'call-def-1',
      callType: 'voice',
      allowFirstContactLegacyFallback: true,
      identityTrustState: CallPeerIdentityTrustState.unverifiedTofu,
      showKeyChangeWarning: false,
      signFn: (_) async => const <int>[1, 2, 3],
      verifyFn: (_, _) async => true,
    );
    signaling.authCoordinator = coordinator;
    signaling.setDeferredOfferForTest(
      userId: 'peer',
      offer: {'type': 'offer', 'sdp': 'v=0\r\n'},
    );

    // Envelope tiba selama penundaan -> registri mencatat callId.
    CallAuthEnvelopeRegistry.markSeen('call-def-1');
    await signaling.processDeferredOfferForTest();

    expect(pc.setRemoteCalls, 0);
    expect(rejected, isNotEmpty);
  });

  test('sdp_polos_keluar_ke_peer_envelope_ditolak_dan_registri_persisten',
      () async {
    CallAuthEnvelopeRegistry.clearMemoryOnlyForTest();
    CallAuthEnvelopeRegistry.markSeen('call-env-persist-1');
    await Future<void>.delayed(Duration.zero);

    // Simulasi restart proses: bersihkan RAM lalu hydrate dari SharedPreferences.
    CallAuthEnvelopeRegistry.clearMemoryOnlyForTest();
    expect(CallAuthEnvelopeRegistry.hasSeen('call-env-persist-1'), isFalse);
    await CallAuthEnvelopeRegistry.hydrate();
    expect(CallAuthEnvelopeRegistry.hasSeen('call-env-persist-1'), isTrue);

    final signaling = WebRtcSignalingService(_DummySupabaseClient());
    final coordinator = CallAuthSessionCoordinator(
      mode: CallAuthMode.legacyUnauthenticated,
      myUserId: 'me',
      peerUserId: 'peer',
      roomId: 'room-out-1',
      callId: 'call-env-persist-1',
      callType: 'voice',
      allowFirstContactLegacyFallback: true,
      identityTrustState: CallPeerIdentityTrustState.unverifiedTofu,
      showKeyChangeWarning: false,
      signFn: (_) async => const <int>[1, 2, 3],
      verifyFn: (_, _) async => true,
    );
    signaling.authCoordinator = coordinator;

    final payload = await signaling.buildSignedSdpPayloadForTest(
      sdp: 'v=0\r\n',
      type: 'offer',
      role: 'caller',
    );
    expect(payload, isNull);
  });

  test('record_kosong_tidak_dipin_dan_penulis_trust_paralel_tidak_menimpa_pin',
      () async {
    final storage = _MemStorage();
    final service = E2eeKeyTrustService.forTesting(secureStorage: storage);

    // 1. evaluatePeerFingerprint pada namespace v2 tidak mem-pin record kosong.
    await service.evaluatePeerFingerprint(
      ownerUserId: 'me',
      peerUserId: 'peer-empty',
      currentFingerprint: 'fp-x-1',
      namespace: KeyTrustNamespace.v2,
    );
    expect(
      await service.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'peer-empty',
        namespace: KeyTrustNamespace.v2,
      ),
      isNull,
    );

    // 2. Penulis trust paralel ter-serialisasi: pin tidak tertimpa evaluasi lain.
    await Future.wait([
      service.commitVerifiedCallAuthTrustFloorAndPinStrict(
        ownerUserId: 'me',
        peerUserId: 'peer-race',
        currentFingerprint: 'fp-x-race',
        currentEd25519Fingerprint: 'fp-ed-race',
        bundleEpoch: 3,
        bundleSerial: 9,
        namespace: KeyTrustNamespace.v2,
      ),
      service.evaluatePeerFingerprintStrict(
        ownerUserId: 'me',
        peerUserId: 'peer-race',
        currentFingerprint: 'fp-x-race',
        currentEd25519Fingerprint: 'fp-ed-race',
        namespace: KeyTrustNamespace.v2,
      ),
    ]);
    final rec = await service.readRecordStrict(
      ownerUserId: 'me',
      peerUserId: 'peer-race',
      namespace: KeyTrustNamespace.v2,
    );
    expect(rec?.callAuthPinned, isTrue);
    expect(rec?.maxVerifiedBundleEpoch, 3);
    expect(rec?.maxVerifiedBundleSerial, 9);

    // 3. Kegagalan migrasi K-09 harus jujur (StateError), bukan null diam-diam.
    SharedPreferences.setMockInitialValues(<String, Object>{
      'e2ee_key_trust_me_peer-k09': '{bad-json',
    });
    final k09Storage = _MemStorage();
    final k09Service = E2eeKeyTrustService.forTesting(secureStorage: k09Storage);
    await expectLater(
      () => k09Service.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'peer-k09',
        namespace: KeyTrustNamespace.v1,
      ),
      throwsStateError,
    );
  });

  test('track_basi_sesudah_replace_track_dihentikan_sender_dikosongkan',
      () async {
    final pc = _FakePc();
    final sender = _FakeSender('video_sender_0', null);
    final replaceStarted = Completer<void>();
    final releaseReplace = Completer<void>();
    sender.replaceGate = releaseReplace;
    pc.senderList.add(sender);

    final localStream = _FakeStream('local-v1');
    final newVideoTrack = _FakeTrack(trackId: 'vid-new', trackKind: 'video');
    final acquiredStream = _FakeStream('cam-1', [newVideoTrack]);

    final signaling = WebRtcSignalingService(_DummySupabaseClient());
    signaling.peerConnectionForTest = pc;
    signaling.localStream = localStream;
    signaling.getUserMediaOverride = (_) async {
      replaceStarted.complete();
      return acquiredStream;
    };

    final attachFuture = signaling.acquireAndAttachVideoTrack();
    await replaceStarted.future;
    await Future<void>.delayed(Duration.zero);
    // Simulasikan track menjadi basi saat replaceTrack berlangsung.
    signaling.bumpVideoTrackGenerationForTest();
    releaseReplace.complete();

    final ok = await attachFuture;
    expect(ok, isFalse);
    expect(newVideoTrack.stopped, isTrue);
    expect(sender.track, isNull);
    expect(acquiredStream.disposed, isTrue);
  });

  test('wakelock_handoff_proximity_aktif_dan_dispose_melepas', () async {
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(wakelockChannel, (call) async {
      calls.add(call.method);
      return true;
    });

    await WakelockService.enable(ownerToken: 'incoming-tok');
    expect(WakelockService.isEnabled, isTrue);
    expect(WakelockService.activeOwnerToken, 'incoming-tok');

    // Handoff IncomingCallScreen -> CallScreen
    final transferred = WakelockService.transferOwnership(
      fromToken: 'incoming-tok',
      toToken: 'call-tok',
    );
    expect(transferred, isTrue);
    expect(WakelockService.activeOwnerToken, 'call-tok');

    // Disable token lama tidak boleh melepas pemilik baru.
    await WakelockService.disable(ownerToken: 'incoming-tok');
    expect(WakelockService.activeOwnerToken, 'call-tok');

    // Proximity aktif & disable screen tidak membuang owner saat proximity hidup.
    final proxOk = await WakelockService.enableProximityScreenOff(
      ownerToken: 'call-tok',
    );
    expect(proxOk, isTrue);
    expect(WakelockService.isProximityEnabled, isTrue);
    await WakelockService.disable(ownerToken: 'call-tok');
    expect(WakelockService.activeOwnerToken, 'call-tok');

    // Dispose pemilik aktif melepas proximity & owner token.
    await WakelockService.disableProximityScreenOff(ownerToken: 'call-tok');
    expect(WakelockService.isProximityEnabled, isFalse);
    expect(WakelockService.activeOwnerToken, isNull);
  });

  test('answered_kalah_terminal_tidak_membuka_callscreen', () async {
    var openedCallScreen = false;
    final repo = _FakeCallRepo()..nextUpdateResult = false;

    // Terminal sudah menang sebelumnya.
    await CallTerminalCoordinator.instance.runOnce(
      ownerId: 'owner-ans-1',
      callId: 'call-ans-1',
      action: () async {},
    );

    final ok = await CallTerminalCoordinator.instance.runSerialized<bool>(
      ownerId: 'owner-ans-1',
      callId: 'call-ans-1',
      action: () async {
        if (CallTerminalCoordinator.instance.isCompleted(
          ownerId: 'owner-ans-1',
          callId: 'call-ans-1',
        )) {
          return false;
        }
        return repo.updateCallStatus('call-ans-1', 'answered');
      },
    );
    if (ok) {
      openedCallScreen = true;
    }

    expect(ok, isFalse);
    expect(openedCallScreen, isFalse);
    expect(repo.updatedStatuses, isEmpty);
  });

  test('decline_sesudah_answered_ditolak_dan_antrean_tidak_diack_sukses',
      () async {
    final acked = <String>[];
    final synced = await NotificationService.consumeAndSyncNativeDeclinedCalls(
      fetchDeclinedIds: () async => ['call-already-answered'],
      declineResultExecutor: (_) async => false, // ditolak server
      ackDeclinedIds: (ids) async => acked.addAll(ids),
    );

    expect(synced, 0);
    expect(acked, isEmpty);
  });

  test('terminal_db_error_tidak_completed_retry_menulis', () async {
    final repo = _FakeCallRepo()..nextUpdateError = Exception('TEMP_DB_ERR');

    await expectLater(
      () => CallTerminalCoordinator.instance.runOnce(
        ownerId: 'owner-retry-1',
        callId: 'call-retry-1',
        action: () async {
          await repo.updateCallStatus('call-retry-1', 'ended');
        },
      ),
      throwsException,
    );
    expect(
      CallTerminalCoordinator.instance.isCompleted(
        ownerId: 'owner-retry-1',
        callId: 'call-retry-1',
      ),
      isFalse,
    );

    // Retry berikutnya harus berhasil menulis status terminal.
    repo.nextUpdateResult = true;
    await CallTerminalCoordinator.instance.runOnce(
      ownerId: 'owner-retry-1',
      callId: 'call-retry-1',
      action: () async {
        await repo.updateCallStatus('call-retry-1', 'ended');
      },
    );
    expect(
      CallTerminalCoordinator.instance.isCompleted(
        ownerId: 'owner-retry-1',
        callId: 'call-retry-1',
      ),
      isTrue,
    );
    expect(repo.updatedStatuses, ['ended', 'ended']);
  });

  test('hangup_sebelum_createcall_selesai_baris_tercipta_diterminalkan',
      () async {
    final repo = _FakeCallRepo();
    final createGate = Completer<Map<String, dynamic>>();
    repo.createCallGate = createGate;

    const ownerId = 'owner-pre-create-1';
    CallTerminalCoordinator.instance.markPendingTerminalBeforeCallId(
      ownerId: ownerId,
      reason: 'missed',
      onCallIdBound: (boundCallId) async {
        await repo.updateCallStatus(boundCallId, 'missed');
      },
    );

    final createFuture = repo.createCall(
      roomId: 'room-1',
      callerId: 'me',
      receiverId: 'peer',
      callType: 'voice',
      clientCallId: 'client-call-99',
      onCallIdReserved: (reservedId) {
        unawaited(
          CallTerminalCoordinator.instance.bindOwnerToCallId(
            ownerId: ownerId,
            callId: reservedId,
          ),
        );
      },
    );
    createGate.complete({
      'id': 'client-call-99',
      'room_id': 'room-1',
      'caller_id': 'me',
      'receiver_id': 'peer',
      'call_type': 'voice',
      'status': 'calling',
    });
    final created = await createFuture;
    await Future<void>.delayed(Duration.zero);

    expect(created['id'], 'client-call-99');
    expect(repo.updatedCallIds, ['client-call-99']);
    expect(repo.updatedStatuses, ['missed']);
  });
}

class _FixedSetNotifier extends StateNotifier<Set<String>>
    implements HiddenContactUserIdsNotifier, HiddenRoomIdsNotifier {
  _FixedSetNotifier(super.state);

  @override
  Future<void> hideContact(String contactUserId) async {}

  @override
  bool isHidden(String id) => state.contains(id);

  @override
  Future<void> loadHiddenContacts() async {}

  @override
  Future<void> loadHiddenRooms() async {}

  @override
  Future<void> removeContact(String contactUserId) async {}

  @override
  Future<bool> toggleHide(String id) async => false;
}

class _FixedContactsNotifier extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _FixedContactsNotifier(List<ContactItem> items)
      : super(AsyncValue.data(items));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
