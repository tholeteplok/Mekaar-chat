import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';

class _RecordingAuthRepository extends Fake implements AuthRepository {
  bool deleteCalled = false;

  @override
  Future<Map<String, dynamic>> getPinLockout() async => {
        'attempts': 0,
        'lockedUntil': null,
      };

  @override
  Future<String> getUnlockMode() async => 'master';

  @override
  Future<bool> isPINSet() async => true;

  @override
  Future<void> deleteAccount({required String password}) async {
    deleteCalled = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HA-02: blokir PIN decoy pada jalur hapus akun', () {
    test(
      'AuthNotifier.deleteAccount melempar exception saat unlockMode decoy dan tidak memanggil repository',
      () async {
        final repoDecoy = _RecordingAuthRepository();
        final notifierDecoy = AuthNotifier(repoDecoy);
        await notifierDecoy.initializationComplete;
        notifierDecoy.state = AuthState(
          isLoading: false,
          unlockMode: AuthUnlockMode.decoy,
        );

        await expectLater(
          notifierDecoy.deleteAccount(password: 'Pass123!'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'Hapus akun hanya dari sesi master',
            ),
          ),
        );
        expect(repoDecoy.deleteCalled, isFalse);
        notifierDecoy.dispose();
      },
    );

    test(
      'profile_screen memaksa allowDuress false, allowDecoy false, & bindToActiveSession true saat verifikasi hapus akun',
      () {
        final dart = File(
          'lib/features/settings/screens/profile_screen.dart',
        ).readAsStringSync();

        final verifyStart = dart.indexOf('MekaarPinVerificationSheet.verify(');
        expect(verifyStart, greaterThan(0));
        final deleteIdx = dart.indexOf('deleteAccount(password:', verifyStart);
        expect(deleteIdx, greaterThan(verifyStart));
        final block = dart.substring(verifyStart, deleteIdx);

        expect(block, contains('allowDuress: false'));
        expect(block, contains('allowDecoy: false'));
        expect(block, contains('bindToActiveSession: true'));
        expect(block, contains('AccountReauthGate.verify('));
      },
    );
  });

  group('AP-01, AP-09, AP-10: legal hold, purge grant, & suspension_reason', () {
    test(
      'migrasi 143 memasang guard UPDATE messages, DELETE chat-media, orphan guard, & REVOKE oracle/purge',
      () {
        final sql = File(
          'supabase/migrations/143_harden_legal_hold_and_recovery_grants.sql',
        ).readAsStringSync();

        // AP-01 messages BEFORE UPDATE trigger tanpa bypass current_user = postgres
        expect(
          sql,
          contains('CREATE OR REPLACE FUNCTION public.guard_messages_legal_hold_update()'),
        );
        expect(sql, isNot(contains("current_user = 'postgres'")));
        expect(sql, contains('LEGAL_HOLD_BLOCKED'));
        expect(sql, contains('BEFORE UPDATE ON public.messages'));

        // AP-01 storage.objects DELETE policy
        expect(
          sql,
          contains('CREATE POLICY "Allow owner to delete their chat-media" ON storage.objects'),
        );
        expect(sql, contains('FOR DELETE TO authenticated'));
        expect(sql, contains('p.legal_hold_active = true'));

        // AP-09 orphan guard o.owner & REVOKE purge_expired_messages
        expect(sql, contains('WHERE p.id = o.owner AND p.legal_hold_active = true'));
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.purge_expired_messages() FROM PUBLIC, anon, authenticated',
          ),
        );

        // PM-01 REVOKE resolve_login_email
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.resolve_login_email(text) FROM PUBLIC, anon, authenticated',
          ),
        );
      },
    );

    test(
      'AP-10: login-with-username memilih kolom suspension_reason (bukan suspended_reason)',
      () {
        final ts = File(
          'supabase/functions/login-with-username/index.ts',
        ).readAsStringSync();

        expect(ts, contains('suspension_reason'));
        expect(ts, isNot(contains('suspended_reason')));
      },
    );
  });

  group('PM-01 & PM-02: tutup oracle email reset, wajib OTP, & signOut sesi pemulihan', () {
    test(
      'request-password-reset Edge Function tidak pakai komentar # dan mengembalikan respons generik tanpa email',
      () {
        final ts = File(
          'supabase/functions/request-password-reset/index.ts',
        ).readAsStringSync();

        expect(RegExp(r'^#(?!\!)', multiLine: true).hasMatch(ts), isFalse);
        expect(ts, contains('function escapeIlikePattern('));
        expect(ts, contains('redirectTo: "mekaarchat://reset-password"'));
        expect(ts, contains('status: 429'));
        expect(ts, isNot(contains('email: profile.email')));
        expect(ts, isNot(contains('email: targetEmail')));
      },
    );

    test(
      'auth_repository & new_password_screen memaksa verifyOTP tanpa cek session == null serta signOut pasca-reset',
      () {
        final repo = File(
          'lib/data/repositories/auth_repository.dart',
        ).readAsStringSync();
        final newPwd = File(
          'lib/features/auth/screens/new_password_screen.dart',
        ).readAsStringSync();

        final sendIdx = repo.indexOf('Future<void> sendPasswordResetEmail(');
        final otpIdx = repo.indexOf('Future<void> resetPasswordWithOtp(', sendIdx);
        final signUpIdx = repo.indexOf('Future<User?> signUpWithEmail(', otpIdx);
        final sendBody = repo.substring(sendIdx, otpIdx);
        final otpBody = repo.substring(otpIdx, signUpIdx);

        expect(sendBody, contains("'request-password-reset'"));
        expect(sendBody, isNot(contains('resolveEmailFromUsername')));
        expect(otpBody, isNot(contains('if (session == null)')));
        expect(otpBody, contains("'request-password-reset'"));
        expect(otpBody, contains("'action': 'verify'"));
        expect(otpBody, isNot(contains('verifyOTP(')));

        final loginIdx = repo.indexOf('Future<User?> signInWithUsernameOrEmail(');
        final updateUserIdx = repo.indexOf('Future<Profile> updateUsername(', loginIdx);
        final loginBody = repo.substring(loginIdx, updateUserIdx);
        expect(loginBody, isNot(contains('resolveEmailFromUsername')));

        expect(newPwd, contains('auth.signOut()'));
      },
    );
  });
}
