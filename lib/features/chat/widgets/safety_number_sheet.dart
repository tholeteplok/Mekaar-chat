import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';

/// Lembar terpusat verifikasi *Safety Number* 60 digit (Protokol v2)
/// dan dialog pilihan jujur anti-*downgrade* (keputusan terkunci D-8 A).
class SafetyNumberSheet extends StatelessWidget {
  final String peerDisplayName;
  final String safetyNumber;
  final bool isVerified;
  final VoidCallback? onMarkVerified;

  const SafetyNumberSheet({
    super.key,
    required this.peerDisplayName,
    required this.safetyNumber,
    this.isVerified = false,
    this.onMarkVerified,
  });

  /// Menampilkan bottom sheet *Safety Number* menggunakan komponen sentral.
  static Future<void> show(
    BuildContext context, {
    required String peerDisplayName,
    required String safetyNumber,
    bool isVerified = false,
    VoidCallback? onMarkVerified,
  }) {
    return MekaarBottomSheet.show<void>(
      context: context,
      title: 'Nomor Keamanan',
      builder: (_) => SafetyNumberSheet(
        peerDisplayName: peerDisplayName,
        safetyNumber: safetyNumber,
        isVerified: isVerified,
        onMarkVerified: onMarkVerified,
      ),
    );
  }

  /// Dialog pilihan jujur saat lawan bicara belum memakai Protokol v2 (D-8 A).
  /// Mengembalikan `true` hanya bila pengguna secara sadar memilih kirim berlabel v1.
  static Future<bool> showDowngradeConfirmation(
    BuildContext context, {
    required String peerDisplayName,
  }) async {
    final result = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Lawan belum memakai Protokol v2',
      message:
          '$peerDisplayName belum mengaktifkan enkripsi pasca-kuantum (v2). '
          'Aplikasi tidak akan menurunkan keamanan secara diam-diam. '
          'Batalkan atau pilih kirim dengan enkripsi lama (v1) secara sadar.',
      isDestructive: false,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Kirim Berlabel v1'),
        ),
      ],
    );
    return result == true;
  }

  @override
  Widget build(BuildContext context) {
    final groups = safetyNumber
        .trim()
        .split(RegExp(r'\s+'))
        .where((g) => g.isNotEmpty)
        .toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Bandingkan 60 digit di bawah dengan perangkat $peerDisplayName '
          'untuk memastikan tidak ada pihak ketiga di antara percakapan.',
          style: MekaarTypography.bodySM.copyWith(
            color: MekaarColors.textSecondaryOf(context),
          ),
        ),
        const SizedBox(height: MekaarSpacing.md),
        CustomCard(
          padding: const EdgeInsets.all(MekaarSpacing.md),
          child: Wrap(
            spacing: MekaarSpacing.md,
            runSpacing: MekaarSpacing.sm,
            alignment: WrapAlignment.center,
            children: [
              for (final group in groups)
                Text(
                  group,
                  style: MekaarTypography.labelLG.copyWith(
                    letterSpacing: 1.2,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: MekaarSpacing.md),
        if (isVerified) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                MekaarIcons.checkBold,
                size: 18,
                color: MekaarColors.frostedSafeOf(context),
              ),
              const SizedBox(width: MekaarSpacing.xs),
              Text(
                'Sudah diverifikasi',
                style: MekaarTypography.caption.copyWith(
                  fontWeight: FontWeight.w600,
                  color: MekaarColors.frostedSafeOf(context),
                ),
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.md),
        ],
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: safetyNumber));
                  if (context.mounted) {
                    MekaarSnackbar.info(
                      context,
                      'Nomor keamanan disalin',
                    );
                  }
                },
                child: const Text('Salin'),
              ),
            ),
            if (onMarkVerified != null && !isVerified) ...[
              const SizedBox(width: MekaarSpacing.sm),
              Expanded(
                child: ElevatedButton(
                  onPressed: onMarkVerified,
                  child: const Text('Tandai Terverifikasi'),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}
