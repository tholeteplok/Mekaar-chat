import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/public_urls.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/utils/public_url_launcher.dart';
import '../../../data/repositories/auth_repository.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../providers/auth_provider.dart';

/// Layar Pembekuan Akun (*Account Suspended Screen*)
/// Tampil jika `is_suspended == true` di profil Supabase pengguna.
class AccountSuspendedScreen extends ConsumerStatefulWidget {
  final String? reason;
  final String? suspendedAt;
  final String? userId;
  final String? email;
  final bool isGoogleOnly;
  final bool? serverHasPin;
  final bool serverHasPinIsFresh;

  const AccountSuspendedScreen({
    super.key,
    this.reason,
    this.suspendedAt,
    this.userId,
    this.email,
    this.isGoogleOnly = false,
    this.serverHasPin,
    this.serverHasPinIsFresh = false,
  });

  @override
  ConsumerState<AccountSuspendedScreen> createState() =>
      _AccountSuspendedScreenState();
}

class _AccountSuspendedScreenState
    extends ConsumerState<AccountSuspendedScreen> {
  bool _isDeleting = false;

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final displayReason = widget.reason ??
        authState.profile?.suspensionReason ??
        'Terdapat indikasi pelanggaran kebijakan keselamatan atau ketentuan komunitas Mekaar.';

    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.xxl,
            vertical: MekaarSpacing.xxxl,
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const Spacer(),
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: MekaarColors.sosCoral.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: const Icon(
                  SolarIconsOutline.shieldCross,
                  size: 36,
                  color: MekaarColors.sosCoral,
                ),
              ),
              const SizedBox(height: MekaarSpacing.xxl),
              Text(
                'Akun Anda Dibekukan',
                style: MekaarTypography.headingLG.copyWith(
                  color: MekaarColors.errorTextOf(context),
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: MekaarSpacing.md),
              CustomCard(
                color: MekaarColors.cardDark.withValues(alpha: 0.85),
                border: Border.all(
                  color: MekaarColors.sosRed.withValues(alpha: 0.35),
                ),
                padding: MekaarSpacing.card,
                child: Column(
                  children: [
                    Text(
                      'ALASAN PEMBEKUAN:',
                      style: MekaarTypography.overline.copyWith(
                        color: MekaarColors.errorDarkInk,
                      ),
                    ),
                    const SizedBox(height: MekaarSpacing.xs),
                    Text(
                      displayReason,
                      style: MekaarTypography.bodySM.copyWith(
                        color: MekaarColors.textPrimaryDark,
                        height: 1.4,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: MekaarSpacing.lg),
              Text(
                'Akun dibekukan. Merasa keliru? Ajukan banding ke tim keselamatan.',
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(context),
                  height: 1.4,
                ),
                textAlign: TextAlign.center,
              ),
              const Spacer(),
              SizedBox(
                width: double.infinity,
                height: MekaarSizes.touchTargetMin,
                child: ElevatedButton.icon(
                  onPressed: _isDeleting
                      ? null
                      : () => _launchSupportEmail(context, displayReason),
                  icon: const Icon(SolarIconsOutline.chatRoundDots, size: 20),
                  label: Text(
                    'Hubungi Tim Keselamatan (Banding)',
                    style: MekaarTypography.labelLG.copyWith(
                      color: MekaarColors.textOnBlue,
                    ),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.accentOf(context),
                    foregroundColor: MekaarColors.textOnBlue,
                  ),
                ),
              ),
              const SizedBox(height: MekaarSpacing.md),
              SizedBox(
                width: double.infinity,
                height: MekaarSizes.touchTargetMin,
                child: OutlinedButton.icon(
                  onPressed: _isDeleting ? null : _confirmDeleteSuspendedAccount,
                  icon: Icon(
                    MekaarIcons.delete,
                    size: 20,
                    color: MekaarColors.errorTextOf(context),
                  ),
                  label: _isDeleting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(
                          MekaarCopy.deleteAccountTitle,
                          style: MekaarTypography.labelLG.copyWith(
                            color: MekaarColors.errorTextOf(context),
                          ),
                        ),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: MekaarColors.errorTextOf(context)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.base),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: MekaarSpacing.md),
              SizedBox(
                width: double.infinity,
                height: MekaarSizes.touchTargetMin,
                child: TextButton.icon(
                  onPressed: _isDeleting
                      ? null
                      : () async {
                          final nav = Navigator.of(context);
                          await ref.read(authProvider.notifier).logout();
                          if (mounted) {
                            nav.pushNamedAndRemoveUntil(
                              AppRoutes.login,
                              (route) => false,
                            );
                          }
                        },
                  icon: Icon(
                    SolarIconsOutline.logout,
                    size: 20,
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                  label: Text(
                    'Keluar dari Akun',
                    style: MekaarTypography.labelLG.copyWith(
                      color: MekaarColors.textSecondaryOf(context),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: MekaarSpacing.sm),
              Center(
                child: TextButton(
                  key: const ValueKey('suspended_support_web_link'),
                  onPressed: () => MekaarPublicUrlLauncher.open(
                    context,
                    MekaarPublicUrls.support(),
                  ),
                  child: Text(
                    'Pusat Dukungan & Panduan',
                    style: MekaarTypography.caption.copyWith(
                      color: MekaarColors.accentTextOf(context),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDeleteSuspendedAccount() async {
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: MekaarCopy.deleteAccountConfirmTitle,
      message: MekaarCopy.deleteAccountConfirmMessage,
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: MekaarColors.sosDeep,
            foregroundColor: Colors.white,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Lanjutkan'),
        ),
      ],
    );

    if (confirmed != true || !mounted) return;

    final authNotifier = ref.read(authProvider.notifier);
    final authState = ref.read(authProvider);
    final effectiveUserId = widget.userId ?? authState.user?.id;
    final effectiveEmail =
        widget.email ?? authState.user?.email ?? authState.profile?.email;
    final isGoogleOnly =
        widget.isGoogleOnly || authNotifier.isGoogleOnlyAccount;

    final gateDecision = await authNotifier.evaluateSuspendedDeletePinGate(
      userId: effectiveUserId,
      serverHasPin: widget.serverHasPin ?? authState.profile?.hasPin,
      serverHasPinIsFresh:
          widget.serverHasPin != null && widget.serverHasPinIsFresh,
    );
    if (!mounted) return;

    switch (gateDecision) {
      case SuspendedPinGateDecision.requireMasterPin:
        final pinVerified = await MekaarPinVerificationSheet.verify(
          context,
          title: MekaarCopy.deleteAccountPinTitle,
          subtitle: MekaarCopy.deleteAccountPinSubtitle,
          allowDuress: false,
          allowDecoy: false,
          bindToActiveSession: true,
          targetUserId: effectiveUserId,
        );
        if (!pinVerified || !mounted || ref.read(authProvider).isDecoyActive) {
          return;
        }
        break;
      case SuspendedPinGateDecision.blockMissingLocalPin:
        await MekaarDialog.showConfirmation<void>(
          context: context,
          title: 'PIN Master Diperlukan',
          message:
              'Penghapusan harus dari perangkat ber-PIN Master terdaftar.',
          isDestructive: true,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Mengerti'),
            ),
          ],
        );
        return;
      case SuspendedPinGateDecision.blockVerificationError:
        MekaarSnackbar.error(
          context,
          'Verifikasi PIN gagal. Periksa koneksi atau pakai perangkat terdaftar.',
        );
        return;
      case SuspendedPinGateDecision.allowPasswordOrGoogleOnly:
        break;
    }

    if (isGoogleOnly) {
      final confirmGoogle = await MekaarDialog.showConfirmation<bool>(
        context: context,
        title: MekaarCopy.deleteAccountGoogleTitle,
        message: MekaarCopy.deleteAccountGoogleMessage,
        isDestructive: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: MekaarColors.sosDeep,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text(MekaarCopy.deleteAccountGoogleAction),
          ),
        ],
      );
      if (confirmGoogle != true || !mounted) return;

      setState(() => _isDeleting = true);
      try {
        final googleIdToken = await authNotifier.reauthenticateWithGoogle();
        if (googleIdToken == null || googleIdToken.isEmpty || !mounted) {
          if (mounted) setState(() => _isDeleting = false);
          return;
        }
        final nav = Navigator.of(context);
        await authNotifier.deleteAccountWithVerification(
          googleIdToken: googleIdToken,
          suspendedDeletion: true,
          userId: effectiveUserId,
        );
        if (mounted) {
          nav.pushNamedAndRemoveUntil(AppRoutes.login, (route) => false);
        }
      } catch (e) {
        if (mounted) {
          setState(() => _isDeleting = false);
          MekaarSnackbar.error(
            context,
            'Gagal menghapus akun: ${ErrorResolver.resolve(e)}',
          );
        }
      }
      return;
    }

    String? identifier = effectiveEmail;
    String? password;
    if (identifier == null || identifier.trim().isEmpty) {
      final creds = await _promptIdentifierAndPassword();
      if (creds == null || !mounted) return;
      identifier = creds.identifier;
      password = creds.password;
    } else {
      password = await MekaarDialog.showPasswordPrompt(
        context: context,
        title: MekaarCopy.deleteAccountPasswordTitle,
        message: MekaarCopy.deleteAccountPasswordMessage,
        hintText: MekaarCopy.deleteAccountPasswordHint,
        confirmLabel: MekaarCopy.deleteAccountPasswordAction,
        isDestructive: true,
      );
    }

    if (password == null || password.isEmpty || !mounted) return;

    setState(() => _isDeleting = true);
    try {
      final nav = Navigator.of(context);
      await authNotifier.deleteAccountWithVerification(
        password: password,
        suspendedDeletion: true,
        identifier: identifier,
        userId: effectiveUserId,
      );
      if (mounted) {
        nav.pushNamedAndRemoveUntil(AppRoutes.login, (route) => false);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isDeleting = false);
        MekaarSnackbar.error(
          context,
          'Gagal menghapus akun: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }

  Future<({String identifier, String password})?>
      _promptIdentifierAndPassword() async {
    final idController = TextEditingController();
    final passController = TextEditingController();
    final result =
        await MekaarDialog.showConfirmation<({String identifier, String password})>(
      context: context,
      barrierDismissible: false,
      isDestructive: true,
      title: MekaarCopy.deleteAccountPasswordTitle,
      message:
          'Masukkan email atau username beserta kata sandi akun Anda untuk mengonfirmasi penghapusan akun permanen.',
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: idController,
            decoration: const InputDecoration(
              labelText: 'Email atau username',
            ),
          ),
          const SizedBox(height: MekaarSpacing.sm),
          TextField(
            controller: passController,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: MekaarCopy.deleteAccountPasswordHint,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: MekaarColors.sosDeep,
            foregroundColor: Colors.white,
          ),
          onPressed: () {
            final id = idController.text.trim();
            final pw = passController.text;
            if (id.isEmpty || pw.isEmpty) return;
            Navigator.pop(context, (identifier: id, password: pw));
          },
          child: const Text(MekaarCopy.deleteAccountPasswordAction),
        ),
      ],
    );
    idController.dispose();
    passController.dispose();
    return result;
  }

  Future<void> _launchSupportEmail(BuildContext context, String reason) async {
    final uri = Uri(
      scheme: 'mailto',
      path: 'mekaar.chat@gmail.com',
      queryParameters: {
        'subject': 'Permohonan Banding Pembekuan Akun Mekaar',
        'body':
            'Halo Tim Keselamatan Mekaar,\n\nSaya ingin mengajukan banding atas pembekuan akun saya dengan rincian:\nAlasan: $reason\n\nPenjelasan Tambahan:\n',
      },
    );
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    } else if (context.mounted) {
      MekaarSnackbar.info(
        context,
        'Tidak ditemukan aplikasi email di perangkat ini.',
      );
    }
  }
}
