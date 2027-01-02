import 'dart:async';

import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_glass_blur_container.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../providers/e2ee_room_status_provider.dart';

/// Floating security pill chip placed right above the [ChatComposer]
/// in the thumb-zone. Provides contextual feedback for E2EE key status
/// and direct action triggers without obstructing the chat history.
class E2eeSecurityChip extends StatefulWidget {
  final E2eeRoomStatus status;
  final VoidCallback? onRetry;
  final VoidCallback? onRestore;
  final VoidCallback? onShowSafetyNumber;
  final Duration? autoDismissDelay;
  final bool isPeerVerified;

  const E2eeSecurityChip({
    super.key,
    required this.status,
    this.onRetry,
    this.onRestore,
    this.onShowSafetyNumber,
    this.autoDismissDelay,
    this.isPeerVerified = false,
  });

  @override
  State<E2eeSecurityChip> createState() => _E2eeSecurityChipState();
}

class _E2eeSecurityChipState extends State<E2eeSecurityChip>
    with SingleTickerProviderStateMixin {
  bool _dismissed = false;
  Timer? _dismissTimer;

  @override
  void initState() {
    super.initState();
    _evaluateDismissState();
  }

  @override
  void didUpdateWidget(E2eeSecurityChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.status != oldWidget.status ||
        widget.autoDismissDelay != oldWidget.autoDismissDelay) {
      if (widget.autoDismissDelay == null ||
          (widget.status != E2eeRoomStatus.ready &&
              widget.status != E2eeRoomStatus.groupE2eeReady &&
              widget.status != E2eeRoomStatus.v2Ready)) {
        _dismissTimer?.cancel();
        _dismissed = false;
      }
      _evaluateDismissState();
    }
  }

  void _evaluateDismissState() {
    final delay = widget.autoDismissDelay;
    if (delay == null) {
      _dismissTimer?.cancel();
      _dismissed = false;
      return;
    }
    if (widget.status == E2eeRoomStatus.ready ||
        widget.status == E2eeRoomStatus.groupE2eeReady ||
        widget.status == E2eeRoomStatus.v2Ready) {
      _dismissTimer?.cancel();
      if (delay == Duration.zero) {
        _dismissed = true;
        return;
      }
      _dismissTimer = Timer(delay, () {
        if (mounted) {
          setState(() => _dismissed = true);
        }
      });
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final IconData iconData;
    final Color accentColor;
    final String message;
    final bool showSpinner;
    Widget? actionWidget;
    VoidCallback? chipTapAction;

    switch (widget.status) {
      case E2eeRoomStatus.preparing:
        iconData = SolarIconsOutline.lockKeyhole;
        accentColor = MekaarColors.frostedAccentOf(context);
        message = MekaarCopy.e2eeInitializingBanner;
        showSpinner = true;
        break;

      case E2eeRoomStatus.negotiating:
        iconData = SolarIconsOutline.lockKeyhole;
        accentColor = MekaarColors.frostedAccentOf(context);
        message = MekaarCopy.e2eeInitializingBanner;
        showSpinner = true;
        break;

      case E2eeRoomStatus.peerMissingKey:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Kunci penerima belum aktif (Pesan ditahan)';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.v1IdentityConflict:
        iconData = SolarIconsBold.shieldWarning;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Konflik kunci perangkat (Pengiriman ditahan)';
        showSpinner = false;
        final conflictAction = widget.onRestore ?? widget.onRetry;
        if (conflictAction != null) {
          actionWidget = _buildActionButton(
            label: 'Tinjau',
            icon: SolarIconsOutline.shieldCheck,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              conflictAction();
            },
          );
        }
        break;

      case E2eeRoomStatus.v1PublishPending:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Menyinkronkan kunci perangkat ke server';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.v1IdentityUnconfirmed:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Status kunci perangkat belum terkonfirmasi';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.v1StorageUnavailable:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Penyimpanan kunci perangkat belum siap';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.ready:
        iconData = SolarIconsBold.checkCircle;
        accentColor = MekaarColors.frostedSafeOf(context);
        message = 'Obrolan Terenkripsi';
        showSpinner = false;
        break;

      case E2eeRoomStatus.groupE2eeReady:
        iconData = SolarIconsBold.lockKeyhole;
        accentColor = MekaarColors.frostedSafeOf(context);
        message = 'Grup Terenkripsi E2EE';
        showSpinner = false;
        break;

      case E2eeRoomStatus.groupServerEncrypted:
        iconData = SolarIconsOutline.shieldWarning;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Belum E2EE (Standar)';
        showSpinner = false;
        break;

      case E2eeRoomStatus.v2Ready:
        iconData = SolarIconsBold.shieldCheck;
        accentColor = MekaarColors.frostedSafeOf(context);
        message = 'Terenkripsi PQC + Ratchet (v2)';
        showSpinner = false;
        chipTapAction = widget.onShowSafetyNumber;
        break;

      case E2eeRoomStatus.v2ReadyFallback:
        iconData = SolarIconsBold.shieldCheck;
        accentColor = MekaarColors.frostedSafeOf(context);
        message = 'Terenkripsi PQC + Ratchet (v2 • Kunci Cadangan)';
        showSpinner = false;
        chipTapAction = widget.onShowSafetyNumber;
        break;

      case E2eeRoomStatus.v2Preparing:
        iconData = SolarIconsOutline.lockKeyhole;
        accentColor = MekaarColors.frostedAccentOf(context);
        message = 'Menyiapkan enkripsi v2...';
        showSpinner = true;
        break;

      case E2eeRoomStatus.v2BootstrapFailed:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Inisialisasi enkripsi v2 gagal';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.v2IdentityFrozen:
        iconData = SolarIconsBold.shieldWarning;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = widget.isPeerVerified
            ? 'Kunci terverifikasi berubah (Pengiriman dibekukan)'
            : 'Kunci keamanan berubah (Pengiriman dibekukan)';
        showSpinner = false;
        final reviewCb = widget.onShowSafetyNumber ?? widget.onRetry;
        if (reviewCb != null) {
          actionWidget = _buildActionButton(
            label: 'Tinjau',
            icon: SolarIconsOutline.shieldCheck,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              reviewCb();
            },
          );
        }
        break;

      case E2eeRoomStatus.groupV2Blocked:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Pengiriman grup v2 ditahan sementara';
        showSpinner = false;
        break;

      case E2eeRoomStatus.v2DowngradeBlocked:
        iconData = SolarIconsOutline.dangerTriangle;
        accentColor = MekaarColors.frostedWarnOf(context);
        message = 'Enkripsi v2 terkunci (tidak turun ke v1)';
        showSpinner = false;
        if (ProtocolV2Service.instance.isEnabled && widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: SolarIconsOutline.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;

      case E2eeRoomStatus.v2PendingApproval:
        iconData = MekaarIcons.timer;
        accentColor = MekaarColors.frostedAccentOf(context);
        message = 'Menunggu persetujuan penerima';
        showSpinner = false;
        if (widget.onRetry != null) {
          actionWidget = _buildActionButton(
            label: 'Coba Lagi',
            icon: MekaarIcons.restart,
            color: accentColor,
            onPressed: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              widget.onRetry!();
            },
          );
        }
        break;
    }

    final surfaceColor = MekaarColors.frostedSurfaceOf(context);
    final borderColor = accentColor.withValues(alpha: 0.35);

    return Semantics(
      liveRegion: !_dismissed,
      container: !_dismissed,
      label: _dismissed ? null : message,
      child: AnimatedSize(
        duration: context.motion(MekaarMotion.normal),
        curve: Curves.easeInOut,
        child: _dismissed
            ? const SizedBox.shrink()
            : Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.md,
              vertical: 4,
            ),
            child: MekaarGlassBlurContainer(
              isFloating: true,
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
              customColor: surfaceColor,
              border: Border.all(color: borderColor, width: 1.2),
              boxShadow: [
                BoxShadow(
                  color: accentColor.withValues(alpha: 0.12),
                  blurRadius: 10,
                  offset: const Offset(0, 2),
                ),
              ],
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: chipTapAction,
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  child: AnimatedContainer(
                    duration: context.motion(MekaarMotion.counter),
                    curve: Curves.easeInOut,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showSpinner) ...[
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            value: context.reduceMotion ? 0.8 : null,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(accentColor),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ] else ...[
                        Icon(iconData, size: 15, color: accentColor),
                        const SizedBox(width: 6),
                      ],
                      Flexible(
                        flex: 3,
                        child: Text(
                          message,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: MekaarTypography.caption.copyWith(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                      ),
                      if (actionWidget != null) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          flex: 2,
                          child: actionWidget,
                        ),
                      ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActionButton({
    required String label,
    required IconData icon,
    required Color color,
    required VoidCallback onPressed,
  }) {
    final fgInk = MekaarColors.pickContrastingInk(
      color,
      null,
      Colors.white,
      MekaarColors.nearBlackInk,
    );
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: label,
      onTap: onPressed,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(MekaarRadius.pill),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(MekaarRadius.pill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14, color: fgInk),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.caption.copyWith(
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                        color: fgInk,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
