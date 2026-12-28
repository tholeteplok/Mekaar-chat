import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/validators.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/login_screen.dart';
import 'package:mekaar_chat/features/auth/screens/set_username_screen.dart';

class _StubAuthRepository extends Fake implements AuthRepository {
  final List<String> checkedUsernames = [];
  bool availableResult = true;

  @override
  Future<bool> isUsernameAvailable(String username) async {
    checkedUsernames.add(username);
    return availableResult;
  }
}

class _StubAuthNotifier extends AuthNotifier {
  int registerCalls = 0;

  _StubAuthNotifier(super.repo) {
    state = AuthState(isLoading: false, isPinSet: false);
  }

  @override
  Future<bool> register(String email, String password, String username) async {
    registerCalls++;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MekaarValidators.username (hanya a-z, 0-9, -, .)', () {
    test('menerima huruf kecil, angka, titik, dan tanda hubung (3-30 karakter)', () {
      for (final valid in const [
        'abc',
        'budi01',
        'alex.id',
        'alex-id',
        'a.b-c.09',
        '0123456789',
        'a12345678901234567890123456789', // 30 karakter
      ]) {
        expect(
          MekaarValidators.username(valid),
          isNull,
          reason: 'Harusnya valid: $valid',
        );
      }
    });

    test('menolak huruf besar, spasi, underscore, tanda baca lain, dan panjang tidak sesuai', () {
      expect(MekaarValidators.username(null), isNotNull);
      expect(MekaarValidators.username(''), isNotNull);
      expect(MekaarValidators.username('   '), isNotNull);
      expect(MekaarValidators.username('ab'), isNotNull);
      expect(MekaarValidators.username('a' * 31), isNotNull);

      // Huruf besar
      expect(
        MekaarValidators.username('Budi01'),
        contains('huruf kecil'),
      );
      expect(
        MekaarValidators.username('budiA'),
        contains('huruf kecil'),
      );

      // Spasi di awal, tengah, akhir
      for (final spaced in const ['budi 01', ' budi', 'budi ', 'budi\t01']) {
        expect(
          MekaarValidators.username(spaced),
          contains('spasi'),
          reason: 'Harus menolak spasi: "$spaced"',
        );
      }

      // Tanda baca terlarang (termasuk underscore _)
      for (final invalid in const [
        'alex_id',
        'budi@123',
        '@budi',
        'budi!',
        'budi/01',
        'budi+01',
        'budi,01',
        'budi#01',
        'budi*',
      ]) {
        expect(
          MekaarValidators.username(invalid),
          isNotNull,
          reason: 'Harus menolak karakter tidak diizinkan: $invalid',
        );
      }
    });
  });

  group('MekaarValidators.normalizeUsernameQuery & usernameLookup & emailOrUsername', () {
    test('menormalisasi prefiks @ dan huruf besar/kecil saat pencarian', () {
      expect(MekaarValidators.normalizeUsernameQuery('  @Budi.01  '), 'budi.01');
      expect(MekaarValidators.normalizeUsernameQuery('Alex-ID'), 'alex-id');
      expect(MekaarValidators.usernameLookup('@Budi.01'), isNull);
      expect(MekaarValidators.usernameLookup('alex-01'), isNull);
      // Akun legacy dengan underscore tetap bisa dicari/login.
      expect(MekaarValidators.usernameLookup('alex_legacy'), isNull);
      expect(MekaarValidators.usernameLookup('budi 01'), isNotNull);
      expect(MekaarValidators.usernameLookup('budi!01'), isNotNull);
    });

    test('emailOrUsername membedakan email asli dan @handle', () {
      expect(MekaarValidators.emailOrUsername('user@example.com'), isNull);
      expect(MekaarValidators.emailOrUsername('@budi.01'), isNull);
      expect(MekaarValidators.emailOrUsername('budi-01'), isNull);
      expect(MekaarValidators.emailOrUsername('budi 01'), isNotNull);
      expect(MekaarValidators.emailOrUsername('budi@'), isNotNull);
    });
  });

  group('Widget validation: LoginScreen & SetUsernameScreen', () {
    testWidgets('LoginScreen Daftar menolak huruf besar, spasi, dan underscore', (tester) async {
      final repo = _StubAuthRepository();
      final notifier = _StubAuthNotifier(repo);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(repo),
            authProvider.overrideWith((ref) => notifier),
          ],
          child: const MaterialApp(home: LoginScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Daftar'));
      await tester.tap(find.text('Daftar'));
      await tester.pumpAndSettle();

      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(1), 'uji@example.test');
      await tester.enterText(fields.at(2), 'rahasia123');

      final submitBtn = find.byType(ElevatedButton).first;

      // 1. Huruf besar ditolak
      await tester.enterText(fields.at(0), 'Budi.01');
      await tester.ensureVisible(submitBtn);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('huruf kecil'), findsOneWidget);
      expect(notifier.registerCalls, 0);

      // 2. Spasi ditolak
      await tester.enterText(fields.at(0), 'budi 01');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('spasi'), findsOneWidget);
      expect(notifier.registerCalls, 0);

      // 3. Underscore ditolak
      await tester.enterText(fields.at(0), 'budi_01');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(
        find.text(MekaarValidators.usernameFormatError),
        findsOneWidget,
      );
      expect(notifier.registerCalls, 0);
    });

    testWidgets('SetUsernameScreen menolak huruf besar/underscore dan mengecek username valid', (tester) async {
      final repo = _StubAuthRepository();
      final notifier = _StubAuthNotifier(repo);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(repo),
            authProvider.overrideWith((ref) => notifier),
          ],
          child: const MaterialApp(home: SetUsernameScreen()),
        ),
      );
      await tester.pumpAndSettle();

      final field = find.byType(TextField);

      await tester.enterText(field, 'Alex.id');
      await tester.pump();
      expect(find.textContaining('huruf kecil'), findsOneWidget);

      await tester.enterText(field, 'alex_id');
      await tester.pump();
      expect(find.text(MekaarValidators.usernameFormatError), findsOneWidget);

      await tester.enterText(field, 'alex id');
      await tester.pump();
      expect(find.textContaining('spasi'), findsOneWidget);
      expect(repo.checkedUsernames, isEmpty);

      await tester.enterText(field, 'alex.id-01');
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(repo.checkedUsernames, ['alex.id-01']);
      expect(find.text('✓ Username tersedia!'), findsOneWidget);
    });
  });

  group('Kontrak SQL Migrasi 197 (aturan username)', () {
    test('migrasi 197 menegakkan regex a-z0-9.-, indeks unik lower(username), dan lookup case-insensitive', () {
      final sql = File(
        'supabase/migrations/197_enforce_username_format_and_case_insensitive_lookup.sql',
      ).readAsStringSync();

      expect(sql, contains('BEGIN;'));
      expect(sql, contains('COMMIT;'));
      expect(sql, contains('SET search_path = public, pg_temp'));
      expect(sql.contains('current_user'), isFalse);
      expect(sql, contains("^[a-z0-9.-]{3,30}\$"));
      expect(sql, contains('trg_guard_username_format'));
      expect(sql, contains('idx_profiles_username_lower_unique'));
      expect(sql, contains('ON public.profiles (lower(username))'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.is_username_available'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.search_public_profiles'));
      expect(sql, contains('WHERE lower(p.username) = v_clean'));
    });
  });
}
