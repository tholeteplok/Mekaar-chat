import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/call_e2ee_helper.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';

/// Lencana interaktif E2EE (End-to-End Encryption) bergaya 4 emoji ala Telegram
/// untuk memverifikasi keamanan dan integritas panggilan WebRTC.
class CallE2eeBadge extends StatelessWidget {
  final String callId;
  final String myUserId;
  final String remoteUserId;
  final String chatName;
  final String? sdpFingerprint;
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
    this.diagnosticsSummaryBuilder,
    this.isCallDataSaverEnabled,
    this.onToggleCallDataSaver,
  });

  @override
  Widget build(BuildContext context) {
    final hasBoundFingerprint =
        sdpFingerprint != null && sdpFingerprint!.trim().isNotEmpty;
    final emojis = hasBoundFingerprint
        ? CallE2eeHelper.getCallEmojis(
            callId: callId,
            userId1: myUserId,
            userId2: remoteUserId,
            sdpFingerprint: sdpFingerprint,
          )
        : const <String>[];

    return Semantics(
      label: hasBoundFingerprint
          ? 'Verifikasi enkripsi end-to-end panggilan: ${emojis.join(' ')}'
          : 'Menyiapkan enkripsi end-to-end panggilan',
      button: true,
      excludeSemantics: true,
      onTap: () => _showE2eeModal(context, emojis, hasBoundFingerprint),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => _showE2eeModal(context, emojis, hasBoundFingerprint),
          borderRadius: BorderRadius.circular(16),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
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
                  SolarIconsOutline.lock,
                  size: 13,
                  color: hasBoundFingerprint
                      ? MekaarColors.safeTeal
                      : MekaarColors.stealthWarning,
                ),
                const SizedBox(width: 6),
                Text(
                  hasBoundFingerprint ? emojis.join(' ') : 'Menyiapkan...',
                  style: hasBoundFingerprint
                      ? const TextStyle(
                          fontSize: 13,
                          letterSpacing: 1.5,
                        )
                      : const TextStyle(
                          fontSize: 11.5,
                          color: Colors.white70,
                          fontWeight: FontWeight.w500,
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showE2eeModal(
    BuildContext context,
    List<String> emojis,
    bool hasBoundFingerprint,
  ) {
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
                  color: (hasBoundFingerprint
                          ? MekaarColors.safeTeal
                          : MekaarColors.stealthWarning)
                      .withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  SolarIconsBold.shieldCheck,
                  size: 40,
                  color: hasBoundFingerprint
                      ? MekaarColors.safeTeal
                      : MekaarColors.stealthWarning,
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                decoration: BoxDecoration(
                  color: MekaarColors.surfaceOf(ctx),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: MekaarColors.dividerOf(ctx),
                    width: 1,
                  ),
                ),
                child: hasBoundFingerprint
                    ? Text(
                        emojis.join('   '),
                        style: const TextStyle(
                          fontSize: 32,
                          letterSpacing: 4,
                        ),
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
              const SizedBox(height: 16),
              Text(
                hasBoundFingerprint
                    ? 'Panggilan ini dilindungi enkripsi end-to-end langsung antar-perangkat (WebRTC DTLS-SRTP). '
                        'Keempat emoji di atas diturunkan langsung dari sidik jari sertifikat DTLS kedua perangkat.'
                    : 'Pertukaran kunci enkripsi WebRTC DTLS-SRTP sedang berlangsung. '
                        'Empat emoji verifikasi kriptografis akan muncul segera setelah negosiasi sesi kedua perangkat selesai.',
                textAlign: TextAlign.center,
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(ctx),
                  height: 1.45,
                ),
              ),
              if (hasBoundFingerprint) ...[
                const SizedBox(height: 12),
                Text(
                  'Jika 4 emoji di atas persis sama dengan yang tampil di layar $chatName, kunci sesi media kedua perangkat cocok dan terlindungi dari penyadapan aktif.',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(
                    fontWeight: FontWeight.w600,
                    color: MekaarColors.textPrimaryOf(ctx),
                    height: 1.45,
                  ),
                ),
              ],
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
                            borderRadius: BorderRadius.circular(
                              MekaarRadius.md,
                            ),
                            border: Border.all(
                              color: MekaarColors.dividerOf(innerCtx),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                MekaarIcons.dataSaver,
                                size: 20,
                                color: MekaarColors.guardianTeal,
                              ),
                              const SizedBox(width: MekaarSpacing.sm),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Hemat data panggilan ini',
                                      style: MekaarTypography.bodySM.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: MekaarColors.textPrimaryOf(
                                          innerCtx,
                                        ),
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
                              Switch.adaptive(
                                key: const Key('call_sheet_data_saver_switch'),
                                value: currentEnabled,
                                onChanged: (value) {
                                  HapticService.trigger(
                                    MekaarHapticIntent.selection,
                                  );
                                  setLocalState(() => currentEnabled = value);
                                  onToggleCallDataSaver!(value);
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                ),
                const SizedBox(height: MekaarSpacing.sm),
              ],
              if (diagnosticsSummaryBuilder != null) ...[
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const Key('call_copy_diagnostics_button'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: MekaarColors.textPrimaryOf(ctx),
                      side: BorderSide(color: MekaarColors.dividerOf(ctx)),
                      padding: const EdgeInsets.symmetric(
                        vertical: MekaarSpacing.md,
                        horizontal: MekaarSpacing.md,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.md),
                      ),
                    ),
                    onPressed: () async {
                      final report = diagnosticsSummaryBuilder!();
                      if (report == null || report.trim().isEmpty) {
                        if (ctx.mounted) {
                          MekaarSnackbar.info(
                            ctx,
                            'Statistik panggilan belum tersedia.',
                          );
                        }
                        return;
                      }
                      await Clipboard.setData(ClipboardData(text: report));
                      HapticService.trigger(MekaarHapticIntent.selection);
                      if (ctx.mounted) {
                        MekaarSnackbar.success(
                          ctx,
                          'Diagnostik panggilan disalin (tanpa IP & media).',
                        );
                      }
                    },
                    icon: const Icon(MekaarIcons.copy, size: 18),
                    label: Text(
                      'Salin diagnostik panggilan',
                      style: MekaarTypography.bodySM.copyWith(
                        fontWeight: FontWeight.w600,
                        color: MekaarColors.textPrimaryOf(ctx),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.sm),
              ],
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.primary,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text(
                    'Mengerti',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
  }
}
