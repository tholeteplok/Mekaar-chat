import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/services/e2ee_service.dart';

/// Pilihan sadar pengguna saat kunci perangkat lokal berbeda dari kunci server (§3).
enum V1IdentityConflictChoice {
  publishThisDeviceKey,
  stopUsingThisDevice,
}

/// Lembar terpusat verifikasi *Safety Number* 60 digit (Protokol v2),
/// perbandingan sidik jari perangkat lokal vs server saya (§4), dialog
/// verifikasi sidik jari v1, dan dialog resolusi konflik identitas v1 (§3).
class SafetyNumberSheet extends StatelessWidget {
  final String peerDisplayName;
  final String safetyNumber;
  final bool isVerified;
  final String? myLocalFingerprint;
  final String? myServerFingerprint;
  final OwnIdentitySyncStatus? myIdentitySyncStatus;
  final VoidCallback? onMarkVerified;
  final VoidCallback? onRequestSessionOverwrite;

  const SafetyNumberSheet({
    super.key,
    required this.peerDisplayName,
    required this.safetyNumber,
    this.isVerified = false,
    this.myLocalFingerprint,
    this.myServerFingerprint,
    this.myIdentitySyncStatus,
    this.onMarkVerified,
    this.onRequestSessionOverwrite,
  });

  /// Menampilkan bottom sheet *Safety Number* menggunakan komponen sentral.
  static Future<void> show(
    BuildContext context, {
    required String peerDisplayName,
    required String safetyNumber,
    bool isVerified = false,
    String? myLocalFingerprint,
    String? myServerFingerprint,
    OwnIdentitySyncStatus? myIdentitySyncStatus,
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
        myLocalFingerprint: myLocalFingerprint,
        myServerFingerprint: myServerFingerprint,
        myIdentitySyncStatus: myIdentitySyncStatus,
        onMarkVerified: onMarkVerified,
        onRequestSessionOverwrite: onRequestSessionOverwrite,
      ),
    );
  }

  /// Kartu terpusat perbandingan sidik jari perangkat lokal vs server saya.
  static Widget buildOwnFingerprintComparisonCard(
    BuildContext context, {
    required OwnIdentitySyncStatus status,
    required String localFingerprint,
    String? serverFingerprint,
  }) {
    final String statusLabel;
    final Color statusColor;
    final IconData statusIcon;
    switch (status) {
      case OwnIdentitySyncStatus.synced:
        statusLabel = 'Selaras dengan server';
        statusColor = MekaarColors.safeTextOf(context);
        statusIcon = MekaarIcons.checkBold;
      case OwnIdentitySyncStatus.publishPending:
        statusLabel = 'Menunggu sinkronisasi ke server';
        statusColor = MekaarColors.warnAmber;
        statusIcon = SolarIconsOutline.dangerTriangle;
      case OwnIdentitySyncStatus.unconfirmed:
        statusLabel = 'Status kunci belum terkonfirmasi';
        statusColor = MekaarColors.warnAmber;
        statusIcon = SolarIconsOutline.dangerTriangle;
      case OwnIdentitySyncStatus.conflictWithServer:
        statusLabel = 'Berbeda dengan kunci server aktif';
        statusColor = MekaarColors.sosCoral;
        statusIcon = SolarIconsBold.shieldWarning;
      case OwnIdentitySyncStatus.serverMissing:
        statusLabel = 'Kunci server belum terbit';
        statusColor = MekaarColors.warnAmber;
        statusIcon = SolarIconsOutline.dangerTriangle;
      case OwnIdentitySyncStatus.storageError:
        statusLabel = 'Penyimpanan kunci sementara bermasalah';
        statusColor = MekaarColors.sosCoral;
        statusIcon = SolarIconsOutline.dangerTriangle;
      case OwnIdentitySyncStatus.uninitialized:
        statusLabel = 'Belum disinkronkan';
        statusColor = MekaarColors.textMutedOf(context);
        statusIcon = SolarIconsOutline.shieldCheck;
    }

    return CustomCard(
      padding: const EdgeInsets.all(MekaarSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Sidik Jari Perangkat Saya',
                  style: MekaarTypography.labelLG.copyWith(
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
              ),
              MekaarBadge(
                label: statusLabel,
                color: statusColor,
                icon: statusIcon,
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.xs),
          Text(
            'Lokal:',
            style: MekaarTypography.caption.copyWith(
              color: MekaarColors.textMutedOf(context),
            ),
          ),
          SelectableText(
            localFingerprint.isNotEmpty ? localFingerprint : '-',
            style: MekaarTypography.monoMD.copyWith(
              fontSize: 12,
              letterSpacing: 1.0,
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          if (serverFingerprint != null && serverFingerprint.isNotEmpty) ...[
            const SizedBox(height: MekaarSpacing.xs),
            Text(
              'Server:',
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.textMutedOf(context),
              ),
            ),
            SelectableText(
              serverFingerprint,
              style: MekaarTypography.monoMD.copyWith(
                fontSize: 12,
                letterSpacing: 1.0,
                color: status == OwnIdentitySyncStatus.conflictWithServer
                    ? MekaarColors.sosCoral
                    : MekaarColors.textSecondaryOf(context),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Dialog terpusat pilihan sadar pengguna saat terjadi konflik identitas v1 (§3).
  static Future<V1IdentityConflictChoice?> showV1IdentityConflictDialog(
    BuildContext context, {
    required OwnIdentityFingerprintStatus status,
  }) {
    return MekaarDialog.showConfirmation<V1IdentityConflictChoice>(
      context: context,
      barrierDismissible: true,
      title: 'Konflik Kunci Perangkat',
      isDestructive: true,
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Kunci keamanan di perangkat ini berbeda dari kunci aktif akun Anda di server (kemungkinan akun sudah dipasang ulang di perangkat lain). Pengiriman dan penerimaan ditahan sampai Anda memilih.',
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          const SizedBox(height: MekaarSpacing.md),
          buildOwnFingerprintComparisonCard(
            context,
            status: status.status,
            localFingerprint: status.localFingerprint,
            serverFingerprint: status.serverFingerprint,
          ),
          const SizedBox(height: MekaarSpacing.sm),
          Text(
            'Jika mempublikasikan kunci perangkat ini, pesan lama yang dienkripsi ke kunci perangkat lain tidak dapat dibaca lagi.',
            style: MekaarTypography.caption.copyWith(
              color: MekaarColors.warnAmber,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('Nanti'),
        ),
        OutlinedButton(
          onPressed: () => Navigator.of(
            context,
          ).pop(V1IdentityConflictChoice.stopUsingThisDevice),
          child: const Text('Berhenti Pakai Perangkat Ini'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(
            context,
          ).pop(V1IdentityConflictChoice.publishThisDeviceKey),
          child: const Text('Publikasikan Kunci Ini'),
        ),
      ],
    );
  }

  /// Dialog terpusat verifikasi sidik jari E2EE v1 beserta perbandingan
  /// sidik jari lokal vs server milik pengguna sendiri (§4).
  static Future<void> showV1FingerprintVerificationDialog(
    BuildContext context, {
    required String peerFingerprint,
    required String ed25519Fingerprint,
    required bool isVerified,
    required bool hasChanged,
    required OwnIdentityFingerprintStatus ownStatus,
    Future<void> Function()? onVerify,
    Future<void> Function()? onRevoke,
    Future<void> Function()? onResolveOwnConflict,
  }) {
    return MekaarDialog.showConfirmation<void>(
      context: context,
      barrierDismissible: true,
      icon: Icon(
        SolarIconsBold.shieldCheck,
        color: hasChanged ? MekaarColors.warnAmber : MekaarColors.guardianTeal,
        size: 26,
      ),
      title: 'Mekaar Aegis Shield (E2EE)',
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (peerFingerprint.isNotEmpty) ...[
            MekaarBadge(
              label: isVerified
                  ? 'Terverifikasi'
                  : (hasChanged
                        ? 'Kunci Keamanan Berubah'
                        : 'Belum Diverifikasi'),
              color: isVerified
                  ? MekaarColors.safeTextOf(context)
                  : (hasChanged
                        ? MekaarColors.warnAmber
                        : MekaarColors.textMutedOf(context)),
              icon: isVerified
                  ? SolarIconsBold.verifiedCheck
                  : (hasChanged
                        ? SolarIconsOutline.dangerTriangle
                        : SolarIconsOutline.shieldCheck),
            ),
            const SizedBox(height: MekaarSpacing.sm),
          ],
          Text(
            'Pesan dan panggilan dilindungi enkripsi ujung-ke-ujung (E2EE). Cocokkan sidik jari sebelum menandai terverifikasi.',
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          if (hasChanged) ...[
            const SizedBox(height: MekaarSpacing.xs),
            Text(
              'Kunci keamanan lawan berubah. Pastikan cocok sebelum memverifikasi ulang.',
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.warnAmber,
              ),
            ),
          ],
          const SizedBox(height: MekaarSpacing.md),
          if (peerFingerprint.isNotEmpty) ...[
            CustomCard(
              padding: const EdgeInsets.all(MekaarSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Sidik Jari Lawan Bicara:',
                    style: MekaarTypography.labelLG.copyWith(
                      color: MekaarColors.textPrimaryOf(context),
                    ),
                  ),
                  const SizedBox(height: MekaarSpacing.xs),
                  SelectableText(
                    peerFingerprint,
                    style: MekaarTypography.monoMD.copyWith(
                      fontSize: 12,
                      color: MekaarColors.textPrimaryOf(context),
                      letterSpacing: 1.0,
                    ),
                  ),
                  if (ed25519Fingerprint.isNotEmpty) ...[
                    const SizedBox(height: MekaarSpacing.sm),
                    Text(
                      'Identitas Grup (Ed25519):',
                      style: MekaarTypography.caption.copyWith(
                        color: MekaarColors.textMutedOf(context),
                      ),
                    ),
                    SelectableText(
                      ed25519Fingerprint,
                      style: MekaarTypography.monoMD.copyWith(
                        fontSize: 12,
                        color: MekaarColors.textPrimaryOf(context),
                        letterSpacing: 1.0,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: MekaarSpacing.sm),
          ],
          if (ownStatus.localFingerprint.isNotEmpty) ...[
            buildOwnFingerprintComparisonCard(
              context,
              status: ownStatus.status,
              localFingerprint: ownStatus.localFingerprint,
              serverFingerprint: ownStatus.serverFingerprint,
            ),
            const SizedBox(height: MekaarSpacing.sm),
          ],
          Text(
            'Hanya Anda dan lawan bicara yang memegang kunci untuk membaca pesan ini.',
            style: MekaarTypography.caption.copyWith(
              color: MekaarColors.textMutedOf(context),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Tutup'),
        ),
        if (ownStatus.isConflict && onResolveOwnConflict != null)
          FilledButton(
            onPressed: () async {
              Navigator.of(context).pop();
              await onResolveOwnConflict();
            },
            child: const Text('Selesaikan Konflik'),
          )
        else if (isVerified && onRevoke != null)
          TextButton(
            onPressed: () async {
              Navigator.of(context).pop();
              await onRevoke();
            },
            child: const Text('Cabut Verifikasi'),
          )
        else if (!isVerified && onVerify != null)
          FilledButton(
            onPressed: () async {
              Navigator.of(context).pop();
              await onVerify();
            },
            child: Text(hasChanged ? 'Verifikasi Ulang' : 'Tandai Terverifikasi'),
          ),
      ],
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
        if (myLocalFingerprint != null && myLocalFingerprint!.isNotEmpty) ...[
          const SizedBox(height: MekaarSpacing.md),
          buildOwnFingerprintComparisonCard(
            context,
            status: myIdentitySyncStatus ?? OwnIdentitySyncStatus.uninitialized,
            localFingerprint: myLocalFingerprint!,
            serverFingerprint: myServerFingerprint,
          ),
        ],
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
