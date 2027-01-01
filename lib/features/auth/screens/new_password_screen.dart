import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/services/supabase_service.dart';
import '../../chat/providers/call_state_provider.dart';
import '../../sos/utils/sos_teardown_coordinator.dart';
import '../providers/auth_provider.dart';
import '../providers/password_change_alert_listener.dart';

class NewPasswordScreen extends ConsumerStatefulWidget {
  final Future<void> Function(String newPassword)? onUpdatePassword;
  final Future<void> Function()? onSignOut;
  final VoidCallback? onNavigateToLogin;
  final Future<Map<String, dynamic>?> Function(String uid, String eventMarker)?
      onPersistSecurityEvent;

  const NewPasswordScreen({
    super.key,
    this.onUpdatePassword,
    this.onSignOut,
    this.onNavigateToLogin,
    this.onPersistSecurityEvent,
  });

  @visibleForTesting
  static String requirePasswordResetUserId(String? uid) {
    final clean = uid?.trim();
    if (clean == null || clean.isEmpty) {
      throw StateError(
        'UID sesi pemulihan tidak tersedia untuk menulis penanda PASSWORD_CHANGED.',
      );
    }
    return clean;
  }

  /// T-4 (B-3): Pastikan penulisan penanda `PASSWORD_CHANGED` memverifikasi
  /// hasil baris & nilai (menolak 0-baris atau ketidakcocokan alih-alih menelan error).
  static Future<void> persistVerifiedPasswordChangedMarker({
    required String userId,
    required String eventMarker,
    required Future<Map<String, dynamic>?> Function(
      String uid,
      String marker,
    )
        patchFn,
  }) async {
    await PasswordChangeAlertListener.recordLocalSecurityEventPersisted(
      userId,
      eventMarker,
    );
    final row = await patchFn(userId, eventMarker);
    if (row == null || row['last_security_event'] != eventMarker) {
      throw StateError(
        'Penulisan penanda PASSWORD_CHANGED mengembalikan 0 baris atau nilai tidak cocok.',
      );
    }
  }

  @override
  ConsumerState<NewPasswordScreen> createState() => _NewPasswordScreenState();
}

class _NewPasswordScreenState extends ConsumerState<NewPasswordScreen> {
  final _formKey = GlobalKey<FormState>();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();

  bool _obscurePassword = true;
  bool _obscureConfirm = true;
  bool _isLoading = false;

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _performSignOut() async {
    final exitingUserId = SupabaseService.isInitialized
        ? SupabaseService().currentUserId
        : ref.read(authProvider).user?.id;
    await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'new_password_sign_out',
      expectedUserId: exitingUserId,
    );
    if (widget.onSignOut != null) {
      await widget.onSignOut!();
      return;
    }
    try {
      await ref.read(authRepositoryProvider).save2faVerified(false);
    } catch (_) {}
    final client = Supabase.instance.client;
    try {
      await client.auth.signOut(scope: SignOutScope.global);
    } catch (_) {
      await client.auth.signOut();
    }
  }

  void _navigateToLogin() {
    if (widget.onNavigateToLogin != null) {
      widget.onNavigateToLogin!();
      return;
    }
    Navigator.pushNamedAndRemoveUntil(
      context,
      AppRoutes.login,
      (route) => false,
    );
  }

  Future<void> _submit() async {
    if (_isLoading || !_formKey.currentState!.validate()) return;
    final trimmedPassword = _passwordController.text.trim();
    if (trimmedPassword != _confirmController.text.trim()) {
      MekaarSnackbar.error(context, 'Password tidak sama');
      return;
    }

    FocusScope.of(context).unfocus();
    setState(() => _isLoading = true);

    try {
      if (widget.onUpdatePassword != null) {
        await widget.onUpdatePassword!(trimmedPassword);
      } else {
        final client = Supabase.instance.client;
        final uid = NewPasswordScreen.requirePasswordResetUserId(
          client.auth.currentUser?.id,
        );
        await client.auth.updateUser(
          UserAttributes(password: trimmedPassword),
        );

        // PM-08 & B-3 & T-4: Kirim sinyal peristiwa keamanan unik & verifikasi baris+nilai;
        // kegagalan/0-baris/uid kosong tidak boleh ditelan.
        final eventMarker =
            'PASSWORD_CHANGED:${DateTime.now().toUtc().microsecondsSinceEpoch}';
        final patchFn = widget.onPersistSecurityEvent ??
            (String targetUid, String marker) async {
              return await client
                  .from('profiles')
                  .update({'last_security_event': marker})
                  .eq('id', targetUid)
                  .select('last_security_event')
                  .maybeSingle();
            };
        await NewPasswordScreen.persistVerifiedPasswordChangedMarker(
          userId: uid,
          eventMarker: eventMarker,
          patchFn: patchFn,
        );
      }

      await _performSignOut();

      if (!mounted) return;

      HapticService.trigger(MekaarHapticIntent.success);
      MekaarSnackbar.success(context, 'Password berhasil diubah.');

      _navigateToLogin();
    } catch (_) {
      // Sesi pemulihan tetap dipertahankan agar pengguna dapat mencoba lagi
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal mengubah password. Silakan coba lagi.',
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _cancelRecovery() async {
    if (_isLoading) return;
    FocusScope.of(context).unfocus();
    setState(() => _isLoading = true);
    try {
      await _performSignOut();
      if (!mounted) return;
      _navigateToLogin();
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal membatalkan sesi pemulihan. Silakan coba lagi.',
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);
    final textMuted = MekaarColors.textMutedOf(context);
    final surface2Color = MekaarColors.surface2Of(context);
    final cardBorder = MekaarColors.cardBorderOf(context);

    return PopScope(
      canPop: false,
      child: MekaarScaffold(
        flat: true,
        appBar: const CustomAppBar(
          title: 'Password Baru',
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 12),
                  const Icon(
                    SolarIconsBold.keyMinimalistic,
                    color: AppColors.blue,
                    size: 44,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Buat Password Baru',
                    style: MekaarTypography.displayLG.copyWith(
                      color: textPrimary,
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Masukkan password baru Anda untuk mengamankan akun Mekaar.',
                    style: TextStyle(
                      color: textSecondary,
                      fontSize: 14,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 32),
                  TextFormField(
                    controller: _passwordController,
                    obscureText: _obscurePassword,
                    style: TextStyle(color: textPrimary),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: surface2Color,
                      hintText: 'Password Baru',
                      hintStyle: TextStyle(color: textMuted),
                      prefixIcon: Icon(
                        SolarIconsOutline.lock,
                        size: 20,
                        color: textSecondary,
                      ),
                      suffixIcon: IconButton(
                        tooltip: _obscurePassword
                            ? 'Tampilkan kata sandi'
                            : 'Sembunyikan kata sandi',
                        icon: Icon(
                          _obscurePassword
                              ? SolarIconsOutline.eyeClosed
                              : SolarIconsOutline.eye,
                          size: 20,
                          color: textSecondary,
                        ),
                        onPressed: () => setState(
                          () => _obscurePassword = !_obscurePassword,
                        ),
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: BorderSide(color: cardBorder),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: BorderSide(color: cardBorder),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: const BorderSide(
                          color: AppColors.blue,
                          width: 1.5,
                        ),
                      ),
                    ),
                    validator: (v) {
                      final p = v?.trim() ?? '';
                      if (p.length < 6) {
                        return 'Password minimal 6 karakter';
                      }
                      return null;
                    },
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _confirmController,
                    obscureText: _obscureConfirm,
                    style: TextStyle(color: textPrimary),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: surface2Color,
                      hintText: 'Konfirmasi Password Baru',
                      hintStyle: TextStyle(color: textMuted),
                      prefixIcon: Icon(
                        SolarIconsOutline.lockPassword,
                        size: 20,
                        color: textSecondary,
                      ),
                      suffixIcon: IconButton(
                        tooltip: _obscureConfirm
                            ? 'Tampilkan konfirmasi kata sandi'
                            : 'Sembunyikan konfirmasi kata sandi',
                        icon: Icon(
                          _obscureConfirm
                              ? SolarIconsOutline.eyeClosed
                              : SolarIconsOutline.eye,
                          size: 20,
                          color: textSecondary,
                        ),
                        onPressed: () => setState(
                          () => _obscureConfirm = !_obscureConfirm,
                        ),
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: BorderSide(color: cardBorder),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: BorderSide(color: cardBorder),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        borderSide: const BorderSide(
                          color: AppColors.blue,
                          width: 1.5,
                        ),
                      ),
                    ),
                    validator: (v) {
                      if (v != _passwordController.text) {
                        return 'Konfirmasi password tidak cocok';
                      }
                      return null;
                    },
                    onFieldSubmitted: (_) => _submit(),
                  ),
                  const SizedBox(height: 36),
                  SizedBox(
                    width: double.infinity,
                    height: 54,
                    child: ElevatedButton(
                      onPressed: _isLoading ? null : _submit,
                      style: ElevatedButton.styleFrom(
                      ),
                      child: _isLoading
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2.5,
                              ),
                            )
                          : const Text('Simpan Password Baru'),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Center(
                    child: TextButton(
                      onPressed: _isLoading ? null : _cancelRecovery,
                      child: const Text('Batalkan'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
