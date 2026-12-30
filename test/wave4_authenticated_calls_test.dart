import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/call_e2ee_helper.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/features/chat/utils/call_auth_controller.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/utils/call_ownership_coordinator.dart';
import 'package:mekaar_chat/features/chat/widgets/call_e2ee_badge.dart';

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

  group('Gelombang 4 — Diagnostik, Vault, Ownership, Structural Guards', () {
    test('wave4_candidate_flush_waits_for_authenticated_sdp', () {
      final src =
          File('lib/data/services/webrtc_signaling_service.dart').readAsStringSync();
      expect(src, contains('verifyIncomingSdp('));
      expect(src, contains('onAuthRejected?.call('));
      expect(src, contains('_maxQueuedCandidates = 64'));
    });

    test('wave4_relay_diagnostic_requires_local_relay_pair', () {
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
    });

    test('wave4_vault_identity_generic_on_every_call_surface', () {
      for (final surface in CallDisplaySurface.values) {
        final resolved = CallDisplayIdentityResolver.resolve(
          surface: surface,
          rawDisplayName: 'Rahasia Vault',
          rawAvatarUrl: 'https://example.com/secret.png',
          isGuestOrDecoy: true,
          isAppLocked: false,
          isVaultStatusKnown: true,
          isRoomOrPeerVaulted: true,
          isVaultUnlockedForMaster: false,
        );
        expect(resolved.isMasked, isTrue);
        expect(resolved.canFetchAvatar, isFalse);
        expect(resolved.avatarUrl, isNull);
        expect(resolved.avatarInitial, isNull);
        expect(
          resolved.displayName,
          surface == CallDisplaySurface.incoming
              ? 'Panggilan Masuk'
              : 'Mekaar',
        );
      }
    });

    test('wave4_double_call_claim_covers_outgoing_setup_without_call_id', () {
      final first = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-1',
        callId: null,
        isOutgoing: true,
      );
      expect(first.isClaimed, isTrue);

      final second = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-2',
        callId: 'call-99',
        isOutgoing: false,
      );
      expect(second.isBusy, isTrue);

      expect(
        CallOwnershipCoordinator.instance.release('wrong-owner'),
        isFalse,
      );
      expect(
        CallOwnershipCoordinator.instance.release(first.token!.ownerId),
        isTrue,
      );
    });

    test('wave4_slide_cancel_and_failed_accept_reset', () {
      final src =
          File('lib/features/chat/screens/incoming_call_screen.dart').readAsStringSync();
      expect(src, contains('onVerticalDragCancel: _onVerticalDragCancel'));
      expect(src, contains('_isArmed'));
      expect(src, contains('_resetSlideState()'));
    });

    test('wave4_camera_denied_initializes_audio_only', () {
      final src =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(src, contains('initMedia(_isVideoCall && _isVideoOn)'));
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

      // SAS legacy berubah bila fingerprint kedua salah satu pihak berubah.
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

    test('penjaga struktural wiring produksi Gelombang 4', () {
      final callScreenSrc =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callScreenSrc, contains('CallAuthBootstrap.evaluateForCall('));
      expect(callScreenSrc, contains('authCoordinator: _authCoordinator'));
      expect(
        callScreenSrc,
        contains('onRefreshTurnForRestart: _refreshTurnConfigurationForRestart'),
      );
      expect(callScreenSrc, contains('CallOwnershipCoordinator.instance.bindCallId('));
      expect(callScreenSrc, contains('computeAuthenticatedCallSasEmojis('));
      expect(callScreenSrc, contains('computeLegacyCallSasEmojis('));
      expect(callScreenSrc, contains("failureStage = 'turn_fetch'".replaceAll('failureStage', '_diagnosticFailureStage')));
      expect(callScreenSrc, contains('peerId: otherUserId'));
      expect(callScreenSrc, contains('isVaulted: resolved.isMasked'));
      expect(callScreenSrc, contains('deferJoinedUntilMediaReady: true'));
      expect(callScreenSrc, contains('signaling.announceCalleeJoined('));

      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final src = entity.readAsStringSync();
        expect(
          src.contains('mekaar-v2-sdp-dtls-v1'),
          isFalse,
          reason: 'Domain lama masih ada di ${entity.path}',
        );
      }
    });

    test('penjaga struktural perbaikan lanjutan Gelombang 4 end-to-end', () {
      final callScreenSrc =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callScreenSrc, isNot(contains('?? widget.roomId')));

      for (final routeCaller in [
        'lib/main.dart',
        'lib/features/chat/screens/incoming_call_screen.dart',
        'lib/features/chat/screens/chat_screen.dart',
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
      ]) {
        expect(
          File(routeCaller).readAsStringSync(),
          contains("'isVaultMasked':"),
          reason: '$routeCaller wajib mengisi isVaultMasked dari resolver',
        );
      }

      final incomingSrc =
          File('lib/features/chat/screens/incoming_call_screen.dart')
              .readAsStringSync();
      expect(incomingSrc, contains('shouldBlockGuestVaultCall'));

      final listenerSrc =
          File('lib/features/chat/providers/call_invitation_listener.dart')
              .readAsStringSync();
      expect(listenerSrc, contains('CallOwnershipCoordinator.instance.activeToken'));

      final sigSrc =
          File('lib/data/services/webrtc_signaling_service.dart')
              .readAsStringSync();
      expect(sigSrc, contains('recordLegacyLocalSdp('));
      expect(sigSrc, contains('markLocalSdpSent()'));

      final authSrc =
          File('lib/features/auth/providers/auth_provider.dart')
              .readAsStringSync();
      final logoutIdx = authSrc.indexOf('Future<void> logout() async');
      final logoutBody = authSrc.substring(logoutIdx, logoutIdx + 300);
      expect(logoutBody, contains('hangupActiveCallBeforeSignOut()'));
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

      // Gagal pin melempar dan me-rollback state verifikasi.
      await expectLater(
        () => coord.markRemoteSdpApplied(sdp: _sampleSdp(), verifyResult: v1),
        throwsStateError,
      );
      expect(coord.bothSdpsVerified, isFalse);

      // SDP polos sesudah envelope terlihat ditolak (tidak turun ke legacy).
      final plainAfterEnv = await coord.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: {'sdp': _sampleSdp(), 'type': 'offer'},
        expectedRole: 'offer',
      );
      expect(plainAfterEnv.outcome, SdpVerifyOutcome.rejected);

      // Retransmisi offer yang sama sesudah storage pulih berhasil.
      failPin = false;
      final vRetry = await coord.verifyIncomingSdp(
        signalSenderId: 'alice',
        data: offer,
        expectedRole: 'offer',
      );
      expect(vRetry.outcome, SdpVerifyOutcome.verifiedNew);
      await coord.markRemoteSdpApplied(sdp: _sampleSdp(), verifyResult: vRetry);

      // Badge penerima tetap false sebelum markLocalSdpSent().
      await coord.signOutgoingSdp(sdp: _sampleSdp(), role: 'answer');
      expect(coord.bothSdpsVerified, isFalse);
      coord.markLocalSdpSent();
      expect(coord.bothSdpsVerified, isTrue);
    });
  });
}
