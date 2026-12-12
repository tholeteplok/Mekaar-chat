import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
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

  group('Gelombang 3A — Migration 145 & Admin Portal Security Contracts', () {
    test('AP-02/04/05/07: Kontrak SQL Migration 145 lengkap & aman', () {
      final sql = File(
        'supabase/migrations/145_admin_portal_rpcs_suspension_and_insert_guard.sql',
      ).readAsStringSync();

      // Helper admin aktif (tidak tersuspensi)
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.is_active_admin(p_uid UUID)'));
      expect(sql, contains('is_admin = true'));
      expect(sql, contains('COALESCE(is_suspended, false) = false'));

      // AP-02: RPC baca aman (tidak mengekspos e2ee_key_backup / two_fa_secret / pin_hash)
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_get_dashboard_metrics()'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_list_users('));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_list_reports('));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_list_audit_logs('));
      expect(sql, isNot(contains('e2ee_key_backup')));
      expect(sql, isNot(contains('two_fa_secret')));
      expect(sql, isNot(contains('pin_hash')));

      // AP-04: Pencabutan sesi Auth target saat suspend & blokir self-suspend
      expect(sql, contains('DELETE FROM auth.sessions WHERE user_id = p_target_user_id'));
      expect(sql, contains('SET banned_until ='));
      expect(sql, contains('IF v_admin_id = p_target_user_id'));

      // AP-05: Unsuspend, Audit status laporan, IP audit, dan drop policy update bebas
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_unsuspend_user('));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.admin_set_report_status('));
      expect(sql, contains("'UPDATE_REPORT_STATUS'"));
      expect(sql, contains('p_ip_address'));
      expect(sql, contains('DROP POLICY IF EXISTS user_reports_admin_update ON public.user_reports'));

      // AP-07: Trigger guard kolom istimewa pada BEFORE INSERT OR UPDATE
      expect(sql, contains("IF TG_OP = 'INSERT' THEN"));
      expect(sql, contains('BEFORE INSERT OR UPDATE ON public.profiles'));
    });

    test('AP-03/02/04/05: admin_portal bebas cookie cache unsigned, cek is_suspended, & pakai RPC aman', () {
      final middleware = File('admin_portal/middleware.ts').readAsStringSync();
      expect(middleware, isNot(contains('cachedAdmin')));
      expect(middleware, contains('response.cookies.delete("mekaar_admin_cached")'));
      expect(middleware, contains('select("is_admin, is_suspended")'));
      expect(middleware, contains('is_suspended !== true'));

      final loginPage = File('admin_portal/app/(auth)/login/page.tsx').readAsStringSync();
      expect(loginPage, contains('is_admin, is_suspended'));

      final overview = File('admin_portal/app/dashboard/page.tsx').readAsStringSync();
      expect(overview, contains('rpc("admin_get_dashboard_metrics")'));

      final usersPage = File('admin_portal/app/dashboard/users/page.tsx').readAsStringSync();
      expect(usersPage, contains('rpc("admin_list_users"'));
      expect(usersPage, contains('/api/admin/unsuspend'));

      final reportsPage = File('admin_portal/app/dashboard/reports/page.tsx').readAsStringSync();
      expect(reportsPage, contains('rpc("admin_list_reports"'));
      expect(reportsPage, contains('/api/admin/report-status'));
      expect(reportsPage, isNot(contains('.update({ status')));

      final auditPage = File('admin_portal/app/dashboard/audit-logs/page.tsx').readAsStringSync();
      expect(auditPage, contains('rpc("admin_list_audit_logs"'));
      expect(auditPage, contains('UPDATE_REPORT_STATUS'));

      for (final apiPath in [
        'admin_portal/app/api/admin/suspend/route.ts',
        'admin_portal/app/api/admin/legal-hold/route.ts',
        'admin_portal/app/api/admin/unsuspend/route.ts',
        'admin_portal/app/api/admin/report-status/route.ts',
      ]) {
        final route = File(apiPath).readAsStringSync();
        expect(route, contains('is_suspended'), reason: '$apiPath wajib cek is_suspended');
        expect(route, contains('p_ip_address'), reason: '$apiPath wajib catat p_ip_address');
      }
    });
  });

  group('Gelombang 3A — Klien Flutter (AP-04, AP-08, PM-03)', () {
    test('PM-03: Status 2FA terisolasi per userId dan dibersihkan saat clear', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final repoA = AuthRepository(_FakeSupabaseService(uid: 'user_a'));
      final repoB = AuthRepository(_FakeSupabaseService(uid: 'user_b'));

      await repoA.save2faVerified(true);
      expect(await repoA.is2faVerified(), isTrue);
      expect(
        await repoB.is2faVerified(),
        isFalse,
        reason: 'Flag 2FA user A tidak boleh bocor ke user B (PM-03)',
      );

      await repoA.save2faVerified(false);
      expect(await repoA.is2faVerified(), isFalse);
    });

    test('AP-08: cacheProfile & getProfile tidak menyimpan/memilih legal_hold_case_ref', () async {
      SharedPreferences.setMockInitialValues({});
      final repo = AuthRepository(_FakeSupabaseService(uid: 'user_hold_1'));
      final now = DateTime.utc(2026, 12, 10, 13, 0);

      final profile = Profile(
        id: 'user_hold_1',
        username: 'user_hold',
        email: 'user@example.com',
        pinHash: '',
        createdAt: now,
        updatedAt: now,
        legalHoldActive: true,
        legalHoldCaseRef: 'CASE-SECRET-999',
        twoFaSecret: 'SECRET_TOTP',
        e2eeKeyBackup: 'BACKUP_BLOB',
      );

      await repo.cacheProfile(profile);
      final prefs = await SharedPreferences.getInstance();
      final cachedRaw = prefs.getString('cached_profile_user_hold_1');
      expect(cachedRaw, isNotNull);

      final decoded = jsonDecode(cachedRaw!) as Map<String, dynamic>;
      expect(decoded.containsKey('legal_hold_case_ref'), isFalse);
      expect(decoded.containsKey('two_fa_secret'), isFalse);
      expect(decoded.containsKey('e2ee_key_backup'), isFalse);

      final repoSrc = File('lib/data/repositories/auth_repository.dart').readAsStringSync();
      expect(repoSrc, contains('_safeOwnProfileColumns'));
      final safeColsStart = repoSrc.indexOf('_safeOwnProfileColumns =');
      final safeColsEnd = repoSrc.indexOf(';', safeColsStart);
      final safeColsDef = repoSrc.substring(safeColsStart, safeColsEnd);
      expect(safeColsDef, isNot(contains('legal_hold_case_ref')));
    });

    test('AP-04 & PM-03: Kontrak blokir suspensi login email, splash fresh profile, & realtime suspension', () {
      final repoSrc = File('lib/data/repositories/auth_repository.dart').readAsStringSync();
      expect(repoSrc, contains("select('is_suspended, suspension_reason')"));
      expect(repoSrc, contains("Akun ditangguhkan"));

      final splashSrc = File('lib/features/auth/screens/splash_screen.dart').readAsStringSync();
      expect(splashSrc, matches(RegExp(r'authRepo\s*\.getProfile\(')));
      expect(splashSrc, contains('allowCacheFallback: false'));
      expect(splashSrc, contains('authRepo.is2faVerified'));
      expect(splashSrc, contains('userId: authState.user?.id'));

      final listenerSrc = File(
        'lib/features/auth/providers/password_change_alert_listener.dart',
      ).readAsStringSync();
      expect(listenerSrc, contains("newRow['is_suspended']"));
      expect(listenerSrc, contains('AppRoutes.accountSuspended'));
    });
  });
}
