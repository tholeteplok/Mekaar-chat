import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pinned_message_bar.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('R10 Kontrak Clean Slate & Cutoff Retroaktif (7 tes bernama)', () {
    test('instal_ulang_listener_menang_balapan_tetap_bersih', () async {
      final slate = NewDeviceCleanSlateService.instance;
      const uid = 'u-race-1';
      final shouldSkip = await slate.shouldSkipBackgroundIdentityInit(
        uid,
        checkLocalIdentityState: () async =>
            LocalIdentityStorageState.provenAbsent,
        checkLocalEd25519IdentityState: () async =>
            LocalIdentityStorageState.present,
      );
      expect(shouldSkip, isTrue);

      final shouldSkipErr = await slate.shouldSkipBackgroundIdentityInit(
        'u-race-err',
        checkLocalIdentityState: () async => LocalIdentityStorageState.error,
        checkLocalEd25519IdentityState: () async =>
            LocalIdentityStorageState.present,
      );
      expect(shouldSkipErr, isTrue);
    });

    test('instal_ulang_proses_terbunuh_sesudah_login_resume_bersih', () async {
      final slate = NewDeviceCleanSlateService.instance;
      const uid = 'u-kill-1';
      final t0 = DateTime.utc(2027, 1, 2, 1, 0, 0);
      await slate.writePendingCleanSlate(
        userId: uid,
        resetStartedAtUtc: t0,
      );
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isTrue);

      final cleared = <String>[];
      final res = await slate.execute(
        userId: uid,
        ports: NewDeviceCleanSlatePorts(
          fetchAllRoomScopes: () async => const [
            ResetRoomScope(roomId: 'r-1', isGroup: false),
            ResetRoomScope(roomId: 'g-1', isGroup: true),
          ],
          fetchServerTimeStrict: () async => t0.add(const Duration(seconds: 5)),
          markServerRoomReset: (roomId, resetAt) async {
            expect(resetAt, equals(t0));
            cleared.add(roomId);
            return RoomResetMarkerResult.cleared(resetAt);
          },
          deleteLocalRoomMessagesUpTo: (_, _) async {},
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {},
          checkLocalIdentityState: () async =>
              LocalIdentityStorageState.provenAbsent,
          checkLocalEd25519IdentityState: () async =>
              LocalIdentityStorageState.provenAbsent,
        ),
      );
      expect(res.completed, isTrue);
      expect(cleared, containsAll(['r-1', 'g-1']));
      expect(
        await slate.readDecision(uid),
        equals(CleanSlateDecision.completed),
      );
    });

    test('retroaktif_cutoff_identitas_pesan_baru_selamat', () async {
      final slate = NewDeviceCleanSlateService.instance;
      final cutoff = DateTime.utc(2027, 1, 2, 0, 0, 0);
      final serverNow = DateTime.utc(2027, 1, 2, 2, 0, 0);
      DateTime? usedCutoff;

      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: 'u-retro-ok',
        isMasterSession: true,
        serverKeyUpdatedAtUtc: cutoff,
        serverNowUtc: serverNow,
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: true,

        hasServerPreCutoffEncryptedHistory: true,
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'r-old', isGroup: false),
        ],
        markServerRoomAtCutoff: (roomId, c) async {
          usedCutoff = c;
          return RoomResetMarkerResult.cleared(c);
        },
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );

      expect(res.status, equals(RetroactiveCleanSlateStatus.cleaned));
      expect(usedCutoff, equals(cutoff));
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'pin-unknown-time',
          pinnedMessageCreatedAt: null,
          myHistoryClearedAt: cutoff,
        ),
        isFalse,
      );
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'pin-new',
          pinnedMessageCreatedAt: cutoff.add(const Duration(minutes: 1)),
          myHistoryClearedAt: cutoff,
        ),
        isTrue,
      );
    });

    test(
      'retroaktif_cutoff_tidak_terbukti_tidak_membersihkan_diam_diam',
      () async {
        final slate = NewDeviceCleanSlateService.instance;
        var calledClear = false;
        final res = await slate.evaluateAndRunRetroactiveCleanSlate(
          userId: 'u-retro-unproven',
          isMasterSession: true,
          serverKeyUpdatedAtUtc: DateTime.utc(2027, 1, 2, 0, 0, 0),
          serverNowUtc: DateTime.utc(2027, 1, 2, 1, 0, 0),
          localFingerprintsMatchServer: false,
          readableNonSentinelCountAtOrBeforeCutoff: 3,
          hasDirtyPreCutoffHistory: true,

          hasServerPreCutoffEncryptedHistory: true,
          fetchAllRoomScopes: () async => const [
            ResetRoomScope(roomId: 'r-safe', isGroup: false),
          ],
          markServerRoomAtCutoff: (_, c) async {
            calledClear = true;
            return RoomResetMarkerResult.cleared(c);
          },
          deleteLocalRoomMessagesUpTo: (_, _) async {
            calledClear = true;
          },
          clearLocalRoomCacheSummaryUpTo: (_, _) async {
            calledClear = true;
          },
          deleteLocalRoomCallsUpTo: (_, _) async {
            calledClear = true;
          },
        );
        expect(res.status, equals(RetroactiveCleanSlateStatus.needsManualChoice));
        expect(calledClear, isFalse);
      },
    );

    test('update_menimpa_tidak_memicu_clean_slate', () async {
      final slate = NewDeviceCleanSlateService.instance;
      const uid = 'u-upgrade';
      await slate.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isFalse);
      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: uid,
        isMasterSession: true,
        serverKeyUpdatedAtUtc: DateTime.utc(2026, 12, 1),
        serverNowUtc: DateTime.utc(2027, 1, 2),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 10,
        hasDirtyPreCutoffHistory: false,

        hasServerPreCutoffEncryptedHistory: false,
        fetchAllRoomScopes: () async => const [],
        markServerRoomAtCutoff: (_, c) async => RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(
        res.status,
        equals(RetroactiveCleanSlateStatus.skippedNoDirtyHistory),
      );
    });

    test('registrasi_baru_dan_guest_nol_penandaan', () async {
      final slate = NewDeviceCleanSlateService.instance;
      await slate.writeDecision(
        userId: 'u-fresh',
        decision: CleanSlateDecision.freshRegistration,
      );
      expect(await slate.shouldSkipBackgroundIdentityInit('u-fresh'), isFalse);

      final guestRes = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: 'u-guest',
        isMasterSession: false,
        serverKeyUpdatedAtUtc: DateTime.utc(2027, 1, 1),
        serverNowUtc: DateTime.utc(2027, 1, 2),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: true,

        hasServerPreCutoffEncryptedHistory: true,
        fetchAllRoomScopes: () async => const [],
        markServerRoomAtCutoff: (_, c) async => RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(guestRes.status, equals(RetroactiveCleanSlateStatus.skippedNotMaster));
    });

    test('legal_hold_held_diberitahukan_room_lain_bersih', () async {
      final slate = NewDeviceCleanSlateService.instance;
      final cutoff = DateTime.utc(2027, 1, 2, 0, 0, 0);
      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: 'u-hold',
        isMasterSession: true,
        serverKeyUpdatedAtUtc: cutoff,
        serverNowUtc: DateTime.utc(2027, 1, 2, 1, 0, 0),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: true,

        hasServerPreCutoffEncryptedHistory: true,
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'r-held', isGroup: false),
          ResetRoomScope(roomId: 'r-clean', isGroup: true),
        ],
        markServerRoomAtCutoff: (roomId, c) async {
          if (roomId == 'r-held') {
            return const RoomResetMarkerResult.held();
          }
          return RoomResetMarkerResult.cleared(c);
        },
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(res.status, equals(RetroactiveCleanSlateStatus.cleaned));
      expect(res.heldRoomCount, equals(1));
      expect(res.clearedRoomCount, equals(1));
      expect(res.hasLegalHoldExclusions, isTrue);
    });
  });
}
