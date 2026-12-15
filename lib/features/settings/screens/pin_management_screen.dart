import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_change_pin_sheet.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../auth/providers/auth_provider.dart';
import '../widgets/settings_tiles.dart';

/// Layar PIN Keamanan tunggal (bentuk identik untuk kedua sesi).
/// Menampilkan satu kartu ganti PIN sesi aktif tanpa membedakan tampilan
/// Master maupun Guest.
class PinManagementScreen extends ConsumerStatefulWidget {
  const PinManagementScreen({super.key});

  @override
  ConsumerState<PinManagementScreen> createState() =>
      _PinManagementScreenState();
}

class _PinManagementScreenState extends ConsumerState<PinManagementScreen> {
  Future<void> _handleChangeActiveAppPin() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final verifiedPin = await MekaarPinVerificationSheet.verifyAndReturnPin(
      context,
      title: 'Verifikasi PIN Saat Ini',
      subtitle: 'Masukkan 6 digit PIN Anda yang aktif untuk melanjutkan',
      allowDuress: false,
      allowDecoy: false,
      bindToActiveSession: true,
    );
    if (verifiedPin == null || !mounted) return;

    final success = await MekaarChangePinSheet.show(
      context,
      title: 'Ganti PIN Aplikasi',
      getErrorMessage: () => ref.read(authProvider).error,
      onConfirmPin: (newPin) async {
        final updated = await ref
            .read(authProvider.notifier)
            .updateActivePin(newPin, currentPin: verifiedPin);
        if (!updated && mounted) {
          final err = ref.read(authProvider).error;
          if (err != null && err.isNotEmpty) {
            MekaarSnackbar.error(context, err);
          }
        }
        return updated;
      },
    );

    if (success && mounted) {
      MekaarSnackbar.success(context, 'PIN berhasil diperbarui.');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: Column(
          children: [
            const SettingsTopBar(
              title: 'PIN Keamanan',
              subtitle: 'Kelola kode akses keamanan',
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                children: [_buildActiveSessionPinCard(context)],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActiveSessionPinCard(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: MekaarColors.brandPrimary.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  SolarIconsBold.shieldKeyhole,
                  color: MekaarColors.brandPrimary,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'PIN Keamanan Aplikasi',
                      style: MekaarTypography.headingSM.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Kode akses 6 digit untuk mengunci aplikasi',
                      style: MekaarTypography.subtitle.copyWith(
                        color: MekaarColors.textMutedOf(context),
                      ),
                    ),
                  ],
                ),
              ),
              MekaarBadge(
                label: 'Aktif',
                color: MekaarColors.successTextOf(context),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            'PIN ini digunakan untuk melindungi data dan obrolan pribadi Anda dari akses pihak lain yang tidak diinginkan.',
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.textSecondaryOf(context),
              height: 1.4,
            ),
          ),
          const Divider(height: 24),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _handleChangeActiveAppPin,
              icon: const Icon(SolarIconsOutline.pen, size: 18),
              label: const Text('Ganti PIN Aplikasi'),
              style: ElevatedButton.styleFrom(
                backgroundColor: MekaarColors.primaryOf(context),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(MekaarRadius.md),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
