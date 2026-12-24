import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/typography.dart';
import '../services/haptic_service.dart';
import 'mekaar_snackbar.dart';

/// Seksi terpusat "TENTANG" / "BIO / TENTANG" dengan dukungan expand/collapse,
/// tombol Salin, serta tombol Ubah khusus pemilik izin (read & write vs read-only).
class MekaarAboutSection extends StatefulWidget {
  final String title;
  final String? text;
  final String emptyPlaceholder;
  final bool canEdit;
  final VoidCallback? onEdit;
  final bool collapsible;
  final int collapsedMaxLines;
  final String copiedMessage;

  const MekaarAboutSection({
    super.key,
    required this.title,
    this.text,
    this.emptyPlaceholder = 'Belum ada informasi.',
    this.canEdit = false,
    this.onEdit,
    this.collapsible = true,
    this.collapsedMaxLines = 3,
    this.copiedMessage = 'Berhasil disalin.',
  });

  @override
  State<MekaarAboutSection> createState() => _MekaarAboutSectionState();
}

class _MekaarAboutSectionState extends State<MekaarAboutSection> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    final trimmed = widget.text?.trim() ?? '';
    final hasText = trimmed.isNotEmpty;
    final bodyStyle = MekaarTypography.bodyMD.copyWith(
      color: hasText
          ? MekaarColors.textPrimaryOf(context)
          : MekaarColors.textMutedOf(context),
      fontStyle: hasText ? FontStyle.normal : FontStyle.italic,
      height: 1.4,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              widget.title,
              style: MekaarTypography.caption.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: 0.8,
                color: MekaarColors.textMutedOf(context),
              ),
            ),
            const Spacer(),
            if (hasText)
              InkWell(
                key: const ValueKey('about_section_copy_button'),
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: trimmed));
                  HapticService.trigger(MekaarHapticIntent.selection);
                  MekaarSnackbar.success(context, widget.copiedMessage);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.xs,
                    vertical: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        SolarIconsOutline.copy,
                        size: 13,
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Salin',
                        style: MekaarTypography.caption.copyWith(
                          fontWeight: FontWeight.w600,
                          color: MekaarColors.textSecondaryOf(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (widget.canEdit && widget.onEdit != null) ...[
              const SizedBox(width: MekaarSpacing.xs),
              InkWell(
                key: const ValueKey('about_section_edit_button'),
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                onTap: widget.onEdit,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.xs,
                    vertical: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        SolarIconsOutline.pen,
                        size: 13,
                        color: MekaarColors.accentTextOf(context),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Ubah',
                        style: MekaarTypography.caption.copyWith(
                          fontWeight: FontWeight.w600,
                          color: MekaarColors.accentTextOf(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: MekaarSpacing.xs),
        if (!hasText)
          Text(widget.emptyPlaceholder, style: bodyStyle)
        else if (!widget.collapsible)
          SelectableText(trimmed, style: bodyStyle)
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final painter = TextPainter(
                text: TextSpan(text: trimmed, style: bodyStyle),
                maxLines: widget.collapsedMaxLines,
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
              )..layout(maxWidth: constraints.maxWidth);
              final isOverflowing = painter.didExceedMaxLines;

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_isExpanded || !isOverflowing)
                    SelectableText(trimmed, style: bodyStyle)
                  else
                    Text(
                      trimmed,
                      maxLines: widget.collapsedMaxLines,
                      overflow: TextOverflow.ellipsis,
                      style: bodyStyle,
                    ),
                  if (isOverflowing) ...[
                    const SizedBox(height: 4),
                    InkWell(
                      key: const ValueKey('about_section_toggle_button'),
                      borderRadius: BorderRadius.circular(MekaarRadius.sm),
                      onTap: () => setState(() => _isExpanded = !_isExpanded),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          _isExpanded ? 'Sembunyikan' : 'Lihat selengkapnya',
                          style: MekaarTypography.caption.copyWith(
                            fontWeight: FontWeight.w600,
                            color: MekaarColors.accentTextOf(context),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
      ],
    );
  }
}
