import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/utils/call_e2ee_helper.dart';
import 'package:mekaar_chat/core/utils/call_history_presenter.dart';
import 'package:mekaar_chat/core/services/opt_in_diagnostics_service.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/wakelock_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_auth_controller.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/utils/call_ownership_coordinator.dart';
import 'package:mekaar_chat/features/chat/widgets/call_e2ee_badge.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _InMemorySecureStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> data = <String, String>{};
  int writeCount = 0;
  bool failWrites = false;
  bool failReads = false;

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
    writeCount++;
    if (failWrites) throw Exception('WRITE_FAIL');
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }
}

class _FakeRtcPc extends Fake implements RTCPeerConnection {
  final List<RTCIceCandidate> addedCandidates = <RTCIceCandidate>[];
  Future<void> Function(RTCIceCandidate candidate)? onAddCandidate;
  int createAnswerCalls = 0;
  int setRemoteCalls = 0;

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    setRemoteCalls++;
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    createAnswerCalls++;
    return RTCSessionDescription(_sampleSdp(), 'answer');
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    if (onAddCandidate != null) {
      await onAddCandidate!(candidate);
    }
    addedCandidates.add(candidate);
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeLocalTrack extends Fake implements MediaStreamTrack {
  @override
  final String? id;
  @override
  final String? kind;
  @override
  bool enabled = true;
  @override
  Function()? onEnded;

  _FakeLocalTrack({required this.id, required this.kind});

  @override
  Future<void> stop() async {}
}

class _FakeLocalStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> tracks;
  _FakeLocalStream(this.tracks);

  @override
  List<MediaStreamTrack> getTracks() => tracks;

  @override
  List<MediaStreamTrack> getVideoTracks() =>
      tracks.where((t) => t.kind == 'video').toList();

  @override
  List<MediaStreamTrack> getAudioTracks() =>
      tracks.where((t) => t.kind == 'audio').toList();

  @override
  Future<void> dispose() async {}
}

const String _fpA =
    'aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899';
const String _fpB =
    '11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff';
const String _fpAColon =
    'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';
const String _fpBColon =
    '11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF:11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF';

String _sampleSdp({
  String fp1 = _fpAColon,
  String? fp2,
  String extra = '',
}) {
  final buf = StringBuffer()
    ..write('v=0\r\n')
    ..write('o=- 1 2 IN IP4 127.0.0.1\r\n')
    ..write('s=-\r\n')
    ..write('a=fingerprint:sha-256 $fp1\r\n');
  if (fp2 != null) {
    buf.write('a=fingerprint:sha-256 $fp2\r\n');
  }
  if (extra.isNotEmpty) {
    buf.write(extra);
  }
  buf.write('m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n');
  return buf.toString();
}

List<int> _fakeSign(CallSdpV2CanonicalInput input) {
  final bytes = <int>[
    ...utf8.encode(input.senderId),
    ...utf8.encode(input.receiverId),
    ...utf8.encode(input.roomId),
    ...utf8.encode(input.callId),
    ...utf8.encode(input.callType),
    input.role,
    input.sdpSeq & 0xff,
    input.bundleEpoch & 0xff,
    input.bundleSerial & 0xff,
    ...input.sdpSha256,
    for (final fp in input.fingerprints) ...fp,
    ...input.identityEd25519,
  ];
  final sig = List<int>.filled(64, 0);
  for (var i = 0; i < bytes.length; i++) {
    sig[i % 64] = (sig[i % 64] ^ bytes[i]) & 0xff;
  }
  return sig;
}

bool _fakeVerify(CallSdpV2CanonicalInput input, List<int> sig) {
  final expected = _fakeSign(input);
  if (sig.length != expected.length) return false;
  for (var i = 0; i < sig.length; i++) {
    if (sig[i] != expected[i]) return false;
  }
  return true;
}

void main() {
  setUp(() {
    CallOwnershipCoordinator.instance.resetForTest();
  });

  group('Gelombang 4 — Matriks Mode & Anti-Downgrade', () {
    test('wave4_mode_matrix_never_downgrades_pinned_or_v2_room', () {
      for (final flagEnabled in [false, true]) {
        for (final engineReady in [false, true]) {
          final v2Room = decideInitialCallAuthMode(
            CallModeDecisionInput(
              flagEnabled: flagEnabled,
              roomEncryption: CallRoomEncryptionLookup.provedV2OrHigher,
              bundleStatus: PeerBundleLookupStatus.notFound,
              trustState: CallPeerIdentityTrustState.unavailable,
              isPeerCallAuthPinned: false,
              localEngineReady: engineReady,
              localIdentityMatchesBundle: engineReady,
            ),
          );
          expect(v2Room.mode, CallAuthMode.blocked);

          final pinned = decideInitialCallAuthMode(
            CallModeDecisionInput(
              flagEnabled: flagEnabled,
              roomEncryption: CallRoomEncryptionLookup.provedLegacyV1,
              bundleStatus: PeerBundleLookupStatus.notFound,
              trustState: CallPeerIdentityTrustState.unavailable,
              isPeerCallAuthPinned: true,
              localEngineReady: engineReady,
              localIdentityMatchesBundle: engineReady,
            ),
          );
          expect(pinned.mode, CallAuthMode.blocked);
        }
      }
    });

    test('wave4_first_legacy_answer_is_labelled_unauthenticated_and_not_pinned',
        () async {
      var pinCalled = false;
      final coord = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'alice',
        peerUserId: 'bob',
        roomId: 'room-1',
        callId: 'call-1',
        callType: 'voice',
        allowFirstContactLegacyFallback: true,
        localIdentity: LocalCallAuthIdentity(
          userId: 'alice',
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        peerBundle: V2VerifiedCallBundle(
          userId: 'bob',
          deviceId: 'dev-b',
          deviceEpoch: 1,
          bundleSerial: 1,
          x25519: List<int>.filled(32, 3),
          ed25519: List<int>.filled(32, 4),
        ),
        signFn: (p) async => _fakeSign(p),
        verifyFn: (p, s) async => _fakeVerify(p, s),
        onPinCallAuth: () async => pinCalled = true,
      );

      final result = await coord.verifyIncomingSdp(
        signalSenderId: 'bob',
        data: {'sdp': _sampleSdp(), 'type': 'answer'},
        expectedRole: 'answer',
      );
      expect(result.outcome, SdpVerifyOutcome.downgradeToLegacyAllowed);
      expect(coord.mode, CallAuthMode.authenticatedV2);
      await coord.markRemoteSdpApplied(
        sdp: _sampleSdp(),
        verifyResult: result,
      );
      expect(coord.mode, CallAuthMode.legacyUnauthenticated);
      expect(pinCalled, isFalse);
      expect(
        CallE2eeBadge.descriptionForMode(
          CallE2eeBadgeMode.legacyUnauthenticated,
        ),
        contains('belum terotentikasi'),
      );
    });

    test('wave4_bundle_fetch_error_is_not_legacy_absence', () {
      final res = decideInitialCallAuthMode(
        const CallModeDecisionInput(
          flagEnabled: true,
          roomEncryption: CallRoomEncryptionLookup.provedLegacyV1,
          bundleStatus: PeerBundleLookupStatus.networkError,
          trustState: CallPeerIdentityTrustState.unavailable,
          isPeerCallAuthPinned: false,
          localEngineReady: true,
          localIdentityMatchesBundle: true,
        ),
      );
      expect(res.mode, CallAuthMode.blocked);
      expect(res.retryable, isTrue);
    });

    test('wave4_changed_from_verified_blocks_call_before_sdp', () {
      final res = decideInitialCallAuthMode(
        const CallModeDecisionInput(
          flagEnabled: true,
          roomEncryption: CallRoomEncryptionLookup.provedV2OrHigher,
          bundleStatus: PeerBundleLookupStatus.found,
          trustState: CallPeerIdentityTrustState.changedFromVerifiedOrFrozen,
          isPeerCallAuthPinned: true,
          localEngineReady: true,
          localIdentityMatchesBundle: true,
        ),
      );
      expect(res.mode, CallAuthMode.blocked);
    });
  });

  group('Gelombang 4 — Envelope SDP v2 & Replay', () {
    CallAuthSessionCoordinator makePair({required bool isCaller}) {
      return CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: isCaller ? 'alice' : 'bob',
        peerUserId: isCaller ? 'bob' : 'alice',
        roomId: 'room-1',
        callId: 'call-1',
        callType: 'video',
        localIdentity: LocalCallAuthIdentity(
          userId: isCaller ? 'alice' : 'bob',
          x25519: List<int>.filled(32, isCaller ? 1 : 3),
          ed25519: List<int>.filled(32, isCaller ? 2 : 4),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        peerBundle: V2VerifiedCallBundle(
          userId: isCaller ? 'bob' : 'alice',
          deviceId: isCaller ? 'dev-b' : 'dev-a',
          deviceEpoch: 1,
          bundleSerial: 1,
          x25519: List<int>.filled(32, isCaller ? 3 : 1),
          ed25519: List<int>.filled(32, isCaller ? 4 : 2),
        ),
        signFn: (p) async => _fakeSign(p),
        verifyFn: (p, s) async => _fakeVerify(p, s),
      );
    }

    test('wave4_sdp_auth_binds_every_canonical_field', () async {
      final caller = makePair(isCaller: true);
      final callee = makePair(isCaller: false);
      final sdp = _sampleSdp(fp1: _fpAColon, fp2: _fpBColon);
      final payload = await caller.signOutgoingSdp(sdp: sdp, role: 'offer');
      expect(payload, isNotNull);

      final ok = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: payload!,
        expectedRole: 'offer',
      );
      expect(ok.outcome, SdpVerifyOutcome.verifiedNew);

      final baseAuth = Map<String, dynamic>.from(payload['auth'] as Map);
      for (final field in [
        'sender_id',
        'receiver_id',
        'room_id',
        'call_id',
        'call_type',
        'role',
        'sdp_seq',
        'sdp_sha256',
        'identity_ed25519',
        'bundle_epoch',
        'bundle_serial',
        'signature',
      ]) {
        final tampered = Map<String, dynamic>.from(baseAuth);
        if (tampered[field] is int) {
          tampered[field] = (tampered[field] as int) + 1;
        } else {
          tampered[field] = 'x${tampered[field]}';
        }
        final res = await callee.verifyIncomingSdp(
          signalSenderId: 'alice',
          data: {'sdp': sdp, 'type': 'offer', 'auth': tampered},
          expectedRole: 'offer',
        );
        expect(res.outcome, SdpVerifyOutcome.rejected, reason: 'field=$field');
      }
    });

    test('wave4_second_fingerprint_tamper_rejected', () async {
      final caller = makePair(isCaller: true);
      final callee = makePair(isCaller: false);
      final sdp = _sampleSdp(fp1: _fpAColon, fp2: _fpBColon);
      final payload = await caller.signOutgoingSdp(sdp: sdp, role: 'offer');
      final tamperedSdp = sdp.replaceFirst(_fpBColon, _fpAColon);
      final res = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: {
          'sdp': tamperedSdp,
          'type': 'offer',
          'auth': payload!['auth'],
        },
        expectedRole: 'offer',
      );
      expect(res.outcome, SdpVerifyOutcome.rejected);
    });

    test('wave4_replay_same_seq_different_sdp_rejected', () async {
      final caller = makePair(isCaller: true);
      final callee = makePair(isCaller: false);
      final sdp1 = _sampleSdp(fp1: _fpAColon);
      final p1 = await caller.signOutgoingSdp(sdp: sdp1, role: 'offer');
      final v1 = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: p1!,
        expectedRole: 'offer',
      );
      expect(v1.outcome, SdpVerifyOutcome.verifiedNew);
      await callee.markRemoteSdpApplied(sdp: sdp1, verifyResult: v1);

      final sdp2 = _sampleSdp(fp1: _fpBColon);
      final replay = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: {'sdp': sdp2, 'type': 'offer', 'auth': p1['auth']},
        expectedRole: 'offer',
      );
      expect(replay.outcome, SdpVerifyOutcome.rejected);
    });

    test('wave4_exact_retransmission_is_idempotent', () async {
      final caller = makePair(isCaller: true);
      final callee = makePair(isCaller: false);
      final sdp = _sampleSdp(fp1: _fpAColon);
      final p1 = await caller.signOutgoingSdp(sdp: sdp, role: 'offer');
      final v1 = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: p1!,
        expectedRole: 'offer',
      );
      await callee.markRemoteSdpApplied(sdp: sdp, verifyResult: v1);

      final dup = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: p1,
        expectedRole: 'offer',
      );
      expect(dup.outcome, SdpVerifyOutcome.verifiedDuplicate);
    });
  });

  group('Gelombang 4 — Perilaku, Interleaving, Token, & Kriteria Mesin', () {
    setUp(() {
      CallOwnershipCoordinator.instance.resetForTest();
      CallTerminalCoordinator.instance.resetForTest();
      ActiveCallHangupCoordinator.instance.resetForTest();
      WakelockService.resetForTest();
    });

    test('wave4_busy_glare_same_room_during_outgoing_setup_without_call_id', () {
      final outgoing = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-same',
        callId: null,
        isOutgoing: true,
      );
      expect(outgoing.isClaimed, isTrue);

      // Re-tap panggilan keluar yang sama (tanpa callId, arah keluar) tetap same target.
      final retap = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-same',
        callId: null,
        isOutgoing: true,
      );
      expect(retap.isSameTarget, isTrue);

      // Panggilan masuk ber-callId di ROOM YANG SAMA saat setup keluar = glare = BUSY!
      final incomingSameRoom = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-same',
        callId: 'incoming-call-42',
        isOutgoing: false,
      );
      expect(incomingSameRoom.isBusy, isTrue);

      // Panggilan masuk tanpa callId dari arah berlawanan juga BUSY.
      final incomingOpposite = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-same',
        callId: null,
        isOutgoing: false,
      );
      expect(incomingOpposite.isBusy, isTrue);

      expect(
        CallOwnershipCoordinator.instance.release('wrong-owner'),
        isFalse,
      );
      expect(
        CallOwnershipCoordinator.instance.release(outgoing.token!.ownerId),
        isTrue,
      );
    });

    test('wave4_tokenized_cleanup_never_clobbers_newer_session', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // 1. ActiveCallIdController menolak clear tanpa token / token salah termasuk callId null
      final idNotifier = container.read(activeCallIdProvider.notifier);
      idNotifier.setForOwner(ownerId: 'owner-2', callId: 'call-2');
      expect(idNotifier.clearForOwner(null), isFalse);
      expect(idNotifier.clearForOwner(''), isFalse);
      expect(idNotifier.clearForOwner('owner-1'), isFalse);
      expect(container.read(activeCallIdProvider), 'call-2');

      // Zombie cleaner ditolak bila ada klaim aktif
      CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-2',
        callId: 'call-2',
        isOutgoing: true,
      );
      expect(
        idNotifier.clearVerifiedZombieCallId(zombieCallId: 'call-2'),
        isFalse,
      );
      expect(container.read(activeCallIdProvider), 'call-2');
      expect(idNotifier.clearForOwner('owner-2', expectedCallId: 'call-2'), isTrue);
      expect(container.read(activeCallIdProvider), isNull);

      // 2. ActiveCallOverlayController.endSession wajib ber-token
      CallOwnershipCoordinator.instance.resetForTest();
      final overlay = container.read(activeCallOverlayProvider.notifier);
      overlay.startSession(
        const ActiveCallSession(
          callId: 'call-new',
          roomId: 'room-new',
          chatName: 'Mekaar',
          callerId: 'u1',
          receiverId: 'u2',
          isCaller: true,
          callType: 'voice',
          sessionKey: 'sess-new',
          ownerId: 'owner-new',
          isVaultStatusKnown: false,
        ),
      );
      expect(overlay.endSession(), isFalse);
      expect(overlay.endSession(expectedOwnerId: 'owner-old'), isFalse);
      expect(overlay.endSession(expectedSessionKey: 'sess-old'), isFalse);
      expect(container.read(activeCallOverlayProvider).hasActiveSession, isTrue);
      expect(
        overlay.endSession(
          expectedOwnerId: 'owner-new',
          expectedSessionKey: 'sess-new',
        ),
        isTrue,
      );
      expect(container.read(activeCallOverlayProvider).hasActiveSession, isFalse);

      // 3. IncomingCallPresentationGuard ber-token
      final guard = container.read(incomingCallPresentationGuardProvider);
      expect(guard.tryClaim('call-x', ownerToken: 'tok-x'), isTrue);
      expect(guard.release('call-x', ownerToken: 'tok-old'), isFalse);
      expect(guard.isShowing('call-x'), isTrue);
      expect(guard.release('call-x', ownerToken: 'tok-x'), isTrue);
      expect(guard.isShowing('call-x'), isFalse);

      // 4. WakelockService ber-token (channel native terkonfirmasi sukses)
      const wlChannel = MethodChannel('com.mekaar.mekaar_chat/wakelock');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wlChannel, (call) async => true);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wlChannel, null),
      );
      WakelockService.resetForTest();
      await WakelockService.enable(ownerToken: 'wl-new');
      await WakelockService.disable(ownerToken: 'wl-old');
      expect(WakelockService.activeOwnerToken, 'wl-new');
      await WakelockService.disable(ownerToken: 'wl-new');
      expect(WakelockService.activeOwnerToken, isNull);
    });

    test('wave4_terminal_coordinator_runs_exactly_once_and_hangup_supports_active_plus_ringing', () async {
      var runs = 0;
      await Future.wait([
        CallTerminalCoordinator.instance.runOnce(
          ownerId: 'owner-term',
          callId: 'call-term',
          action: () async {
            runs++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          },
        ),
        CallTerminalCoordinator.instance.runOnce(
          ownerId: 'owner-term',
          callId: 'call-term',
          action: () async {
            runs++;
          },
        ),
      ]);
      await CallTerminalCoordinator.instance.runOnce(
        ownerId: 'owner-term',
        callId: 'call-term',
        action: () async => runs++,
      );
      expect(runs, 1);

      var activeTerminated = 0;
      var ringingDeclined = 0;
      Future<void> activeHandler() async => activeTerminated++;
      Future<void> ringingHandler() async => ringingDeclined++;
      ActiveCallHangupCoordinator.instance
        ..registerHangupHandler(activeHandler, ownerToken: 'active-1')
        ..registerHangupHandler(ringingHandler, ownerToken: 'ring-1');
      // Unregister dengan token salah tidak menghapus handler lain
      ActiveCallHangupCoordinator.instance
          .unregisterHangupHandler(activeHandler, ownerToken: 'ring-1');
      expect(ActiveCallHangupCoordinator.instance.hasActiveHandler, isTrue);

      await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
      expect(activeTerminated, 1);
      expect(ringingDeclined, 1);
      expect(ActiveCallHangupCoordinator.instance.hasActiveHandler, isFalse);
    });

    test('wave4_relay_diagnostic_requires_local_relay_pair_and_rejects_stale_stats_generation', () {
      expect(
        CallDiagnosticsCollector.classifySelectedCandidateType(
          const CallSelectedPairDiagnostics(
            localCandidateType: 'host',
            remoteCandidateType: 'relay',
          ),
        ),
        'host',
      );
      expect(
        CallDiagnosticsCollector.classifySelectedCandidateType(
          const CallSelectedPairDiagnostics(
            localCandidateType: 'relay',
            remoteCandidateType: 'prflx',
          ),
        ),
        'relay',
      );
      expect(
        CallDiagnosticsCollector.classifySelectedCandidateType(null),
        'unknown',
      );

      final collector = CallDiagnosticsCollector();
      final genBeforeRestart = collector.currentGeneration;
      collector.ingestStats(
        <StatsReport>[
          StatsReport('lc1', 'local-candidate', 1000, {'candidateType': 'relay'}),
          StatsReport('rc1', 'remote-candidate', 1000, {'candidateType': 'srflx'}),
          StatsReport('cp1', 'candidate-pair', 1000, {
            'selected': true,
            'localCandidateId': 'lc1',
            'remoteCandidateId': 'rc1',
          }),
        ],
        expectedGeneration: genBeforeRestart,
      );
      expect(collector.latestSnapshot.selectedPair?.localCandidateType, 'relay');

      collector.recordIceRestart(totalAttempts: 1, timestamp: DateTime.utc(2026));
      expect(collector.latestSnapshot.selectedPair, isNull);
      // Sampel in-flight dari generasi sebelum restart ditolak!
      collector.ingestStats(
        <StatsReport>[
          StatsReport('lc1', 'local-candidate', 1001, {'candidateType': 'relay'}),
          StatsReport('rc1', 'remote-candidate', 1001, {'candidateType': 'srflx'}),
          StatsReport('cp1', 'candidate-pair', 1001, {
            'selected': true,
            'localCandidateId': 'lc1',
            'remoteCandidateId': 'rc1',
          }),
        ],
        expectedGeneration: genBeforeRestart,
      );
      expect(collector.latestSnapshot.selectedPair, isNull);

      // Scope diagnostik parsial/unknown tidak dianggap known
      OptInDiagnosticsService.instance.updateExcludedScope(
        vaultScopeKnown: false,
        vaultedRoomIds: const {},
        vaultedUserIds: const {},
      );
      expect(
        OptInDiagnosticsService.instance.isRoomExcluded('room-1', peerUserId: 'u1'),
        isTrue,
      );
    });

    test('wave4_vault_identity_generic_on_every_call_surface_and_missed_has_no_type_suffix', () {
      for (final isVaultKnown in [false, true]) {
        for (final surface in CallDisplaySurface.values) {
          final resolved = CallDisplayIdentityResolver.resolve(
            surface: surface,
            rawDisplayName: 'Rahasia Vault',
            rawAvatarUrl: 'https://example.com/secret.png',
            isGuestOrDecoy: true,
            isAppLocked: false,
            isVaultStatusKnown: isVaultKnown,
            isRoomOrPeerVaulted: true,
            isVaultUnlockedForMaster: false,
          );
          expect(resolved.isMasked, isTrue);
          expect(resolved.canFetchAvatar, isFalse);
          expect(resolved.avatarUrl, isNull);
          expect(resolved.avatarInitial, isNull);
          expect(resolved.shouldBlockGuestVaultCall, isTrue);
          expect(
            resolved.displayName,
            surface == CallDisplaySurface.incoming
                ? 'Panggilan Masuk'
                : 'Mekaar',
          );
        }
      }

      // Nama generik tidak boleh diberi akhiran jenis panggilan
      expect(
        CallHistoryPresenter.missedCallNotificationBody(
          callerName: 'Mekaar',
          isVideo: true,
          isMasked: true,
        ),
        'Mekaar',
      );
      expect(
        CallHistoryPresenter.missedCallNotificationBody(
          callerName: 'Mika',
          isVideo: false,
        ),
        'Mika (Panggilan suara)',
      );
    });

    test('wave4_private_contact_repo_tri_state_fails_closed_on_error', () async {
      final storage = _InMemorySecureStorage()..failReads = true;
      final repo = PrivateContactRepository(secureStorage: storage);
      await repo.getHiddenRoomIds();
      await repo.getHiddenContactUserIds();
      expect(repo.isVaultCacheReady, isFalse);
      expect(repo.hasStorageLoadError, isTrue);

      final container = ProviderContainer(
        overrides: [
          privateContactRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);
      final tri = VaultIsolationHelper.evaluateCallVaultTriState(
        container,
        roomId: 'room-1',
        otherUserId: 'peer-1',
      );
      expect(tri.state, CallVaultStatusState.unknown);
      expect(tri.isKnown, isFalse);
    });

    test('wave4_tofu_backfill_not_written_when_persist_false_and_commit_is_atomic', () async {
      final storage = _InMemorySecureStorage();
      final service = E2eeKeyTrustService.forTesting(secureStorage: storage);

      // Seed record tanpa ed25519Fingerprint
      await service.evaluatePeerFingerprint(
        ownerUserId: 'me',
        peerUserId: 'peer',
        currentFingerprint: 'x-fp-1',
        namespace: KeyTrustNamespace.v2,
      );
      final writesAfterSeed = storage.writeCount;

      // persist: false TIDAK boleh menulis backfill ed25519
      await service.evaluatePeerFingerprintStrict(
        ownerUserId: 'me',
        peerUserId: 'peer',
        currentFingerprint: 'x-fp-1',
        currentEd25519Fingerprint: 'ed-fp-1',
        namespace: KeyTrustNamespace.v2,
        persist: false,
      );
      expect(storage.writeCount, writesAfterSeed);
      final afterRead = await service.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'peer',
        namespace: KeyTrustNamespace.v2,
      );
      expect(afterRead?.ed25519Fingerprint, isNull);

      // Atomic commit gagal tulis => tidak ada TOFU/lantai/pin yang tertulis
      storage.failWrites = true;
      await expectLater(
        () => service.commitVerifiedCallAuthTrustFloorAndPinStrict(
          ownerUserId: 'me',
          peerUserId: 'brand-new-peer',
          currentFingerprint: 'x-fp-new',
          currentEd25519Fingerprint: 'ed-fp-new',
          bundleEpoch: 2,
          bundleSerial: 5,
          namespace: KeyTrustNamespace.v2,
        ),
        throwsStateError,
      );
      final shouldBeNull = await service.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'brand-new-peer',
        namespace: KeyTrustNamespace.v2,
      );
      expect(shouldBeNull, isNull);

      // Atomic commit sukses => tepat 1 penulisan untuk TOFU + lantai + pin
      storage.failWrites = false;
      final beforeCommitWrites = storage.writeCount;
      await service.commitVerifiedCallAuthTrustFloorAndPinStrict(
        ownerUserId: 'me',
        peerUserId: 'brand-new-peer',
        currentFingerprint: 'x-fp-new',
        currentEd25519Fingerprint: 'ed-fp-new',
        bundleEpoch: 2,
        bundleSerial: 5,
        namespace: KeyTrustNamespace.v2,
      );
      expect(storage.writeCount, beforeCommitWrites + 1);
      final saved = await service.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'brand-new-peer',
        namespace: KeyTrustNamespace.v2,
      );
      expect(saved?.callAuthPinned, isTrue);
      expect(saved?.maxVerifiedBundleEpoch, 2);
      expect(saved?.maxVerifiedBundleSerial, 5);
    });

    test('wave4_pin_rollback_restores_previous_remote_fingerprints_before_overwrite', () async {
      var shouldFailPin = false;
      final caller = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'alice',
        peerUserId: 'bob',
        roomId: 'room-1',
        callId: 'call-1',
        callType: 'voice',
        localIdentity: LocalCallAuthIdentity(
          userId: 'alice',
          deviceId: 'dev-a',
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        signFn: (p) async => _fakeSign(p),
      );
      final callee = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'bob',
        peerUserId: 'alice',
        roomId: 'room-1',
        callId: 'call-1',
        callType: 'voice',
        localIdentity: LocalCallAuthIdentity(
          userId: 'bob',
          deviceId: 'dev-b',
          x25519: List<int>.filled(32, 3),
          ed25519: List<int>.filled(32, 4),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        peerBundle: V2VerifiedCallBundle(
          userId: 'alice',
          deviceId: 'dev-a',
          deviceEpoch: 1,
          bundleSerial: 1,
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
        ),
        signFn: (p) async => _fakeSign(p),
        verifyFn: (p, s) async => _fakeVerify(p, s),
        onPinCallAuth: () async {
          if (shouldFailPin) throw StateError('PIN_WRITE_FAIL');
        },
      );

      callee.remoteVerifiedFingerprints = const [_fpB];
      shouldFailPin = true;
      final offer = await caller.signOutgoingSdp(
        sdp: _sampleSdp(fp1: _fpAColon),
        role: 'offer',
      );
      final v1 = await callee.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: offer!,
        expectedRole: 'offer',
      );
      expect(v1.outcome, SdpVerifyOutcome.verifiedNew);
      await expectLater(
        () => callee.markRemoteSdpApplied(
          sdp: _sampleSdp(fp1: _fpAColon),
          verifyResult: v1,
        ),
        throwsStateError,
      );
      expect(callee.remoteVerifiedFingerprints, equals(const [_fpB]));
    });

    test('wave4_signaling_null_coordinator_and_refresh_fail_closed_and_callee_restart_candidates', () async {
      final dummyClient = SupabaseClient('https://example.supabase.co', 'anon');

      // 1. Default authCoordinator == null gagal tertutup secara struktural
      final noAuthPc = _FakeRtcPc();
      final noAuthSig = WebRtcSignalingService(dummyClient);
      var rejectedReason = '';
      noAuthSig.onAuthRejected = (r) => rejectedReason = r;
      noAuthSig.configureSessionForTest(
        peerConnection: noAuthPc,
        myUserId: 'bob',
        isCaller: false,
        allowLegacyUnauthenticatedTestHarness: false,
      );
      await noAuthSig.handleSignalForTest(
        {
          'sender': 'alice',
          'signal_type': 'offer',
          'data': {'sdp': _sampleSdp(), 'type': 'offer'},
        },
        'bob',
        false,
      );
      expect(rejectedReason, isNotEmpty);
      expect(noAuthPc.setRemoteCalls, 0);
      await noAuthSig.cleanUp();

      // 2. Callee menerima offer ICE restart: refresh TURN wajib dipanggil dan gagal jujur pada relay-only
      final relayCalleePc = _FakeRtcPc();
      var calleeRefreshCalled = 0;
      String? failedRestartReason;
      final relayCallee = WebRtcSignalingService(
        dummyClient,
        configuration: const {'iceTransportPolicy': 'relay', 'iceServers': []},
        onRefreshTurnForRestart: (_) async {
          calleeRefreshCalled++;
          return false;
        },
      );
      relayCallee.localStream = _FakeLocalStream([
        _FakeLocalTrack(id: 'a1', kind: 'audio'),
      ]);
      relayCallee.onIceRestartFailed = (r) => failedRestartReason = r;
      relayCallee.configureSessionForTest(
        peerConnection: relayCalleePc,
        myUserId: 'bob',
        isCaller: false,
        expectedPeerUserId: 'alice',
        everConnected: true,
        allowLegacyUnauthenticatedTestHarness: true,
      );
      relayCallee.setRemoteIceUfragForTest('oldUfrag');
      // Kandidat generasi baru tiba SEBELUM offer restart -> tidak dibuang!
      await relayCallee.handleSignalForTest(
        {
          'sender': 'alice',
          'signal_type': 'candidate',
          'data': {
            'candidate': 'candidate:1 1 UDP 2122252543 10.0.0.2 50000 typ relay ufrag newUfrag',
            'sdpMid': '0',
            'sdpMLineIndex': 0,
          },
        },
        'bob',
        false,
      );
      expect(relayCallee.pendingCandidateCount, 1);

      await relayCallee.handleSignalForTest(
        {
          'sender': 'alice',
          'signal_type': 'offer',
          'data': {
            'sdp': _sampleSdp(extra: 'a=ice-ufrag:newUfrag\r\n'),
            'type': 'offer',
          },
        },
        'bob',
        false,
      );
      expect(calleeRefreshCalled, 1);
      expect(failedRestartReason, 'Relay tidak tersedia');
      expect(relayCalleePc.createAnswerCalls, 0);
      await relayCallee.cleanUp();

      // 3. Flush tidak menghapus kandidat yang tiba selama await addCandidate & melaporkan error
      final flushPc = _FakeRtcPc();
      final errors = <Object>[];
      final flushSig = WebRtcSignalingService(
        dummyClient,
        onRefreshTurnForRestart: (_) async => true,
      );
      flushSig.localStream = _FakeLocalStream([
        _FakeLocalTrack(id: 'a1', kind: 'audio'),
      ]);
      flushSig.onError = errors.add;
      flushSig.sendSignalOverride = (_, _, _) async {};
      flushSig.configureSessionForTest(
        peerConnection: flushPc,
        myUserId: 'bob',
        isCaller: false,
        expectedPeerUserId: 'alice',
        everConnected: true,
      );
      flushSig.setRemoteIceUfragForTest('oldUfrag');
      var injectedDuringAwait = false;
      flushPc.onAddCandidate = (c) async {
        if (!injectedDuringAwait) {
          injectedDuringAwait = true;
          await flushSig.handleSignalForTest(
            {
              'sender': 'alice',
              'signal_type': 'candidate',
              'data': {
                'candidate': 'candidate:2 1 UDP 2122252543 10.0.0.3 50001 typ relay ufrag newUfrag',
                'sdpMid': '0',
                'sdpMLineIndex': 0,
              },
            },
            'bob',
            false,
          );
          throw StateError('ADD_CANDIDATE_BOOM');
        }
      };
      await flushSig.handleSignalForTest(
        {
          'sender': 'alice',
          'signal_type': 'candidate',
          'data': {
            'candidate': 'candidate:1 1 UDP 2122252543 10.0.0.2 50000 typ relay ufrag newUfrag',
            'sdpMid': '0',
            'sdpMLineIndex': 0,
          },
        },
        'bob',
        false,
      );
      await flushSig.handleSignalForTest(
        {
          'sender': 'alice',
          'signal_type': 'offer',
          'data': {
            'sdp': _sampleSdp(extra: 'a=ice-ufrag:newUfrag\r\n'),
            'type': 'offer',
          },
        },
        'bob',
        false,
      );
      expect(flushPc.addedCandidates.length, 1);
      expect(
        flushPc.addedCandidates.single.candidate,
        contains('10.0.0.3'),
      );
      expect(
        errors.any(
          (e) =>
              e is WebRtcSignalingError &&
              e.code == WebRtcSignalingErrorCode.addCandidateFailed,
        ),
        isTrue,
      );
      await flushSig.cleanUp();
    });

    testWidgets('wave4_masked_pip_and_unknown_call_and_incoming_hide_real_identity', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: CallFloatingPipView(
              isVideoCall: false,
              chatName: 'Mekaar',
              avatarInitial: null,
              isMasked: true,
              statusText: '00:12',
            ),
          ),
        ),
      );
      expect(find.text('Mekaar'), findsOneWidget);
      expect(find.text('M'), findsNothing);

      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: IncomingCallScreen(
              callId: 'c-unk',
              roomId: 'r-unk',
              callerId: 'u-unk',
              callerName: 'Rahasia Vault',
              callType: 'voice',
              isVaultLocked: false,
              isVaultStatusKnown: false,
            ),
          ),
        ),
      );
      expect(find.text('Panggilan Masuk'), findsOneWidget);
      expect(find.text('Rahasia Vault'), findsNothing);
      expect(find.text('Tolak dengan pesan'), findsNothing);

      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: CallScreen(
              callId: 'c-route-unk',
              roomId: 'r-route-unk',
              chatName: 'Rahasia Vault',
              callerId: 'u1',
              receiverId: 'u2',
              isCaller: true,
              callType: 'voice',
              isVaultStatusKnown: false,
              isVaultMasked: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Mekaar'), findsOneWidget);
      expect(find.text('Rahasia Vault'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('SAS 8 emoji simetris dan berbeda antar mode legacy vs v2', () {
      final p1 = CallSasParty(
        userId: 'alice',
        x25519: List<int>.filled(32, 1),
        ed25519: List<int>.filled(32, 2),
        fingerprintsHex64: const [_fpA],
      );
      final p2 = CallSasParty(
        userId: 'bob',
        x25519: List<int>.filled(32, 3),
        ed25519: List<int>.filled(32, 4),
        fingerprintsHex64: const [_fpB],
      );
      final a = CallE2eeHelper.computeAuthenticatedCallSasEmojis(
        callId: 'call-1',
        partyA: p1,
        partyB: p2,
      );
      final b = CallE2eeHelper.computeAuthenticatedCallSasEmojis(
        callId: 'call-1',
        partyA: p2,
        partyB: p1,
      );
      expect(a, isNotNull);
      expect(a!.length, 8);
      expect(a, equals(b));

      final legacy = CallE2eeHelper.computeLegacyCallSasEmojis(
        callId: 'call-1',
        userId1: 'alice',
        userId2: 'bob',
        fingerprints1Hex64: const [_fpA],
        fingerprints2Hex64: const [_fpB],
      );
      expect(legacy.length, 8);
      expect(a, isNot(equals(legacy)));

      final legacyWithSecond = CallE2eeHelper.computeLegacyCallSasEmojis(
        callId: 'call-1',
        userId1: 'alice',
        userId2: 'bob',
        fingerprints1Hex64: const [_fpA, _fpB],
        fingerprints2Hex64: const [_fpB],
      );
      expect(legacyWithSecond, isNot(equals(legacy)));
    });

    test('envelope menolak field ekstra dan fingerprint tanpa nilai ditolak', () {
      expect(
        CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(
          'v=0\r\na=fingerprint:sha-256\r\nm=audio 9\r\n',
        ),
        isNull,
      );
      expect(
        CallSdpAuthEnvelope.tryParse({
          'v': 2,
          'kind': 'v2',
          'sender_id': 'alice',
          'receiver_id': 'bob',
          'room_id': 'r1',
          'call_id': 'c1',
          'call_type': 'voice',
          'role': 'offer',
          'sdp_seq': 0,
          'sdp_sha256': base64Encode(List<int>.filled(32, 1)),
          'fingerprints': const [_fpA],
          'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
          'bundle_epoch': 1,
          'bundle_serial': 1,
          'signature': base64Encode(List<int>.filled(64, 3)),
          'extra_unexpected': true,
        }),
        isNull,
      );
    });

    test('signOutgoingSdp blocked menolak dan seq konkuren unik mulai 0', () async {
      final blocked = CallAuthSessionCoordinator(
        mode: CallAuthMode.blocked,
        myUserId: 'alice',
        peerUserId: 'bob',
        roomId: 'r1',
        callId: 'c1',
        callType: 'voice',
      );
      expect(
        await blocked.signOutgoingSdp(sdp: _sampleSdp(), role: 'offer'),
        isNull,
      );

      final coord = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'alice',
        peerUserId: 'bob',
        roomId: 'r1',
        callId: 'c1',
        callType: 'voice',
        localIdentity: LocalCallAuthIdentity(
          userId: 'alice',
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        signFn: (p) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return _fakeSign(p);
        },
      );
      final results = await Future.wait([
        coord.signOutgoingSdp(sdp: _sampleSdp(), role: 'offer'),
        coord.signOutgoingSdp(sdp: _sampleSdp(), role: 'offer'),
      ]);
      final seqs = results
          .map((r) => (r!['auth'] as Map<String, dynamic>)['sdp_seq'] as int)
          .toList()
        ..sort();
      expect(seqs, equals([0, 1]));
    });

    test('kriteria_mesin_grep_produksi_gelombang4', () {
      // 1. Tidak ada hardcode status vault aman pada pemanggil rute
      for (final routeCaller in [
        'lib/main.dart',
        'lib/features/chat/screens/incoming_call_screen.dart',
        'lib/features/chat/screens/chat_screen.dart',
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
      ]) {
        final src = File(routeCaller).readAsStringSync();
        expect(
          src,
          isNot(contains('isRoomOrPeerVaulted: false')),
          reason: '$routeCaller tidak boleh hardcode isRoomOrPeerVaulted: false',
        );
        expect(
          src,
          isNot(contains('isVaultUnlockedForMaster: true')),
          reason: '$routeCaller tidak boleh hardcode isVaultUnlockedForMaster: true',
        );
      }

      // 2. Urutan accept penerima: klaim -> mode -> izin mic -> answered
      final incomingSrc =
          File('lib/features/chat/screens/incoming_call_screen.dart')
              .readAsStringSync();
      final acceptStart = incomingSrc.indexOf('Future<void> _acceptCall()');
      final acceptBody = incomingSrc.substring(acceptStart);
      final claimIdx = acceptBody.indexOf('CallOwnershipCoordinator.instance.tryClaim(');
      final modeIdx = acceptBody.indexOf('CallAuthBootstrap.evaluateForCall(');
      final micIdx = acceptBody.indexOf('PermissionsHelper.requestMic()');
      final answeredIdx = acceptBody.indexOf("updateCallStatus(widget.callId, 'answered')");
      expect(claimIdx, greaterThan(0));
      expect(modeIdx, greaterThan(claimIdx));
      expect(micIdx, greaterThan(modeIdx));
      expect(answeredIdx, greaterThan(micIdx));
      expect(incomingSrc, contains('receivedAuthEnvelopePresent: _seenIncomingAuthEnvelope'));

      // 3. CallScreen tanpa kode mati createCall kedua, pakai expectedGeneration, onLocalTrackEnded, dan displayIdentity
      final callScreenSrc =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(RegExp(r'\.createCall\(').allMatches(callScreenSrc).length, 1);
      expect(callScreenSrc, isNot(contains('?? widget.roomId')));
      expect(callScreenSrc, contains('expectedGeneration: statsGen'));
      expect(callScreenSrc, contains('signaling.onLocalTrackEnded = _handleLocalTrackEnded'));
      expect(callScreenSrc, contains('receivedAuthEnvelopePresent: widget.seenIncomingAuthEnvelope'));
      expect(callScreenSrc, contains('displayIdentity.displayName'));

      // 4. WebRTC signaling memasang track.onEnded, sdpSigningFailed, & native vault_synced ketat
      final sigSrc =
          File('lib/data/services/webrtc_signaling_service.dart').readAsStringSync();
      expect(sigSrc, contains('track.onEnded ='));
      expect(sigSrc, contains('WebRtcSignalingErrorCode.sdpSigningFailed'));

      final bridgeKt = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt',
      ).readAsStringSync();
      expect(bridgeKt, contains('if (hiddenRooms != null && hiddenContacts != null)'));

      final appSrc = File('lib/app.dart').readAsStringSync();
      expect(appSrc, contains('vaultRepo.isVaultCacheReady'));

      // 5. Nol endSession(), nol domain lama, nol activeCallIdProvider.notifier).state = null di lib/
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final src = entity.readAsStringSync();
        expect(src.contains('mekaar-v2-sdp-dtls-v1'), isFalse,
            reason: 'Domain lama masih ada di ${entity.path}');
        expect(src.contains('.endSession()'), isFalse,
            reason: 'endSession() tanpa token masih ada di ${entity.path}');
        expect(src.contains('activeCallIdProvider.notifier).state = null'), isFalse,
            reason: 'Reset activeCallIdProvider tanpa token masih ada di ${entity.path}');
      }
    });

    test('badge penerima menunggu markLocalSdpSent, plain SDP pasca envelope ditolak, dan rollback gagal pin', () async {
      var failPin = true;
      final coord = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'bob',
        peerUserId: 'alice',
        roomId: 'room-1',
        callId: 'real-call-id-123',
        callType: 'voice',
        allowFirstContactLegacyFallback: true,
        localIdentity: LocalCallAuthIdentity(
          userId: 'bob',
          deviceId: 'dev-b',
          x25519: List<int>.filled(32, 3),
          ed25519: List<int>.filled(32, 4),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        peerBundle: V2VerifiedCallBundle(
          userId: 'alice',
          deviceId: 'dev-a',
          deviceEpoch: 1,
          bundleSerial: 1,
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
        ),
        signFn: (p) async => _fakeSign(p),
        verifyFn: (p, s) async => _fakeVerify(p, s),
        onPinCallAuth: () async {
          if (failPin) throw StateError('PIN_STORAGE_FAILED');
        },
      );

      final caller = CallAuthSessionCoordinator(
        mode: CallAuthMode.authenticatedV2,
        myUserId: 'alice',
        peerUserId: 'bob',
        roomId: 'room-1',
        callId: 'real-call-id-123',
        callType: 'voice',
        localIdentity: LocalCallAuthIdentity(
          userId: 'alice',
          deviceId: 'dev-a',
          x25519: List<int>.filled(32, 1),
          ed25519: List<int>.filled(32, 2),
          bundleEpoch: 1,
          bundleSerial: 1,
        ),
        signFn: (p) async => _fakeSign(p),
      );
      final offer = await caller.signOutgoingSdp(sdp: _sampleSdp(), role: 'offer');
      final v1 = await coord.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: offer!,
        expectedRole: 'offer',
      );
      expect(v1.outcome, SdpVerifyOutcome.verifiedNew);
      expect(coord.hasSeenAuthEnvelope, isTrue);

      await expectLater(
        () => coord.markRemoteSdpApplied(sdp: _sampleSdp(), verifyResult: v1),
        throwsStateError,
      );
      expect(coord.bothSdpsVerified, isFalse);

      final plainAfterEnv = await coord.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: {'sdp': _sampleSdp(), 'type': 'offer'},
        expectedRole: 'offer',
      );
      expect(plainAfterEnv.outcome, SdpVerifyOutcome.rejected);

      failPin = false;
      final vRetry = await coord.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: offer,
        expectedRole: 'offer',
      );
      expect(vRetry.outcome, SdpVerifyOutcome.verifiedNew);
      await coord.markRemoteSdpApplied(sdp: _sampleSdp(), verifyResult: vRetry);

      await coord.signOutgoingSdp(sdp: _sampleSdp(), role: 'answer');
      expect(coord.bothSdpsVerified, isFalse);
      coord.markLocalSdpSent();
      expect(coord.bothSdpsVerified, isTrue);
    });
  });
}
