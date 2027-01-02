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
import '../../../data/services/protocol_v2_service.dart';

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

  /// Memformat sidik jari hex menjadi grid deterministik 4 kelompok (4 hex)
  /// per baris agar terbaca rapi di layar 360dp tanpa membungkus bebas (V4).
  static String formatFingerprintGrid4xN(String raw) {
    final compact = raw.replaceAll(RegExp(r'\s+'), '').toUpperCase();
    if (compact.isEmpty) return '-';
    if (compact.length < 4) return compact;
    final groups = <String>[];
    for (var i = 0; i < compact.length; i += 4) {
      final end = (i + 4 < compact.length) ? i + 4 : compact.length;
      groups.add(compact.substring(i, end));
    }
    final lines = <String>[];
    for (var i = 0; i < groups.length; i += 4) {
      final end = (i + 4 < groups.length) ? i + 4 : groups.length;
      lines.add(groups.sublist(i, end).join('  '));
    }
    return lines.join('\n');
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

    final normalizedLocal =
        localFingerprint.replaceAll(RegExp(r'\s+'), '').toUpperCase();
    final rawServer = serverFingerprint?.trim() ?? '';
    final normalizedServer =
        rawServer.replaceAll(RegExp(r'\s+'), '').toUpperCase();
    final isSyncedIdentical = status == OwnIdentitySyncStatus.synced &&
        (normalizedServer.isEmpty || normalizedLocal == normalizedServer);

    return CustomCard(
      padding: const EdgeInsets.all(MekaarSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: MekaarSpacing.sm,
            runSpacing: MekaarSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Sidik Jari Perangkat Saya',
                style: MekaarTypography.labelLG.copyWith(
                  color: MekaarColors.textPrimaryOf(context),
                ),
              ),
              MekaarBadge(
                label: statusLabel,
                color: statusColor,
                icon: statusIcon,
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.sm),
          if (isSyncedIdentical)
            _FingerprintGridBlock(
              label: 'Lokal & Server (sama)',
              fingerprint: localFingerprint,
              copyTooltip: 'Salin sidik jari perangkat saya',
            )
          else ...[
            _FingerprintGridBlock(
              label: 'Lokal',
              fingerprint: localFingerprint,
              copyTooltip: 'Salin sidik jari lokal',
            ),
            const SizedBox(height: MekaarSpacing.xs),
            if (rawServer.isNotEmpty)
              _FingerprintGridBlock(
                label: 'Server',
                fingerprint: rawServer,
                textColor: status == OwnIdentitySyncStatus.conflictWithServer
                    ? MekaarColors.sosCoral
                    : MekaarColors.textSecondaryOf(context),
                copyTooltip: 'Salin sidik jari server',
              )
            else ...[
              Text(
                'Server',
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
              const SizedBox(height: MekaarSpacing.xxs),
              Text(
                'Belum tersedia di server',
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ],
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
      customContent: SingleChildScrollView(
        physics: const ClampingScrollPhysics(),
        child: Column(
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

  /// Bottom sheet terpusat verifikasi sidik jari E2EE v1 beserta perbandingan
  /// sidik jari lokal vs server milik pengguna sendiri (V1–V6).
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
    return MekaarBottomSheet.show<void>(
      context: context,
      title: 'Verifikasi Enkripsi',
      icon: SolarIconsBold.shieldCheck,
      iconColor: hasChanged ? MekaarColors.warnAmber : MekaarColors.guardianTeal,
      headerAlignment: MekaarSheetHeaderAlignment.center,
      showCloseButton: true,
      isScrollControlled: true,
      scrollableBody: false,
      padding: const EdgeInsets.fromLTRB(
        MekaarSpacing.lg,
        MekaarSpacing.md,
        MekaarSpacing.lg,
        MekaarSpacing.lg,
      ),
      builder: (_) => _V1FingerprintVerificationSheetBody(
        peerFingerprint: peerFingerprint,
        ed25519Fingerprint: ed25519Fingerprint,
        isVerified: isVerified,
        hasChanged: hasChanged,
        ownStatus: ownStatus,
        onVerify: onVerify,
        onRevoke: onRevoke,
        onResolveOwnConflict: onResolveOwnConflict,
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
  /// lawan bicara yang belum memakai Protokol v2 (D-8 A / R2).
  ///
  /// Bila [isRoomLockedV2] bernilai `true`, dialog **tidak** menawarkan tombol
  /// maupun menjanjikan pengiriman berlabel v1 karena ruang terkunci v2 menolak
  /// downgrade. Untuk sebab yang dapat dipulihkan (`engineNotReady`,
  /// `bootstrapFailed`, `timeout`), dialog menawarkan aksi `'Coba Lagi'` yang
  /// mengembalikan `true` agar pemanggil mengulang bootstrap lalu kirim ulang.
  static Future<bool> showDowngradeConfirmation(
    BuildContext context, {
    required String peerDisplayName,
    bool isRoomLockedV2 = true,
    ProtocolV2SendBlockReason? blockReason,
  }) async {
    if (isRoomLockedV2) {
      final reason = blockReason;
      final canRetry = reason == ProtocolV2SendBlockReason.engineNotReady ||
          reason == ProtocolV2SendBlockReason.bootstrapFailed ||
          reason == ProtocolV2SendBlockReason.timeout;
      final title = switch (reason) {
        ProtocolV2SendBlockReason.flagDisabled =>
          'Enkripsi v2 Tidak Aktif di Build Ini',
        ProtocolV2SendBlockReason.encryptFailed =>
          'Gagal Mengenkripsi Pesan v2',
        ProtocolV2SendBlockReason.peerNotFound =>
          'Penerima Tidak Ditemukan',
        ProtocolV2SendBlockReason.groupV2Unsupported =>
          'Grup Protokol v2 Ditahan',
        ProtocolV2SendBlockReason.bootstrapFailed =>
          'Inisialisasi Enkripsi v2 Gagal',
        ProtocolV2SendBlockReason.timeout =>
          'Batas Waktu Enkripsi v2 Habis',
        _ => 'Ruang Terkunci Protokol v2',
      };
      final message = switch (reason) {
        ProtocolV2SendBlockReason.flagDisabled =>
          'Pesan ke $peerDisplayName ditahan karena build ini tidak mengaktifkan Protokol v2. Tidak diturunkan ke v1.',
        ProtocolV2SendBlockReason.encryptFailed =>
          'Pesan ke $peerDisplayName gagal dienkripsi pada sesi v2. Teks Anda tetap aman di kolom pesan.',
        ProtocolV2SendBlockReason.peerNotFound =>
          'Identitas penerima $peerDisplayName tidak ditemukan sehingga pesan ditahan.',
        ProtocolV2SendBlockReason.groupV2Unsupported =>
          'Pengiriman ke grup $peerDisplayName ditahan sementara karena versi enkripsi grup >= 2 belum didukung klien ini.',
        ProtocolV2SendBlockReason.bootstrapFailed =>
          'Enkripsi v2 gagal dimuat sehingga pesan ke $peerDisplayName ditahan. Ketuk Coba Lagi untuk memuat ulang dan mengirim ulang.',
        ProtocolV2SendBlockReason.timeout =>
          'Waktu inisialisasi enkripsi v2 habis sehingga pesan ke $peerDisplayName ditahan. Ketuk Coba Lagi untuk mencoba kembali.',
        _ =>
          'Pesan ke $peerDisplayName ditahan. Ruang ini terkunci pada Protokol v2 sehingga tidak dapat dikirim menggunakan v1.',
      };
      final res = await MekaarDialog.showConfirmation<bool>(
        context: context,
        title: title,
        message: message,
        isDestructive: false,
        actions: [
          if (canRetry) ...[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Batal'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Coba Lagi'),
            ),
          ] else
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Mengerti'),
            ),
        ],
      );
      return res == true;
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

class _FingerprintGridBlock extends StatelessWidget {
  final String label;
  final String fingerprint;
  final Color? textColor;
  final String copyTooltip;

  const _FingerprintGridBlock({
    required this.label,
    required this.fingerprint,
    this.textColor,
    required this.copyTooltip,
  });

  @override
  Widget build(BuildContext context) {
    final formatted = SafetyNumberSheet.formatFingerprintGrid4xN(fingerprint);
    final effectiveColor = textColor ?? MekaarColors.textPrimaryOf(context);
    final hasFingerprint = fingerprint.trim().isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Text(
                label,
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
            if (hasFingerprint)
              IconButton(
                icon: Icon(
                  MekaarIcons.copy,
                  size: MekaarSizes.iconSm,
                  color: MekaarColors.textSecondaryOf(context),
                ),
                tooltip: copyTooltip,
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(
                  minWidth: MekaarSizes.touchTargetMin,
                  minHeight: MekaarSizes.touchTargetMin,
                ),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: fingerprint));
                  if (context.mounted) {
                    MekaarSnackbar.info(context, 'Sidik jari disalin');
                  }
                },
              ),
          ],
        ),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: SelectableText(
            formatted,
            style: MekaarTypography.monoMD.copyWith(
              fontSize: 12,
              letterSpacing: 0.6,
              height: 1.45,
              color: effectiveColor,
            ),
          ),
        ),
      ],
    );
  }
}

class _V1FingerprintVerificationSheetBody extends StatefulWidget {
  final String peerFingerprint;
  final String ed25519Fingerprint;
  final bool isVerified;
  final bool hasChanged;
  final OwnIdentityFingerprintStatus ownStatus;
  final Future<void> Function()? onVerify;
  final Future<void> Function()? onRevoke;
  final Future<void> Function()? onResolveOwnConflict;

  const _V1FingerprintVerificationSheetBody({
    required this.peerFingerprint,
    required this.ed25519Fingerprint,
    required this.isVerified,
    required this.hasChanged,
    required this.ownStatus,
    this.onVerify,
    this.onRevoke,
    this.onResolveOwnConflict,
  });

  @override
  State<_V1FingerprintVerificationSheetBody> createState() =>
      _V1FingerprintVerificationSheetBodyState();
}

class _V1FingerprintVerificationSheetBodyState
    extends State<_V1FingerprintVerificationSheetBody> {
  bool _showEd25519 = false;

  @override
  Widget build(BuildContext context) {
    final hasConflictAction =
        widget.ownStatus.isConflict && widget.onResolveOwnConflict != null;
    final hasRevokeAction =
        !hasConflictAction && widget.isVerified && widget.onRevoke != null;
    final hasVerifyAction =
        !hasConflictAction && !widget.isVerified && widget.onVerify != null;
    final hasFooterAction =
        hasConflictAction || hasRevokeAction || hasVerifyAction;

    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.hasChanged
                        ? 'Cocokkan sidik jari ini dengan perangkat lawan bicara sebelum menandai terverifikasi. Kunci keamanan lawan berubah — pastikan cocok sebelum memverifikasi ulang.'
                        : 'Cocokkan sidik jari ini dengan perangkat lawan bicara sebelum menandai terverifikasi.',
                    style: MekaarTypography.bodySM.copyWith(
                      color: widget.hasChanged
                          ? MekaarColors.warnAmber
                          : MekaarColors.textSecondaryOf(context),
                    ),
                  ),
                  const SizedBox(height: MekaarSpacing.md),
                  if (widget.peerFingerprint.isNotEmpty) ...[
                    CustomCard(
                      padding: const EdgeInsets.all(MekaarSpacing.md),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Wrap(
                            spacing: MekaarSpacing.sm,
                            runSpacing: MekaarSpacing.xs,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                'Sidik Jari Lawan Bicara',
                                style: MekaarTypography.labelLG.copyWith(
                                  color: MekaarColors.textPrimaryOf(context),
                                ),
                              ),
                              MekaarBadge(
                                label: widget.isVerified
                                    ? 'Terverifikasi'
                                    : (widget.hasChanged
                                          ? 'Kunci Keamanan Berubah'
                                          : 'Belum Diverifikasi'),
                                color: widget.isVerified
                                    ? MekaarColors.safeTextOf(context)
                                    : (widget.hasChanged
                                          ? MekaarColors.warnAmber
                                          : MekaarColors.textMutedOf(context)),
                                icon: widget.isVerified
                                    ? SolarIconsBold.verifiedCheck
                                    : (widget.hasChanged
                                          ? SolarIconsOutline.dangerTriangle
                                          : SolarIconsOutline.shieldCheck),
                              ),
                            ],
                          ),
                          const SizedBox(height: MekaarSpacing.xs),
                          _FingerprintGridBlock(
                            label: 'Kunci Sesi (X25519)',
                            fingerprint: widget.peerFingerprint,
                            copyTooltip: 'Salin sidik jari lawan bicara',
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: MekaarSpacing.sm),
                  ],
                  if (widget.ownStatus.localFingerprint.isNotEmpty) ...[
                    SafetyNumberSheet.buildOwnFingerprintComparisonCard(
                      context,
                      status: widget.ownStatus.status,
                      localFingerprint: widget.ownStatus.localFingerprint,
                      serverFingerprint: widget.ownStatus.serverFingerprint,
                    ),
                    const SizedBox(height: MekaarSpacing.sm),
                  ],
                  if (widget.ed25519Fingerprint.isNotEmpty) ...[
                    CustomCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: MekaarSpacing.md,
                        vertical: MekaarSpacing.xs,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Semantics(
                            button: true,
                            expanded: _showEd25519,
                            child: InkWell(
                              borderRadius:
                                  BorderRadius.circular(MekaarRadius.sm),
                              onTap: () => setState(
                                () => _showEd25519 = !_showEd25519,
                              ),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  minHeight: MekaarSizes.touchTargetMin,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Identitas Grup (Ed25519)',
                                        style: MekaarTypography.labelLG.copyWith(
                                          color: MekaarColors.textPrimaryOf(
                                            context,
                                          ),
                                        ),
                                      ),
                                    ),
                                    Icon(
                                      _showEd25519
                                          ? SolarIconsOutline.altArrowUp
                                          : SolarIconsOutline.altArrowDown,
                                      size: MekaarSizes.iconMd,
                                      color: MekaarColors.textSecondaryOf(
                                        context,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          if (_showEd25519) ...[
                            const SizedBox(height: MekaarSpacing.xs),
                            _FingerprintGridBlock(
                              label: 'Kunci Tanda Tangan Grup',
                              fingerprint: widget.ed25519Fingerprint,
                              copyTooltip: 'Salin identitas grup Ed25519',
                            ),
                            const SizedBox(height: MekaarSpacing.sm),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: MekaarSpacing.sm),
                  ],
                ],
              ),
            ),
          ),
          if (hasFooterAction) ...[
            Divider(
              height: 1,
              thickness: 1,
              color: MekaarColors.dividerOf(context).withValues(alpha: 0.5),
            ),
            const SizedBox(height: MekaarSpacing.sm),
            if (hasConflictAction)
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(
                    double.infinity,
                    MekaarSizes.touchTargetMin,
                  ),
                ),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await widget.onResolveOwnConflict!();
                },
                child: const Text('Selesaikan Konflik'),
              )
            else if (hasVerifyAction)
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(
                    double.infinity,
                    MekaarSizes.touchTargetMin,
                  ),
                ),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await widget.onVerify!();
                },
                child: Text(
                  widget.hasChanged
                      ? 'Verifikasi Ulang'
                      : 'Tandai Terverifikasi',
                ),
              )
            else if (hasRevokeAction)
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: MekaarColors.sosCoral,
                  minimumSize: const Size(
                    double.infinity,
                    MekaarSizes.touchTargetMin,
                  ),
                ),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await widget.onRevoke!();
                },
                child: const Text('Cabut Verifikasi'),
              ),
          ],
        ],
      ),
    );
  }
}
