import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/features/auth/providers/password_change_alert_listener.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/screens/new_password_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const uid = 'uid-b3-test';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    PasswordChangeAlertListener.clearLocalSecurityEventsForTest();
    // C28: reset sadar hanya sesudah evaluasi clean-slate terekam;
    // pengguna uji ini sudah dievaluasi (bukan belum-dievaluasi).
    await NewDeviceCleanSlateService.instance.writeDecision(
      userId: uid,
      decision: CleanSlateDecision.notNeeded,
    );
  });

  group('B-3: Verifikasi 0-Baris Reset E2EE & Peringatan Startup Offline-Safe', () {
    test(
      'forceResetIdentity membatalkan seluruh langkah destruktif jika update last_security_event mengembalikan 0 baris (null)',
      () async {
        var keyDeleted = false;
        var groupReset = false;
        var identityPublished = false;
        Map<String, dynamic>? seenPatch;

        await expectLater(
          E2eeService.instance.forceResetIdentity(
            userIdForTest: uid,
            profilePatchForTest: (userId, patch) async {
              seenPatch = patch;
              // Simulasi RLS menolak / 0 baris ter-update (.maybeSingle() -> null)
              return null;
            },
            deleteLocalKeyForTest: (_) async {
              keyDeleted = true;
            },
            resetGroupIdentityForTest: (_) async {
              groupReset = true;
            },
            publishIdentityForTest: (_) async {
              identityPublished = true;
            },
          ),
          throwsStateError,
        );

        expect(seenPatch?.containsKey('last_security_event'), isTrue);
        expect(seenPatch?.containsKey('e2ee_key_backup'), isTrue);
        expect(seenPatch?['e2ee_key_backup'], isNull);
        expect(keyDeleted, isFalse);
        expect(groupReset, isFalse);
        expect(identityPublished, isFalse);
      },
    );

    test(
      'forceResetIdentity membatalkan reset jika nilai last_security_event kembali tidak cocok atau melempar error, dan memverifikasi pengosongan backup',
      () async {
        var keyDeleted = false;
        var backupClearedVerified = false;

        // Kasus nilai kembali tidak cocok
        await expectLater(
          E2eeService.instance.forceResetIdentity(
            userIdForTest: uid,
            profilePatchForTest: (_, _) async => {
              'last_security_event': 'STALE_OTHER_MARKER',
            },
            deleteLocalKeyForTest: (_) async => keyDeleted = true,
            resetGroupIdentityForTest: (_) async {},
            publishIdentityForTest: (_) async {},
          ),
          throwsStateError,
        );
        expect(keyDeleted, isFalse);

        // Kontra-contoh cbc2067 (T-4a): penanda tercatat tetapi pengosongan e2ee_key_backup
        // gagal / 0 baris / tidak null -> WAJIB batal TOTAL dengan NOL destruksi kunci lokal
        keyDeleted = false;
        var groupReset = false;
        var identityPublished = false;
        await expectLater(
          E2eeService.instance.forceResetIdentity(
            userIdForTest: uid,
            profilePatchForTest: (_, patch) async => {
              'id': uid,
              'last_security_event': patch['last_security_event'],
              // Simulasikan e2ee_key_backup tetap non-null (gagal terhapus di server)
              'e2ee_key_backup': 'STILL_PRESENT_BACKUP',
            },
            deleteLocalKeyForTest: (_) async => keyDeleted = true,
            resetGroupIdentityForTest: (_) async => groupReset = true,
            publishIdentityForTest: (_) async => identityPublished = true,
          ),
          throwsStateError,
        );
        expect(keyDeleted, isFalse);
        expect(groupReset, isFalse);
        expect(identityPublished, isFalse);

        // Kasus sukses penuh (marker + backup null terverifikasi sebelum destruksi lokal)
        final steps = <String>[];
        await E2eeService.instance.forceResetIdentity(
          userIdForTest: uid,
          profilePatchForTest: (_, patch) async {
            steps.add('server_verified');
            if (patch.containsKey('e2ee_key_backup') &&
                patch['e2ee_key_backup'] == null) {
              backupClearedVerified = true;
            }
            return {
              'id': uid,
              'last_security_event': patch['last_security_event'],
              'e2ee_key_backup': null,
            };
          },
          deleteLocalKeyForTest: (_) async => steps.add('delete_local'),
          resetGroupIdentityForTest: (_) async => steps.add('reset_group'),
          publishIdentityForTest: (_) async => steps.add('publish_new'),
        );
        expect(backupClearedVerified, isTrue);
        expect(
          steps,
          ['server_verified', 'delete_local', 'reset_group', 'publish_new'],
        );
      },
    );

    test(
      'Startup offline-lalu-online: marker baru memicu tepat 1 alert, restart berikut 0 alert, & pembuat reset tidak meng-alert diri sendiri',
      () async {
        var passwordAlerts = 0;
        final e2eeAlerts = <String>[];

        var listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async => passwordAlerts++,
          triggerE2eeResetAlertOverride: (m) async => e2eeAlerts.add(m),
        );

        // Perangkat lama memuat profil saat kembali online setelah offline selama reset E2EE terjadi
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'E2EE_IDENTITY_RESET:remote-evt-1',
        );
        expect(e2eeAlerts, ['E2EE_IDENTITY_RESET:remote-evt-1']);
        expect(passwordAlerts, 0);

        // Restart penuh dengan instance listener & in-memory state baru -> 0 alert
        PasswordChangeAlertListener.clearLocalSecurityEventsForTest();
        listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async => passwordAlerts++,
          triggerE2eeResetAlertOverride: (m) async => e2eeAlerts.add(m),
        );
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'E2EE_IDENTITY_RESET:remote-evt-1',
        );
        expect(e2eeAlerts.length, 1);

        // Perubahan password baru juga dipicu tepat 1x pada startup berikutnya & 0x sesudahnya
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'PASSWORD_CHANGED:pw-evt-2',
        );
        expect(passwordAlerts, 1);
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'PASSWORD_CHANGED:pw-evt-2',
        );
        expect(passwordAlerts, 1);

        // Sesi pembuat reset mencatat lokal secara persisten -> bahkan setelah restart 0 alert
        await PasswordChangeAlertListener.recordLocalSecurityEventPersisted(
          uid,
          'E2EE_IDENTITY_RESET:self-evt-3',
        );
        PasswordChangeAlertListener.clearLocalSecurityEventsForTest();
        listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async => passwordAlerts++,
          triggerE2eeResetAlertOverride: (m) async => e2eeAlerts.add(m),
        );
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'E2EE_IDENTITY_RESET:self-evt-3',
        );
        expect(e2eeAlerts.length, 1);
      },
    );

    test(
      'Interleaving "Reset E2EE saat sesi lama menerima UPDATE profil lain": tepat satu alert E2EE & tidak tertukar kata sandi',
      () async {
        var passwordAlerts = 0;
        final e2eeAlerts = <String>[];
        final listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async => passwordAlerts++,
          triggerE2eeResetAlertOverride: (m) async => e2eeAlerts.add(m),
        );

        // UPDATE profil pertama membawa reset E2EE baru bersamaan perubahan display_name
        await listener.processProfileUpdate(
          oldRecord: {'id': uid, 'display_name': 'Lama'},
          newRecord: {
            'id': uid,
            'display_name': 'Baru',
            'last_security_event': 'E2EE_IDENTITY_RESET:evt-interleave',
          },
        );
        // UPDATE profil kedua menyusul (mengubah avatar/bio dengan last_security_event sama)
        await listener.processProfileUpdate(
          oldRecord: {
            'id': uid,
            'last_security_event': 'E2EE_IDENTITY_RESET:evt-interleave',
          },
          newRecord: {
            'id': uid,
            'bio': 'Updated bio',
            'last_security_event': 'E2EE_IDENTITY_RESET:evt-interleave',
          },
        );

        expect(e2eeAlerts, ['E2EE_IDENTITY_RESET:evt-interleave']);
        expect(passwordAlerts, 0);
      },
    );

    test('Profile memuat last_security_event dan kolom aman AuthRepository menyertakannya', () {
      final now = DateTime.utc(2026, 12, 12).toIso8601String();
      final p = Profile.fromJson({
        'id': uid,
        'username': 'u_b3',
        'email': 'b3@mekaar.test',
        'pin_hash': '',
        'created_at': now,
        'updated_at': now,
        'last_security_event': 'E2EE_IDENTITY_RESET:abc',
      });
      expect(p.lastSecurityEvent, 'E2EE_IDENTITY_RESET:abc');
      expect(p.toJson()['last_security_event'], 'E2EE_IDENTITY_RESET:abc');

      final authRepoSrc = File(
        'lib/data/repositories/auth_repository.dart',
      ).readAsStringSync();
      expect(authRepoSrc, contains('last_security_event'));
    });

    test('Struktural: kontrak forceResetIdentity berpenanda & backup PIN sudah dipensiunkan', () {
      final pinScreen = File('lib/features/auth/screens/pin_screen.dart').readAsStringSync();
      final authProvider = File('lib/features/auth/providers/auth_provider.dart').readAsStringSync();
      final e2eeService = File('lib/data/services/e2ee_service.dart').readAsStringSync();

      expect(File('lib/features/chat/widgets/chat_e2ee_restore_sheet.dart').existsSync(), isFalse);
      expect(pinScreen, isNot(contains('_showE2eeRestoreDialog')));
      expect(authProvider, isNot(contains('e2ee.backupWithPin(')));
      expect(e2eeService, contains(".select('id, last_security_event, e2ee_key_backup')"));
      expect(e2eeService, contains('.maybeSingle()'));
    });

    test(
      'T-4 (b): update PASSWORD_CHANGED 0-baris atau nilai tak cocok menolak dengan StateError (bukan ditelan)',
      () async {
        await expectLater(
          NewPasswordScreen.persistVerifiedPasswordChangedMarker(
            userId: uid,
            eventMarker: 'PASSWORD_CHANGED:1001',
            patchFn: (_, _) async => null,
          ),
          throwsStateError,
        );

        await expectLater(
          NewPasswordScreen.persistVerifiedPasswordChangedMarker(
            userId: uid,
            eventMarker: 'PASSWORD_CHANGED:1002',
            patchFn: (_, _) async => {'last_security_event': 'STALE'},
          ),
          throwsStateError,
        );

        await NewPasswordScreen.persistVerifiedPasswordChangedMarker(
          userId: uid,
          eventMarker: 'PASSWORD_CHANGED:1003',
          patchFn: (_, m) async => {'last_security_event': m},
        );
      },
    );

    test(
      'T-4 (c)(d): last-seen hanya dipersist sesudah alert tampil & race startup<->realtime memicu tepat 1 alert',
      () async {
        // (c) Jika alert gagal tampil sebelum selesai, last-seen TIDAK boleh dipersist
        var failFirst = true;
        var e2eeAlertCount = 0;
        var listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async {},
          triggerE2eeResetAlertOverride: (_) async {
            if (failFirst) {
              throw StateError('Overlay gagal');
            }
            e2eeAlertCount++;
          },
        );

        await expectLater(
          listener.checkPersistedSecurityEventOnStartup(
            userId: uid,
            remoteEvent: 'E2EE_IDENTITY_RESET:retryable-evt',
          ),
          throwsStateError,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('last_seen_security_event_$uid'), isNull);

        // Restart / coba ulang berhasil menampilkan alert tepat sekali dan baru mem-persist last-seen
        failFirst = false;
        await listener.checkPersistedSecurityEventOnStartup(
          userId: uid,
          remoteEvent: 'E2EE_IDENTITY_RESET:retryable-evt',
        );
        expect(e2eeAlertCount, 1);
        expect(
          prefs.getString('last_seen_security_event_$uid'),
          'E2EE_IDENTITY_RESET:retryable-evt',
        );

        // (d) Race startup <-> realtime untuk marker sama memicu tepat 1 alert (tanpa dobel & tanpa nol)
        var pwAlerts = 0;
        final raceListener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            pwAlerts++;
          },
          triggerE2eeResetAlertOverride: (_) async {},
        );

        await Future.wait([
          raceListener.checkPersistedSecurityEventOnStartup(
            userId: uid,
            remoteEvent: 'PASSWORD_CHANGED:race-evt',
          ),
          raceListener.processProfileUpdate(
            oldRecord: {'id': uid, 'last_security_event': 'old'},
            newRecord: {'id': uid, 'last_security_event': 'PASSWORD_CHANGED:race-evt'},
          ),
        ]);
        expect(pwAlerts, 1);

        // T-4 celah lanjutan: realtime pasca-restart atas marker lastSeen atau lokal => 0 alert
        var postRestartRealtimeAlerts = 0;
        final restartedListener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async {
            postRestartRealtimeAlerts++;
          },
          triggerE2eeResetAlertOverride: (_) async {
            postRestartRealtimeAlerts++;
          },
        );
        await prefs.setString(
          'last_seen_security_event_$uid',
          'PASSWORD_CHANGED:already-seen',
        );
        await prefs.setStringList(
          'local_security_event_markers_$uid',
          ['E2EE_IDENTITY_RESET:local-self'],
        );
        await restartedListener.processProfileUpdate(
          oldRecord: {'id': uid, 'last_security_event': 'old'},
          newRecord: {'id': uid, 'last_security_event': 'PASSWORD_CHANGED:already-seen'},
        );
        await restartedListener.processProfileUpdate(
          oldRecord: {'id': uid, 'last_security_event': 'PASSWORD_CHANGED:already-seen'},
          newRecord: {'id': uid, 'last_security_event': 'E2EE_IDENTITY_RESET:local-self'},
        );
        expect(postRestartRealtimeAlerts, 0);

        // NewPasswordScreen menolak uid kosong (gagal-tutup, bukan menelan)
        expect(
          () => NewPasswordScreen.requirePasswordResetUserId(null),
          throwsStateError,
        );
        expect(
          () => NewPasswordScreen.requirePasswordResetUserId('   '),
          throwsStateError,
        );
        expect(
          NewPasswordScreen.requirePasswordResetUserId('uid-ok'),
          equals('uid-ok'),
        );
      },
    );
  });
}
