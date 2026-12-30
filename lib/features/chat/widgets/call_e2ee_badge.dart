import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/call_e2ee_helper.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_toggle_controls.dart';

/// Status visual & semantik lencana keamanan panggilan Gelombang 4.
enum CallE2eeBadgeMode {
  preparing,
  authenticatedVerified,
  authenticatedUnverified,
  legacyUnauthenticated,
}

/// Lencana interaktif E2EE berbasis **8 emoji** (56 bit) untuk memverifikasi
/// keamanan panggilan WebRTC (Gelombang 4).
class CallE2eeBadge extends StatelessWidget {
  final String callId;
  final String myUserId;
  final String remoteUserId;
  final String chatName;
  final String? sdpFingerprint;
  final CallE2eeBadgeMode? modeOverride;
  final List<String>? sasEmojisOverride;
  final bool showKeyChangeWarning;
  final String? Function()? diagnosticsSummaryBuilder;
  final bool? isCallDataSaverEnabled;
  final ValueChanged<bool>? onToggleCallDataSaver;

  const CallE2eeBadge({
    super.key,
    required this.callId,
    required this.myUserId,
    required this.remoteUserId,
    required this.chatName,
    this.sdpFingerprint,
    this.modeOverride,
    this.sasEmojisOverride,
    this.showKeyChangeWarning = false,
    this.diagnosticsSummaryBuilder,
    this.isCallDataSaverEnabled,
    this.onToggleCallDataSaver,
  });

  static const String copyAuthenticatedVerified =
      'Identitas terverifikasi. Emoji sama di kedua layar = kunci panggilan cocok.';
  static const String copyAuthenticatedUnverified =
      'Panggilan terenkripsi, identitas belum terverifikasi. Emoji sama di kedua layar = kunci panggilan cocok.';
  static const String copyLegacyUnauthenticated =
      'Panggilan terenkripsi, identitas belum terotentikasi. Emoji hanya membandingkan kunci DTLS.';
  static const String copyPreparing = 'Menyiapkan enkripsi panggilan…';

  static String descriptionForMode(CallE2eeBadgeMode mode) {
    switch (mode) {
      case CallE2eeBadgeMode.authenticatedVerified:
        return copyAuthenticatedVerified;
      case CallE2eeBadgeMode.authenticatedUnverified:
        return copyAuthenticatedUnverified;
      case CallE2eeBadgeMode.legacyUnauthenticated:
        return copyLegacyUnauthenticated;
      case CallE2eeBadgeMode.preparing:
        return copyPreparing;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasBoundFingerprint =
        sdpFingerprint != null && sdpFingerprint!.trim().isNotEmpty;
    final hasOverrideEmojis =
        sasEmojisOverride != null && sasEmojisOverride!.length == 8;
    final isReady = hasOverrideEmojis || hasBoundFingerprint;

    final effectiveMode = modeOverride ??
        (isReady
            ? CallE2eeBadgeMode.legacyUnauthenticated
            : CallE2eeBadgeMode.preparing);

    final emojis = !isReady || effectiveMode == CallE2eeBadgeMode.preparing
        ? const <String>[]
        : (hasOverrideEmojis
            ? sasEmojisOverride!
            : CallE2eeHelper.getCallEmojis(
                callId: callId,
                userId1: myUserId,
                userId2: remoteUserId,
                sdpFingerprint: sdpFingerprint,
              ));

    final showEmojis =
        emojis.length == 8 && effectiveMode != CallE2eeBadgeMode.preparing;
    final statusColor =
        effectiveMode == CallE2eeBadgeMode.authenticatedVerified
            ? MekaarColors.safeTeal
            : MekaarColors.stealthWarning;
    final description = descriptionForMode(effectiveMode);
    final semanticsLabel = showEmojis
        ? '$description ${emojis.join(' ')}'
        : 'Menyiapkan enkripsi end-to-end panggilan';

    return Semantics(
      label: semanticsLabel,
      button: true,
      excludeSemantics: true,
      onTap: () => _showE2eeModal(context, emojis, effectiveMode, statusColor),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () =>
              _showE2eeModal(context, emojis, effectiveMode, statusColor),
          borderRadius: BorderRadius.circular(18),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.15),
                    width: 1.0,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      MekaarIcons.encrypted,
                      size: 13,
                      color: statusColor,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        showEmojis ? emojis.join(' ') : 'Menyiapkan...',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: showEmojis
                            ? const TextStyle(
                                fontSize: 12.5,
                                letterSpacing: 1.0,
                              )
                            : const TextStyle(
                                fontSize: 11.5,
                                color: Colors.white70,
                                fontWeight: FontWeight.w500,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showE2eeModal(
    BuildContext context,
    List<String> emojis,
    CallE2eeBadgeMode mode,
    Color statusColor,
  ) {
    final showEmojis =
        emojis.length == 8 && mode != CallE2eeBadgeMode.preparing;
    HapticService.trigger(MekaarHapticIntent.selection);
    MekaarBottomSheet.show(
      context: context,
      title: 'Enkripsi End-to-End Panggilan',
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  MekaarIcons.shield,
                  size: 40,
                  color: statusColor,
                ),
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: MekaarColors.surfaceOf(ctx),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: MekaarColors.dividerOf(ctx),
                    width: 1,
                  ),
                ),
                child: showEmojis
                    ? Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          for (final emoji in emojis)
                            Text(
                              emoji,
                              style: const TextStyle(fontSize: 28),
                            ),
                        ],
                      )
                    : Text(
                        'Menunggu pertukaran kunci DTLS...',
                        textAlign: TextAlign.center,
                        style: MekaarTypography.bodySM.copyWith(
                          color: MekaarColors.textSecondaryOf(ctx),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
              if (showKeyChangeWarning) ...[
                const SizedBox(height: 12),
                Text(
                  'Kunci identitas berubah dari catatan sebelumnya (belum terverifikasi).',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.stealthWarning,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Text(
                descriptionForMode(mode),
                textAlign: TextAlign.center,
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(ctx),
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 24),
              if (onToggleCallDataSaver != null) ...[
                Builder(
                  builder: (switchCtx) {
                    var currentEnabled = isCallDataSaverEnabled ?? false;
                    return StatefulBuilder(
                      builder: (innerCtx, setLocalState) {
                        return Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: MekaarSpacing.md,
                            vertical: MekaarSpacing.sm,
                          ),
                          decoration: BoxDecoration(
                            color: MekaarColors.surfaceOf(innerCtx),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: MekaarColors.dividerOf(innerCtx),
                              width: 1,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                MekaarIcons.dataSaver,
                                size: 20,
                                color: currentEnabled
                                    ? MekaarColors.safeTeal
                                    : MekaarColors.textSecondaryOf(innerCtx),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Hemat data panggilan ini',
                                      style: MekaarTypography.bodySM.copyWith(
                                        color:
                                            MekaarColors.textPrimaryOf(innerCtx),
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      'Batasi video hingga 250 kbps dua arah. Suara tetap prioritas.',
                                      style: MekaarTypography.caption.copyWith(
                                        color: MekaarColors.textSecondaryOf(
                                          innerCtx,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              MekaarSwitchControl(
                                key: const Key('call_sheet_data_saver_switch'),
                                semanticLabel: 'Mode hemat data panggilan',
                                value: currentEnabled,
                                onChanged: (next) {
                                  setLocalState(() => currentEnabled = next);
                                  onToggleCallDataSaver?.call(next);
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                ),
                const SizedBox(height: 12),
              ],
              if (diagnosticsSummaryBuilder != null) ...[
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const Key('call_copy_diagnostics_button'),
                    onPressed: () async {
                      final summary = diagnosticsSummaryBuilder?.call() ?? '';
                      if (summary.isEmpty) return;
                      await Clipboard.setData(ClipboardData(text: summary));
                      if (ctx.mounted) {
                        MekaarSnackbar.info(
                          ctx,
                          'Diagnostik panggilan disalin (tanpa IP & media).',
                        );
                      }
                    },
                    icon: const Icon(MekaarIcons.copy, size: 18),
                    label: const Text('Salin diagnostik panggilan'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: MekaarColors.textPrimaryOf(ctx),
                      side: BorderSide(color: MekaarColors.dividerOf(ctx)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.brandPrimary,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: const Text(
                    'Mengerti',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }
}
