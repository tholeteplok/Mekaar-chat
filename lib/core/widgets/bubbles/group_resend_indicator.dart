import 'package:flutter/material.dart';

import '../../constants/colors.dart';
import '../../constants/dimensions.dart';
import '../../constants/icons.dart';
import '../../constants/typography.dart';
import '../../utils/group_resend_marker_resolver.dart';

/// Penanda sistem kecil yang menempel di bawah pesan asli grup ketika ada
/// permintaan kirim ulang (Opsi A — pola WhatsApp/Signal, tanpa bubble
/// permintaan menetap).
class GroupResendIndicator extends StatelessWidget {
  final GroupResendMarkerState state;
  final bool isMe;
  final double leftIndent;
  final VoidCallback? onApproveResend;
  final String? fontFamily;

  const GroupResendIndicator({
    super.key,
    required this.state,
    required this.isMe,
    this.leftIndent = 0.0,
    this.onApproveResend,
    this.fontFamily,
  });

  @override
  Widget build(BuildContext context) {
    final mutedColor = MekaarColors.textMutedOf(context);
    final effectiveFamily = fontFamily ?? MekaarTypography.fontFamily;
    final canTapApprove = state.canApprove && onApproveResend != null;

    final String statusText;
    final IconData iconData;
    switch (state.role) {
      case GroupResendMarkerRole.senderActionable:
        statusText = 'Diminta kirim ulang';
        iconData = MekaarIcons.restart;
        break;
      case GroupResendMarkerRole.senderUnavailable:
        statusText = 'Diminta kirim ulang';
        iconData = MekaarIcons.timer;
        break;
      case GroupResendMarkerRole.requesterPending:
        statusText = 'Permintaan kirim ulang sudah dikirim';
        iconData = MekaarIcons.timer;
        break;
      case GroupResendMarkerRole.observerWaiting:
        statusText = 'Menunggu pengirim mengirim ulang';
        iconData = MekaarIcons.timer;
        break;
    }

    return Padding(
      key: ValueKey('group_resend_indicator_${state.originalMessageId}'),
      padding: EdgeInsets.only(
        left: MekaarSpacing.md + (isMe ? 0.0 : leftIndent),
        right: MekaarSpacing.md,
        top: 2,
        bottom: 4,
      ),
      child: Align(
        alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: MekaarSpacing.xs,
          runSpacing: 2,
          children: [
            Icon(iconData, size: 13, color: mutedColor),
            Text(
              statusText,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: mutedColor,
                fontFamily: effectiveFamily,
              ),
            ),
            if (canTapApprove) ...[
              Text(
                '·',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: mutedColor,
                  fontFamily: effectiveFamily,
                ),
              ),
              Semantics(
                button: true,
                excludeSemantics: true,
                label: 'Kirim ulang pesan asli sebagai pesan baru',
                onTap: onApproveResend,
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                    onTap: onApproveResend,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Text(
                        'Kirim ulang pesan',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: MekaarColors.primary,
                          fontFamily: effectiveFamily,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
