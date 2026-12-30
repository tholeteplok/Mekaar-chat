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
  final VoidCallback? onRequestSessionOverwrite;

  const SafetyNumberSheet({
    super.key,
    required this.peerDisplayName,
    required this.safetyNumber,
    this.isVerified = false,
    this.onMarkVerified,
    this.onRequestSessionOverwrite,
  });

  /// Menampilkan bottom sheet *Safety Number* menggunakan komponen sentral.
  static Future<void> show(
    BuildContext context, {
    required String peerDisplayName,
    required String safetyNumber,
    bool isVerified = false,
    VoidCallback? onMarkVerified,
    VoidCallback? onRequestSessionOverwrite,
  }) {
    return MekaarBottomSheet.show<void>(
      context: context,
      title: 'Nomor Keamanan',
      builder: (_) => SafetyNumberSheet(
        peerDisplayName: peerDisplayName,
        safetyNumber: safetyNumber,
        isVerified: isVerified,
        onMarkVerified: onMarkVerified,
        onRequestSessionOverwrite: onRequestSessionOverwrite,
      ),
    );
  }

  /// Dialog konfirmasi eksplisit dan terpisah untuk menimpa sesi enkripsi 1:1
  /// aktif tanpa menyetujui perubahan identitas perangkat lawan (Pilihan (a)).
  static Future<bool> showSessionOverwriteConfirmation(
    BuildContext context, {
    required String peerDisplayName,
  }) async {
    final result = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Atur Ulang Sesi Enkripsi?',
      message:
          'Sesi enkripsi aktif dengan $peerDisplayName akan diganti dengan sesi baru. Tindakan ini tidak menyetujui perubahan identitas perangkat lawan.',
      isDestructive: false,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Timpa Sesi'),
        ),
      ],
    );
    return result == true;
  }

  /// Dialog status/konfirmasi jujur untuk ruang terkunci Protokol v2 atau
  /// lawan bicara yang belum memakai Protokol v2 (D-8 A).
  ///
  /// Bila [isRoomLockedV2] bernilai `true`, dialog **tidak** menawarkan tombol
  /// maupun menjanjikan pengiriman berlabel v1 karena ruang terkunci v2 menolak
  /// downgrade.
  static Future<bool> showDowngradeConfirmation(
    BuildContext context, {
    required String peerDisplayName,
    bool isRoomLockedV2 = true,
  }) async {
    if (isRoomLockedV2) {
      await MekaarDialog.showConfirmation<bool>(
        context: context,
        title: 'Ruang Terkunci Protokol v2',
        message:
            'Pesan ke $peerDisplayName ditahan. Ruang ini terkunci pada Protokol v2 sehingga tidak dapat dikirim menggunakan v1.',
        isDestructive: false,
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Mengerti'),
          ),
        ],
      );
      return false;
    }
    final result = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Lawan belum memakai Protokol v2',
      message:
          '$peerDisplayName belum memakai enkripsi v2. Kirim dengan v1 hanya bila Anda sadar memilihnya.',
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
          'Bandingkan 60 digit ini dengan perangkat $peerDisplayName.',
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
        if (onRequestSessionOverwrite != null) ...[
          const SizedBox(height: MekaarSpacing.xs),
          TextButton(
            onPressed: onRequestSessionOverwrite,
            style: TextButton.styleFrom(
              foregroundColor: MekaarColors.textSecondaryOf(context),
            ),
            child: const Text('Atur Ulang Sesi Enkripsi'),
          ),
        ],
      ],
    );
  }
}
