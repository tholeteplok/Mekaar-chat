import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../data/services/deep_link_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../main.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';

/// Mengevaluasi apakah akun yang masuk memerlukan alur perangkat baru:
/// pemicu terdefinisi saat akun masuk sudah pernah terdaftar (`hasUsername`
/// atau `newDeviceLogin`), tetapi identitas E2EE lokal belum ada di perangkat ini.
Future<bool> shouldShowNewDeviceOnboarding({
  required AuthState authState,
  E2eeService? e2ee,
}) async {
  final uid = authState.user?.id;
  if (uid == null || uid.isEmpty) return false;
  if (authState.isGuestActive) return false;

  final isExistingAccount =
      (authState.profile?.hasUsername ?? false) || authState.newDeviceLogin;
  if (!isExistingAccount) return false;

  final service = e2ee ?? E2eeService.instance;
  final hasLocal = await service.hasLocalIdentity(userId: uid);
  return !hasLocal;
}

/// Layar informasi & panduan alur perangkat baru (device-only E2EE & lokal vault).
class NewDeviceOnboardingScreen extends ConsumerStatefulWidget {
  const NewDeviceOnboardingScreen({super.key});

  @override
  ConsumerState<NewDeviceOnboardingScreen> createState() =>
      _NewDeviceOnboardingScreenState();
}

class _NewDeviceOnboardingScreenState
    extends ConsumerState<NewDeviceOnboardingScreen> {
  bool _isPreparing = false;

  Future<void> _acknowledgeAndContinue() async {
    if (_isPreparing) return;
    setState(() => _isPreparing = true);
    try {
      await E2eeService.instance.ensureIdentity();
    } catch (_) {}
    if (!mounted) return;
    final authState = ref.read(authProvider);
    if (authState.needsUsername) {
      Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
    } else if (DeepLinkService.consumePendingPasswordRecovery()) {
      Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
    } else {
      final pendingRoutes =
          ref.read(autoLockControllerProvider).consumePendingRoutes();
      Navigator.pushReplacementNamed(context, AppRoutes.home);
      if (pendingRoutes.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          for (final route in pendingRoutes) {
            handleNotificationRoute(route, bypassLockCheck: true);
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);

    return PopScope(
      canPop: false,
      child: MekaarScaffold(
        flat: true,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(MekaarSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: MekaarSpacing.md),
                Center(
                  child: Container(
                    width: 68,
                    height: 68,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: MekaarColors.primaryOf(context)
                          .withValues(alpha: 0.12),
                    ),
                    child: Icon(
                      SolarIconsBold.shieldKeyhole,
                      size: 34,
                      color: MekaarColors.primaryOf(context),
                    ),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.md),
                Text(
                  'Perangkat Baru Terdeteksi',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.headingLG.copyWith(
                    color: textPrimary,
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  'Demi keamanan, kunci identitas enkripsi dan tanda ruang tersembunyi hanya tersimpan di masing-masing perangkat.',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(
                    color: textSecondary,
                  ),
                ),
                const SizedBox(height: MekaarSpacing.lg),
                Expanded(
                  child: ListView(
                    children: [
                      _GuideCard(
                        icon: SolarIconsBold.keyMinimalisticSquare,
                        iconColor: MekaarColors.primaryOf(context),
                        title: 'Identitas Enkripsi Baru Dibuat',
                        description:
                            'Perangkat ini membuat kunci identitas baru secara lokal. Riwayat lama dari perangkat sebelumnya tidak dipindahkan otomatis.',
                      ),
                      const SizedBox(height: MekaarSpacing.sm),
                      _GuideCard(
                        icon: SolarIconsBold.eyeClosed,
                        iconColor: MekaarColors.warnAmber,
                        title: 'Tandai Ulang Kontak Tersembunyi',
                        description:
                            'Penandaan ruang tersembunyi dari perangkat lama tidak terbawa ke perangkat ini. Buka daftar kontak dan tandai ulang kontak sensitif sebelum membagikan PIN kedua kepada orang lain.',
                      ),
                      const SizedBox(height: MekaarSpacing.sm),
                      _GuideCard(
                        icon: SolarIconsBold.bellBing,
                        iconColor: MekaarColors.guardianTeal,
                        title: 'Pemberitahuan Perubahan Kunci',
                        description:
                            'Kontak Anda akan melihat banner bahwa kunci keamanan Anda telah berubah dan status kepercayaan perlu diverifikasi ulang.',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: MekaarSpacing.md),
                ElevatedButton(
                  onPressed: _isPreparing ? null : _acknowledgeAndContinue,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.primaryOf(context),
                    foregroundColor: MekaarColors.textOnBlue,
                    padding: const EdgeInsets.symmetric(
                      vertical: MekaarSpacing.md,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.md),
                    ),
                  ),
                  child: _isPreparing
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text('Saya Mengerti, Lanjutkan'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GuideCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String description;

  const _GuideCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.description,
  });

  @override
  Widget build(BuildContext context) {
    return CustomCard(
      padding: const EdgeInsets.all(MekaarSpacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(MekaarSpacing.sm),
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: iconColor, size: 22),
          ),
          const SizedBox(width: MekaarSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: MekaarTypography.bodyMD.copyWith(
                    fontWeight: FontWeight.bold,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  description,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
