import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../providers/sos_provider.dart';

/// EmergencyActiveBanner — Banner keadaan SOS aktif sentral persisten yang dipasang
/// di [ChatListScreen] (tepat di atas [GuardianSOSAlertBanner]) saat SOS sedang aktif
/// atau tertunda offline (jalan kembali ke layar aktif, bukan pemicu SOS baru).
///
/// Senyap total pada mode decoy/duress, menyediakan tombol Buka ke layar penuh SOS
/// serta tombol Nonaktifkan berkontras tinggi yang mewajibkan verifikasi PIN 6-digit.
class EmergencyActiveBanner extends ConsumerWidget {
  final EdgeInsetsGeometry padding;

  const EmergencyActiveBanner({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sosState = ref.watch(sosProvider);
    final isActive = sosState.status == SOSStatus.active;
    final isQueued = sosState.status == SOSStatus.queuedOffline;
    final showNotice = sosState.status == SOSStatus.idle &&
        (sosState.endedByServer || sosState.queueExpiredNotice);

    if (!isActive && !isQueued && !showNotice) {
      return const SizedBox.shrink();
    }

    if (showNotice) {
      final isAutoEnded =
          sosState.serverEndedReason?.startsWith('auto_ended') == true;
      final noticeTitle = sosState.endedByServer
          ? (isAutoEnded ? 'SOS Berakhir Otomatis' : 'SOS Diakhiri di Server')
          : 'Permintaan SOS Kedaluwarsa';
      final noticeBody = sosState.message ??
          (sosState.endedByServer
              ? 'Sesi darurat sudah ditutup oleh server.'
              : 'Permintaan SOS offline melewati batas 30 menit dan tidak dikirim.');
      return Padding(
        padding: padding,
        child: MekaarBanner(
          color: sosState.endedByServer
              ? MekaarColors.warning
              : MekaarColors.info,
          margin: EdgeInsets.zero,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          icon: sosState.endedByServer
              ? SolarIconsBold.danger
              : SolarIconsBold.infoCircle,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                noticeTitle,
                style: MekaarTypography.labelLG.copyWith(
                  color: MekaarColors.textPrimaryOf(context),
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                noticeBody,
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(context),
                ),
              ),
            ],
          ),
          action: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (sosState.endedByServer)
                TextButton(
                  onPressed: () {
                    Navigator.of(context).pushNamed(AppRoutes.sosActive);
                  },
                  child: const Text('Buka'),
                ),
              TextButton(
                onPressed: () {
                  ref.read(sosProvider.notifier).dismissSosNotice();
                },
                child: const Text('Tutup'),
              ),
            ],
          ),
        ),
      );
    }

    final title = isQueued ? 'SOS Tertunda Offline' : 'Mode Darurat SOS Aktif';
    final streamInfo = isQueued
        ? 'Menunggu sinyal untuk dikirim ke server'
        : [
            sosState.isGpsStreaming ? 'GPS Aktif' : 'GPS Mati',
            sosState.isAudioStreaming ? 'Audio Merekam' : 'Audio Mati',
            if (sosState.isVideoStreaming) 'Video Aktif',
          ].join(' • ');

    return Padding(
      padding: padding,
      child: MekaarBanner(
        color: MekaarColors.sosDeep,
        isSolid: true,
        margin: EdgeInsets.zero,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        icon: isQueued ? SolarIconsBold.cloudUpload : SolarIconsBold.danger,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: MekaarTypography.labelLG.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              streamInfo,
              style: MekaarTypography.bodySM.copyWith(
                color: Colors.white,
                fontSize: 11,
              ),
            ),
          ],
        ),
        action: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Tombol Buka Layar Penuh SOS
            Semantics(
              button: true,
              excludeSemantics: true,
              label: 'Buka layar darurat SOS',
              onTap: () {
                HapticService.trigger(MekaarHapticIntent.selection);
                Navigator.pushNamed(context, AppRoutes.sosActive);
              },
              child: InkWell(
                onTap: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  Navigator.pushNamed(context, AppRoutes.sosActive);
                },
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                child: Container(
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.4),
                    ),
                  ),
                  child: const Text(
                    'Buka',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // Tombol Nonaktifkan SOS (Solid White, BUKAN MERAH, dengan PIN)
            Semantics(
              button: true,
              excludeSemantics: true,
              label: isQueued
                  ? 'Batalkan SOS tertunda'
                  : 'Akhiri mode darurat SOS',
              onTap: () async {
                HapticService.trigger(MekaarHapticIntent.selection);
                final pinVerified = await MekaarPinVerificationSheet.verify(
                  context,
                  title: isQueued
                      ? 'Batalkan SOS Tertunda'
                      : 'Nonaktifkan Mode Darurat',
                  subtitle:
                      'Masukkan 6 digit PIN untuk menghentikan pelacakan SOS',
                );

                if (pinVerified == true && context.mounted) {
                  await ref.read(sosProvider.notifier).endSOS();
                  HapticService.trigger(MekaarHapticIntent.success);
                  if (!context.mounted) return;
                  MekaarSnackbar.info(
                    context,
                    isQueued
                        ? 'SOS tertunda berhasil dibatalkan'
                        : 'Mode Darurat telah dinonaktifkan',
                  );
                }
              },
              child: InkWell(
                onTap: () async {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  final pinVerified = await MekaarPinVerificationSheet.verify(
                    context,
                    title: isQueued
                        ? 'Batalkan SOS Tertunda'
                        : 'Nonaktifkan Mode Darurat',
                    subtitle:
                        'Masukkan 6 digit PIN untuk menghentikan pelacakan SOS',
                  );

                  if (pinVerified == true && context.mounted) {
                    await ref.read(sosProvider.notifier).endSOS();
                    HapticService.trigger(MekaarHapticIntent.success);
                    if (!context.mounted) return;
                    MekaarSnackbar.info(
                      context,
                      isQueued
                          ? 'SOS tertunda berhasil dibatalkan'
                          : 'Mode Darurat telah dinonaktifkan',
                    );
                  }
                },
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                child: Container(
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.white, // BUKAN MERAH — Putih solid kontras tinggi
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.2),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        SolarIconsBold.lock,
                        color: MekaarColors.darkBlue,
                        size: 14,
                      ),
                      SizedBox(width: 4),
                      Text(
                        'Akhiri',
                        style: TextStyle(
                          color: MekaarColors.darkBlue,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
