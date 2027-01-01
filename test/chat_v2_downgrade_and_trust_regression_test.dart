import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemSecureStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> _data = <String, String>{};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      _data[key];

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
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
  }
}

class _FakeV2BlockedDistService extends Fake
    implements GroupKeyDistributionService {
  @override
  Future<SkdmDistributionReport> distributeSenderKeyToGroupMembersDetailed({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
    bool forceResend = false,
    bool forceServerCheck = false,
  }) async {
    return const SkdmDistributionReport(
      attempted: 1,
      succeeded: 0,
      failed: 1,
      v2DowngradeBlockedMemberIds: ['member-v2'],
      identityPublished: true,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  tearDown(() {
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  test(
    'e2ee_room_status_v2_room_with_flag_disabled_reports_v2DowngradeBlocked',
    () async {
      ProtocolV2Service.instance.protocolV2EnabledOverride = false;
      final notifier = E2eeRoomStatusNotifier('room-v2-test');
      addTearDown(notifier.dispose);

      notifier.configureForRoom(
        isGroup: false,
        encryptionVersion: 2,
        peerUserId: 'peer-1',
      );
      expect(notifier.state, E2eeRoomStatus.v2DowngradeBlocked);

      await notifier.initializeRoomSecurity(
        isGroup: false,
        encryptionVersion: 2,
        peerUserId: 'peer-1',
      );
      expect(notifier.state, E2eeRoomStatus.v2DowngradeBlocked);
    },
  );

  test(
    'group_send_surfaces_ProtocolV2DowngradeBlockedException_when_skdm_blocked_by_v2_direct_room',
    () async {
      await expectLater(
        () => ChatRepository.distributeOrThrowForGroupSend(
          distributionService: _FakeV2BlockedDistService(),
          roomId: 'group-1',
          currentUserId: 'me',
          memberIds: const ['member-v2'],
        ),
        throwsA(isA<ProtocolV2DowngradeBlockedException>()),
      );
    },
  );

  test(
    'evaluatePeerFingerprint_v2_keeps_W4a_default_no_pin_and_persists_when_persistIfEmpty_true',
    () async {
      final storage = _MemSecureStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: storage);

      // Default W4a pada namespace v2 tidak mem-pin record kosong.
      await trust.evaluatePeerFingerprint(
        ownerUserId: 'me',
        peerUserId: 'peer-w4a',
        currentFingerprint: 'fp-x-1',
        currentEd25519Fingerprint: 'fp-ed-1',
        namespace: KeyTrustNamespace.v2,
      );
      expect(
        await trust.readRecordStrict(
          ownerUserId: 'me',
          peerUserId: 'peer-w4a',
          namespace: KeyTrustNamespace.v2,
        ),
        isNull,
      );

      // Jalur sah ProtocolV2Service meneruskan persistIfEmpty: true -> TOFU tersimpan.
      await trust.evaluatePeerFingerprint(
        ownerUserId: 'me',
        peerUserId: 'peer-v2-tofu',
        currentFingerprint: 'fp-x-2',
        currentEd25519Fingerprint: 'fp-ed-2',
        namespace: KeyTrustNamespace.v2,
        persistIfEmpty: true,
      );
      final rec = await trust.readRecordStrict(
        ownerUserId: 'me',
        peerUserId: 'peer-v2-tofu',
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec, isNotNull);
      expect(rec!.fingerprint, 'fp-x-2');
      expect(rec.ed25519Fingerprint, 'fp-ed-2');
      expect(rec.isVerified, isFalse);
    },
  );
}
