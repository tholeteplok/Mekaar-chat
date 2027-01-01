import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../data/services/local_message_database.dart';
import '../providers/sos_provider.dart';

/// Overlay global terpusat untuk menampilkan notice terminal / kedaluwarsa SOS
/// lintas seluruh layar sampai pengguna menekan Tutup (P1-10).
///
/// Senyap total pada mode decoy agar data SOS akun Master tidak bocor.
class SosTerminalNoticeOverlay extends ConsumerWidget {
  final Widget child;

  const SosTerminalNoticeOverlay({super.key, required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sosState = ref.watch(sosProvider);
    final showNotice =
        !LocalMessageDatabase.instance.isDecoy &&
        sosState.status == SOSStatus.idle &&
        (sosState.endedByServer || sosState.queueExpiredNotice);

    if (!showNotice) return child;

    final isAutoEnded =
        sosState.serverEndedReason?.startsWith('auto_ended') == true;
    final noticeTitle = sosState.endedByServer
        ? (isAutoEnded ? 'SOS Berakhir Otomatis' : 'SOS Diakhiri di Server')
        : 'Permintaan SOS Kedaluwarsa';
    final noticeBody = sosState.message ??
        (sosState.endedByServer
            ? 'Sesi darurat sudah ditutup oleh server.'
            : 'Permintaan SOS offline melewati batas 30 menit dan tidak dikirim.');

    return Stack(
      children: [
        child,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.md,
                vertical: MekaarSpacing.xs,
              ),
              child: Material(
                color: Colors.transparent,
                child: MekaarBanner(
                  color: sosState.endedByServer
                      ? MekaarColors.warning
                      : MekaarColors.info,
                  margin: EdgeInsets.zero,
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.sm,
                    vertical: MekaarSpacing.xs,
                  ),
                  icon: sosState.endedByServer
                      ? MekaarIcons.warning
                      : MekaarIcons.info,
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
                      const SizedBox(height: MekaarSpacing.xxs),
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
                            AppNavigator.navigatorKey.currentState
                                ?.pushNamed(AppRoutes.sosActive);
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
              ),
            ),
          ),
        ),
      ],
    );
  }
}
