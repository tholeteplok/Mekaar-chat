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

  final sql197 = File(
    'supabase/migrations/197_enforce_username_format_and_case_insensitive_lookup.sql',
  ).readAsStringSync();

  bool matchesServerRule(String candidate) {
    return candidate.length >= 6 &&
        candidate.length <= 30 &&
        RegExp(r'^[a-z0-9]+([.-][a-z0-9]+)?$').hasMatch(candidate);
  }

  group('MekaarValidators.username (6-30, a-z/0-9, maks. 1 . atau - di tengah)', () {
    test('menerima matriks username valid sesuai aturan terkunci', () {
      final validCases = <String>[
        'abc123',
        '012345',
        'alex.id',
        'alex-id',
        'ab.cde',
        'abcde1',
        'a' * 30, // 30 karakter berakhir huruf
        '${'a' * 14}.${'b' * 15}', // 30 karakter dengan 1 titik di tengah
        '${'a' * 14}-${'b' * 15}', // 30 karakter dengan 1 tanda hubung di tengah
      ];

      for (final valid in validCases) {
        expect(valid.length, inInclusiveRange(6, 30));
        expect(
          MekaarValidators.username(valid),
          isNull,
          reason: 'Harusnya valid: $valid',
        );
        expect(
          matchesServerRule(valid),
          isTrue,
          reason: 'Pola server juga harus menerima: $valid',
        );
      }
    });

    test('username_kurang_dari_6_karakter_ditolak_klien_dan_server', () {
      for (final tooShort in const ['', 'a', 'ab', 'abc', 'abcde', 'ab-cd', 'a.bcd']) {
        expect(
          MekaarValidators.username(tooShort),
          isNotNull,
          reason: 'Klien harus menolak < 6 karakter: "$tooShort"',
        );
        expect(
          matchesServerRule(tooShort),
          isFalse,
          reason: 'Server harus menolak < 6 karakter: "$tooShort"',
        );
      }
      expect(sql197, contains('length(NEW.username) < 6'));
      expect(sql197, contains('length(p_username) < 6'));
    });

    test('username_pemisah_lebih_dari_satu_ditolak', () {
      for (final multiSep in const [
        'a..bcde',
        'a--bcde',
        'alex.id-x',
        'a.b-c.09',
        'a-.bcde',
        'a.-bcde',
        'ab.cd.ef',
        'ab-cd-ef',
      ]) {
        expect(
          MekaarValidators.username(multiSep),
          equals(MekaarValidators.usernameFormatError),
          reason: 'Harus menolak lebih dari satu pemisah: $multiSep',
        );
        expect(matchesServerRule(multiSep), isFalse, reason: multiSep);
      }
    });

    test('username_tanpa_huruf_angka_ditolak_klien_dan_server', () {
      for (final noAlnum in const [
        '...',
        '---',
        '-.-',
        '......',
        '------',
        '-.-.-.',
      ]) {
        expect(
          MekaarValidators.username(noAlnum),
          isNotNull,
          reason: 'Klien harus menolak tanpa huruf/angka: $noAlnum',
        );
        expect(
          matchesServerRule(noAlnum),
          isFalse,
          reason: 'Server harus menolak tanpa huruf/angka: $noAlnum',
        );
      }
      expect(sql197, contains(r'^[a-z0-9]+([.-][a-z0-9]+)?$'));
    });

    test('username_pemisah_di_pinggir_ditolak', () {
      for (final edgeSep in const [
        '.abcde',
        'abcde.',
        '-abcde',
        'abcde-',
        '.abc123',
        'abc123.',
        '-abc123',
        'abc123-',
      ]) {
        expect(
          MekaarValidators.username(edgeSep),
          equals(MekaarValidators.usernameFormatError),
          reason: 'Harus menolak pemisah di awal/akhir: $edgeSep',
        );
        expect(matchesServerRule(edgeSep), isFalse, reason: edgeSep);
      }
    });

    test('menolak huruf besar, spasi, underscore, tanda baca lain, dan > 30 karakter', () {
      expect(MekaarValidators.username(null), isNotNull);
      expect(MekaarValidators.username('   '), isNotNull);
      expect(MekaarValidators.username('a' * 31), isNotNull);

      expect(MekaarValidators.username('Budi01'), contains('huruf kecil'));
      expect(MekaarValidators.username('budiA1'), contains('huruf kecil'));

      for (final spaced in const ['budi 01', ' budi01', 'budi01 ', 'budi\t01']) {
        expect(
          MekaarValidators.username(spaced),
          contains('spasi'),
          reason: 'Harus menolak spasi: "$spaced"',
        );
      }

      for (final invalid in const [
        'alex_id',
        'budi@123',
        '@budi01',
        'budi!01',
        'budi/01',
        'budi+01',
        'budi,01',
        'budi#01',
        'budi*01',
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
    test('legacy_underscore_huruf_besar_dan_pendek_tetap_bisa_dicari', () {
      expect(MekaarValidators.normalizeUsernameQuery('  @Budi.01  '), 'budi.01');
      expect(MekaarValidators.normalizeUsernameQuery('Alex-ID'), 'alex-id');
      expect(MekaarValidators.normalizeUsernameQuery('@ABC'), 'abc');

      for (final legacy in const [
        'abc',
        'ABC',
        'ab_c',
        'alex_id',
        '@Alex_ID',
        '.abcde',
        'abcde.',
        'a..bcde',
        'alex.id-x',
        'a.b-c.09',
      ]) {
        expect(
          MekaarValidators.usernameLookup(legacy),
          isNull,
          reason: 'Akun legacy harus tetap bisa dicari/login: $legacy',
        );
        expect(
          MekaarValidators.emailOrUsername(legacy),
          isNull,
          reason: 'emailOrUsername harus tetap menerima akun legacy: $legacy',
        );
      }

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
    testWidgets('LoginScreen Daftar menolak < 6, huruf besar, spasi, underscore, pemisah pinggir, dan > 1 pemisah', (tester) async {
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

      // 1. Kurang dari 6 karakter
      await tester.enterText(fields.at(0), 'abcde');
      await tester.ensureVisible(submitBtn);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.text('Username minimal 6 karakter'), findsOneWidget);
      expect(notifier.registerCalls, 0);

      // 2. Huruf besar ditolak
      await tester.enterText(fields.at(0), 'Budi.01');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(
        find.text('Username harus menggunakan huruf kecil (a-z)'),
        findsOneWidget,
      );
      expect(notifier.registerCalls, 0);

      // 3. Spasi ditolak
      await tester.enterText(fields.at(0), 'budi 01');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.text('Username tidak boleh mengandung spasi'), findsOneWidget);
      expect(notifier.registerCalls, 0);

      // 4. Underscore ditolak
      await tester.enterText(fields.at(0), 'budi_01');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.text(MekaarValidators.usernameFormatError), findsWidgets);
      expect(notifier.registerCalls, 0);

      // 5. Lebih dari satu pemisah ditolak
      await tester.enterText(fields.at(0), 'alex.id-x');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.text(MekaarValidators.usernameFormatError), findsWidgets);
      expect(notifier.registerCalls, 0);

      // 6. Pemisah di pinggir ditolak
      await tester.enterText(fields.at(0), '.abcde');
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(find.text(MekaarValidators.usernameFormatError), findsWidgets);
      expect(notifier.registerCalls, 0);
    });

    testWidgets('SetUsernameScreen menolak aturan terlarang dan mengecek username valid', (tester) async {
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

      await tester.enterText(field, 'abcde');
      await tester.pump();
      expect(find.text('Username minimal 6 karakter'), findsOneWidget);

      await tester.enterText(field, 'Alex.id');
      await tester.pump();
      expect(
        find.text('Username harus menggunakan huruf kecil (a-z)'),
        findsOneWidget,
      );

      await tester.enterText(field, 'alex_id');
      await tester.pump();
      expect(find.text(MekaarValidators.usernameFormatError), findsWidgets);

      await tester.enterText(field, 'alex.id-x');
      await tester.pump();
      expect(find.text(MekaarValidators.usernameFormatError), findsWidgets);

      await tester.enterText(field, 'alex id');
      await tester.pump();
      expect(find.text('Username tidak boleh mengandung spasi'), findsOneWidget);
      expect(repo.checkedUsernames, isEmpty);

      await tester.enterText(field, 'alex.id01');
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(repo.checkedUsernames, ['alex.id01']);
      expect(find.text('✓ Username tersedia!'), findsOneWidget);
    });
  });

  group('Kontrak SQL Migrasi 197 (aturan ketat & fallback OAuth anti-tabrakan)', () {
    test('migrasi 197 menegakkan regex pemisah-maksimal-satu 6-30, guard legacy, dan fallback anti-tabrakan', () {
      expect(sql197, contains('BEGIN;'));
      expect(sql197, contains('COMMIT;'));
      expect(sql197, contains('SET search_path = public, pg_temp'));
      expect(sql197.contains('current_user'), isFalse);

      // Tidak ada sisa pola lama 3-30 / {1,28}
      expect(sql197.contains(r'^[a-z0-9.-]{3,30}$'), isFalse);
      expect(sql197.contains('3-30'), isFalse);
      expect(sql197.contains('3–30'), isFalse);
      expect(sql197.contains('{1,28}'), isFalse);

      // guard_username_format
      final guardStart = sql197.indexOf('CREATE OR REPLACE FUNCTION public.guard_username_format()');
      final guardEnd = sql197.indexOf('CREATE TRIGGER trg_guard_username_format', guardStart);
      final guardSql = sql197.substring(guardStart, guardEnd);
      expect(guardSql, contains('NEW.username IS NOT DISTINCT FROM OLD.username'));
      expect(guardSql, contains('length(NEW.username) < 6'));
      expect(guardSql, contains('length(NEW.username) > 30'));
      expect(guardSql, contains(r'^[a-z0-9]+([.-][a-z0-9]+)?$'));
      expect(guardSql, contains('karakter'));
      expect(guardSql, contains('huruf kecil'));

      // Indeks unik case-insensitive & search_public_profiles
      expect(sql197, contains('idx_profiles_username_lower_unique'));
      expect(sql197, contains('ON public.profiles (lower(username))'));
      expect(sql197, contains('CREATE OR REPLACE FUNCTION public.search_public_profiles'));
      expect(sql197, contains('WHERE lower(p.username) = v_clean'));

      // is_username_available
      final availStart = sql197.indexOf('CREATE OR REPLACE FUNCTION public.is_username_available(');
      final availEnd = sql197.indexOf('GRANT EXECUTE ON FUNCTION public.is_username_available', availStart);
      final availSql = sql197.substring(availStart, availEnd);
      expect(availSql, contains('length(p_username) < 6'));
      expect(availSql, contains('length(p_username) > 30'));
      expect(availSql, contains(r'^[a-z0-9]+([.-][a-z0-9]+)?$'));
      expect(availSql, contains('deleted_username_tombstones'));

      // handle_new_user fallback anti-gagal & anti-tabrakan
      final handleStart = sql197.indexOf('CREATE OR REPLACE FUNCTION public.handle_new_user()');
      final handleEnd = sql197.indexOf('CREATE TRIGGER on_auth_user_created', handleStart);
      final handleSql = sql197.substring(handleStart, handleEnd);
      expect(handleSql, contains("^[.-]+|[.-]+\$"));
      expect(handleSql, contains("regexp_match(v_raw, '^([a-z0-9]+[.-])(.*)')"));
      expect(handleSql, contains("regexp_replace(v_first_sep[2], '[.-]', '', 'g')"));
      expect(handleSql, contains('length(v_raw) < 6'));
      expect(handleSql, contains("v_id_base := 'u' || substr(replace(NEW.id::text, '-', ''), 1, 8)"));
      expect(handleSql, contains('FOR v_attempt IN 0..9 LOOP'));
      expect(handleSql, contains('deleted_username_tombstones'));
      expect(handleSql, contains('EXCEPTION WHEN unique_violation THEN'));
      expect(handleSql, contains('ON CONFLICT (id) DO UPDATE'));
    });

    test('tidak ada sisa pola 3-30 atau {1,28} pada validator klien dan auth_provider', () {
      for (final path in const [
        'lib/core/utils/validators.dart',
        'lib/features/auth/providers/auth_provider.dart',
        'lib/features/auth/screens/login_screen.dart',
        'lib/features/auth/screens/set_username_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src.contains(r'^[a-z0-9.-]{3,30}$'), isFalse, reason: path);
        expect(src.contains('3-30'), isFalse, reason: path);
        expect(src.contains('3–30'), isFalse, reason: path);
        expect(src.contains('{1,28}'), isFalse, reason: path);
      }
    });
  });
}
