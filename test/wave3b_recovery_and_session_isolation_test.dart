import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  final String? _uid;

  _FakeSupabaseService({String? uid}) : _uid = uid;

  @override
  String? get currentUserId => _uid;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Gelombang 3B — Kontrak SQL, Konfigurasi Deep Link & Auth', () {
    test('PM-08/PM-11: Kontrak SQL Migration 146 lengkap', () {
      final sql = File(
        'supabase/migrations/146_recovery_security_events_and_grants.sql',
      ).readAsStringSync();

      expect(sql, contains('ADD COLUMN IF NOT EXISTS last_security_event TEXT'));
      expect(
        sql,
        matches(
          RegExp(
            r'GRANT UPDATE\s*\(\s*has_pin,\s*last_security_event\s*\)\s*ON public\.profiles TO authenticated',
          ),
        ),
      );
      expect(
        sql,
        contains('CREATE OR REPLACE FUNCTION public.sync_profile_email_on_auth_update()'),
      );
      expect(
        sql,
        contains('AFTER UPDATE OF email ON auth.users'),
      );
    });

    test('PM-04/PM-07: supabase/config.toml & Info.plist mendukung deep link reset-password & throttle', () {
      final configToml = File('supabase/config.toml').readAsStringSync();
      expect(configToml, contains('mekaarchat://reset-password'));
      expect(configToml, contains('max_frequency = "60s"'));
      expect(configToml, contains('otp_expiry = 900'));

      final infoPlist = File('ios/Runner/Info.plist').readAsStringSync();
      expect(infoPlist, contains('<key>CFBundleURLTypes</key>'));
      expect(infoPlist, contains('<string>mekaarchat</string>'));
    });

    test('PM-04/PM-10: DeepLinkService antrean pending recovery, deduplikasi, & log tersanitasi', () {
      // Pending flag bersifat consume-once
      DeepLinkService.markPendingPasswordRecovery();
      expect(DeepLinkService.consumePendingPasswordRecovery(), isTrue);
      expect(DeepLinkService.consumePendingPasswordRecovery(), isFalse);

      // Deduplikasi URI dalam jendela < 3 detik
      final t0 = DateTime.utc(2026, 12, 10, 14, 0, 0);
      expect(
        DeepLinkService.isDuplicateUriForTest('mekaarchat://reset-password?code=abc', t0),
        isFalse,
      );
      expect(
        DeepLinkService.isDuplicateUriForTest(
          'mekaarchat://reset-password?code=abc',
          t0.add(const Duration(seconds: 2)),
        ),
        isTrue,
      );
      expect(
        DeepLinkService.isDuplicateUriForTest(
          'mekaarchat://reset-password?code=abc',
          t0.add(const Duration(seconds: 4)),
        ),
        isFalse,
      );

      // PM-10: Tidak boleh mencetak URI mentah ke log
      final deepLinkSrc = File('lib/data/services/deep_link_service.dart').readAsStringSync();
      expect(deepLinkSrc, isNot(contains(r'DeepLink: $uri')));
      expect(deepLinkSrc, isNot(contains(r'URI diterima: $uri')));
      expect(deepLinkSrc, contains('scheme=\${uri.scheme}'));

      // PM-04: main.dart mendaftarkan listener onAuthStateChange sebelum DeepLinkService.initialize()
      final mainSrc = File('lib/main.dart').readAsStringSync();
      final listenerIdx = mainSrc.indexOf('onAuthStateChange.listen');
      final initIdx = mainSrc.indexOf('await DeepLinkService.initialize()');
      expect(listenerIdx, greaterThan(-1));
      expect(initIdx, greaterThan(-1));
      expect(listenerIdx, lessThan(initIdx));
      expect(mainSrc, contains('markPendingPasswordRecovery'));

      final splashSrc = File('lib/features/auth/screens/splash_screen.dart').readAsStringSync();
      expect(splashSrc, contains('consumePendingPasswordRecovery'));
    });

    test('PM-06/PM-07/PM-08: Kontrak forgot_password, new_password, & auth_repository', () {
      final forgotSrc = File(
        'lib/features/auth/screens/forgot_password_screen.dart',
      ).readAsStringSync();
      expect(forgotSrc, contains('_resendCooldownSeconds'));
      expect(forgotSrc, contains('FilteringTextInputFormatter.digitsOnly'));
      expect(forgotSrc, contains('LengthLimitingTextInputFormatter(6)'));
      expect(forgotSrc, contains('otp.length != 6'));
      expect(forgotSrc, contains('ref.read(authProvider).error'));

      final newPwdSrc = File(
        'lib/features/auth/screens/new_password_screen.dart',
      ).readAsStringSync();
      expect(newPwdSrc, contains("last_security_event"));
      expect(newPwdSrc, contains('PASSWORD_CHANGED'));
      expect(newPwdSrc, contains('SignOutScope.global'));

      final resetEfSrc = File(
        'supabase/functions/request-password-reset/index.ts',
      ).readAsStringSync();
      expect(resetEfSrc, contains('last_security_event'));
      expect(resetEfSrc, contains('PASSWORD_CHANGED'));
      expect(resetEfSrc, contains('"global"'));

      final pinScreenSrc = File('lib/features/auth/screens/pin_screen.dart').readAsStringSync();
      expect(pinScreenSrc, contains('showTypedConfirmation'));
      expect(pinScreenSrc, contains("requiredPhrase: 'RESET ENKRIPSI'"));
    });
  });

  group('Gelombang 3B — Widget Dialog Ketik Ulang (PM-05)', () {
    testWidgets('PM-05: Tombol Reset nonaktif sampai pengguna mengetik RESET ENKRIPSI persis', (
      tester,
    ) async {
      bool? result;

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await MekaarDialog.showTypedConfirmation(
                    context: context,
                    title: 'Reset Identitas Enkripsi?',
                    message: 'Ketik RESET ENKRIPSI untuk melanjutkan.',
                    requiredPhrase: 'RESET ENKRIPSI',
                    confirmLabel: 'Reset Enkripsi',
                  );
                },
                child: const Text('Buka Dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Dialog'));
      await tester.pumpAndSettle();

      expect(find.text('Reset Identitas Enkripsi?'), findsOneWidget);

      // Awalnya kosong -> tombol konfirmasi nonaktif
      FilledButton confirmButton() => tester.widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Reset Enkripsi'),
          );
      expect(confirmButton().onPressed, isNull);

      // Ketik frase salah -> tetap nonaktif
      await tester.enterText(find.byType(TextField), 'reset');
      await tester.pump();
      expect(confirmButton().onPressed, isNull);

      // Ketik RESET ENKRIPSI -> tombol aktif dan mengembalikan true saat diklik
      await tester.enterText(find.byType(TextField), 'RESET ENKRIPSI');
      await tester.pump();
      expect(confirmButton().onPressed, isNotNull);

      await tester.tap(find.widgetWithText(FilledButton, 'Reset Enkripsi'));
      await tester.pumpAndSettle();

      expect(result, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('Gelombang 3B — Isolasi State PIN & Sesi Antar Akun (PM-09)', () {
    test('PM-09: setPIN terscope per userId dan clearStaleLocalStateIfUserChanged membersihkan sisa akun sebelumnya', () async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});

      final repoA = AuthRepository(_FakeSupabaseService(uid: 'user_alpha'));
      await repoA.clearStaleLocalStateIfUserChanged('user_alpha');
      await repoA.setPIN('135790');
      await repoA.saveUnlockMode('decoy');

      // Hash tersimpan di key scoped milik user_alpha, bukan unscoped saja
      final scopedHashA = await MekaarSecureStorage.instance.read(key: 'pin_hash_user_alpha');
      expect(scopedHashA, isNotNull);
      expect(scopedHashA, contains(':'));
      expect(await repoA.isPINSet(), isTrue);
      expect(await repoA.validatePIN('135790'), isTrue);
      expect(await repoA.getUnlockMode(), equals('decoy'));

      // Akun B login di perangkat yang sama -> clearStaleLocalStateIfUserChanged dipanggil
      final repoB = AuthRepository(_FakeSupabaseService(uid: 'user_beta'));
      await repoB.clearStaleLocalStateIfUserChanged('user_beta');

      // Akun B tidak mewarisi PIN maupun mode duress milik Akun A
      expect(await repoB.isPINSet(), isFalse);
      expect(await repoB.validatePIN('135790'), isFalse);
      expect(await repoB.getUnlockMode(), equals('master'));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_local_auth_user_id'), equals('user_beta'));
      expect(prefs.getBool('has_pin_set'), isNull);
    });
  });
}
