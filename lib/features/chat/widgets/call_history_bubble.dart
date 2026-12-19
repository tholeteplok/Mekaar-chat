import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/candy_theme_tokens.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/eco_theme_tokens.dart';
import '../../../core/constants/mecha_theme_tokens.dart';
import '../../../core/constants/neuro_theme_tokens.dart';
import '../../../core/constants/pixel_theme_tokens.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/call_history_presenter.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/bubbles/themed_bubble_container.dart';
import '../../../data/models/call_model.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../settings/providers/chat_theme_provider.dart';

/// Kartu berkas riwayat panggilan suara/video di dalam bubble tema chat room.
///
/// Mengikuti pola berkas dalam bubble (tanpa ekor pengirim, sisi konsisten
/// berdasarkan arah panggilan keluar vs masuk, serta panggil balik hanya untuk
/// room/kontak non-vault).
class CallHistoryBubble extends ConsumerWidget {
  final CallModel call;
  final bool isMe;
  final String? currentUserId;
  final String? senderName;
  final bool isVaulted;
  final VoidCallback? onCallBack;
  final bool isSelected;
  final bool isSelectionMode;
  final VoidCallback? onSelectionTap;
  final VoidCallback? onSelectionLongPress;
  final ChatBubbleSpec? bubbleSpec;

  const CallHistoryBubble({
    super.key,
    required this.call,
    required this.isMe,
    this.currentUserId,
    this.senderName,
    this.isVaulted = false,
    this.onCallBack,
    this.isSelected = false,
    this.isSelectionMode = false,
    this.onSelectionTap,
    this.onSelectionLongPress,
    this.bubbleSpec,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDark = MekaarColors.isDarkContext(context);
    final isOutgoing = currentUserId != null
        ? call.callerId == currentUserId
        : isMe;
    final presentation = CallHistoryPresenter.resolve(
      call,
      isOutgoing: isOutgoing,
    );

    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ?? const ChatThemePreference();
    final baseSpec =
        bubbleSpec ??
        ChatPresetResolver.getBubbleSpec(
          ChatPresetResolver.presetOnlyPreference(chatPref),
          context,
          isMe: isOutgoing,
        );

    final isMecha = baseSpec.shapeType == BubbleShapeType.mechaChamfered;
    final isPixel = baseSpec.shapeType == BubbleShapeType.pixelSteppedVoxel;
    final isNeuro = baseSpec.shapeType == BubbleShapeType.neuroClay;
    final isCandy = baseSpec.shapeType == BubbleShapeType.candyRounded;
    final isEco = baseSpec.shapeType == BubbleShapeType.solarLeafBox;
    final effectiveSpec = baseSpec.copyWith(
      contentPadding: const EdgeInsets.all(6),
      tailType: (isMecha || isPixel || isNeuro || isCandy || isEco)
          ? BubbleTailType.none
          : null,
    );

    final cardBg = isMecha
        ? (isOutgoing
              ? (isDark
                    ? MechaThemeTokens.armorWhiteInner
                    : MechaThemeTokens.navyInner)
              : (isDark
                    ? MechaThemeTokens.incomingDarkBg
                    : MechaThemeTokens.armorWhite))
        : isOutgoing
        ? Colors.black.withValues(alpha: 0.12)
        : (isDark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.04));

    final compositedBubbleBg = Color.alphaBlend(
      effectiveSpec.backgroundColor,
      MekaarColors.backgroundOf(context),
    );
    final compositedCardBg = Color.alphaBlend(cardBg, compositedBubbleBg);
    final labelColor = isMecha
        ? (isOutgoing
              ? (isDark
                    ? MechaThemeTokens.slateMuted
                    : MechaThemeTokens.timestampLightOnNavy)
              : (isDark
                    ? MechaThemeTokens.slateSoft
                    : MechaThemeTokens.slateMuted))
        : presentation.resolveLabelColor(
            cardSurfaceBg: compositedCardBg,
            context: context,
          );
    final badgeColors = isMecha && !isOutgoing
        ? (
            badgeBg: isDark
                ? MechaThemeTokens.callIconDarkBg
                : MechaThemeTokens.armorWhiteInner,
            iconColor: MechaThemeTokens.redAccent,
          )
        : isPixel && !isOutgoing
        ? (
            badgeBg: isDark
                ? PixelThemeTokens.plumDark
                : PixelThemeTokens.creamTint,
            iconColor: PixelThemeTokens.callRed,
          )
        : presentation.resolveBadgeColors(
            cardSurfaceBg: compositedCardBg,
            context: context,
          );
    final titleColor = isMecha
        ? (isOutgoing
              ? (isDark ? MechaThemeTokens.navyText : Colors.white)
              : (isDark
                    ? MechaThemeTokens.incomingDarkText
                    : MechaThemeTokens.navyText))
        : MekaarColors.contrastRatio(effectiveSpec.textColor, compositedCardBg) >=
                  4.5
              ? effectiveSpec.textColor
              : MekaarColors.pickContrastingInk(
                  compositedCardBg,
                  null,
                  Colors.white,
                  MekaarColors.nearBlackInk,
                );
    final metaColor = isMecha
        ? labelColor
        : isNeuro
        ? NeuroThemeTokens.timestamp(isDark: isDark, isMe: isOutgoing)
        : isCandy
        ? CandyThemeTokens.timestamp(isDark: isDark, isMe: isOutgoing)
        : isEco
        ? EcoThemeTokens.timestamp(isDark: isDark, isMe: isOutgoing)
        : effectiveSpec.contentScrimColor != null
        ? effectiveSpec.textColor
        : MekaarColors.metaInkFor(compositedBubbleBg);

    final timeStr = DateFormat('HH:mm').format(call.createdAt.toLocal());
    final canCallBack = !isVaulted && onCallBack != null;

    void handleTap() {
      if (isSelectionMode) {
        onSelectionTap?.call();
      } else if (canCallBack) {
        HapticService.trigger(MekaarHapticIntent.selection);
        onCallBack?.call();
      }
    }

    final semanticLabel = isSelectionMode
        ? 'Pilih riwayat panggilan ${presentation.typeLabel}, ${presentation.statusLabel}'
        : canCallBack
        ? '${presentation.typeLabel}, ${presentation.statusLabel}, $timeStr, ketuk untuk memanggil balik'
        : '${presentation.typeLabel}, ${presentation.statusLabel}, $timeStr';

    final maxBubbleWidth = MediaQuery.of(context).size.width * 0.78;
    final innerRow = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            key: const Key('call_history_direction_badge'),
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: badgeColors.badgeBg,
              shape: BoxShape.circle,
            ),
            child: Center(
              child: Icon(
                presentation.directionIcon,
                size: 20,
                color: badgeColors.iconColor,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  presentation.typeLabel,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: titleColor,
                    height: 1.25,
                    fontFamily: effectiveSpec.fontFamily,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      presentation.typeIcon,
                      size: 13,
                      color: labelColor,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        presentation.statusLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: labelColor,
                          fontFamily: effectiveSpec.fontFamily,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      );

    final cardContent = isMecha
        ? ClipPath(
            clipper: const MechaChamferClipper(
              chamfer: MechaThemeTokens.cardInnerChamfer,
            ),
            child: CustomPaint(
              painter: MechaChamferBorderPainter(
                chamfer: MechaThemeTokens.cardInnerChamfer,
                borderColor: isOutgoing
                    ? (isDark
                          ? MechaThemeTokens.armorWhite
                          : MechaThemeTokens.navy)
                    : (isDark
                          ? MechaThemeTokens.slateFrame
                          : MechaThemeTokens.navy),
                fillColor: cardBg,
                topAccentColor: !isOutgoing ? MechaThemeTokens.redAccent : null,
                bottomAccentColor: MechaThemeTokens.redAccent,
                sideAccentColor: !isOutgoing ? MechaThemeTokens.redAccent : null,
              ),
              child: Container(
                key: const Key('call_history_inner_card'),
                constraints: BoxConstraints(
                  minWidth: 200,
                  maxWidth: maxBubbleWidth < 280 ? maxBubbleWidth : 280,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: innerRow,
              ),
            ),
          )
        : Container(
            key: const Key('call_history_inner_card'),
            constraints: BoxConstraints(
              minWidth: 200,
              maxWidth: maxBubbleWidth < 280 ? maxBubbleWidth : 280,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: BorderRadius.circular(MekaarRadius.base),
              border: Border.all(
                color: effectiveSpec.textColor.withValues(alpha: 0.15),
                width: 1,
              ),
            ),
            child: innerRow,
          );

    final innerColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: isOutgoing
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        if (senderName != null && senderName!.isNotEmpty && !isOutgoing) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Text(
                senderName!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: effectiveSpec.textColor,
                  fontFamily: effectiveSpec.fontFamily,
                ),
              ),
            ),
          ),
        ],
        cardContent,
        const SizedBox(height: 4),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            timeStr,
            style: TextStyle(
              fontSize: 10.5,
              color: metaColor,
              fontFamily: effectiveSpec.fontFamily,
            ),
          ),
        ),
      ],
    );

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
        child: Semantics(
          button: isSelectionMode || canCallBack,
          excludeSemantics: true,
          label: semanticLabel,
          onTap: (isSelectionMode || canCallBack) ? handleTap : null,
          onLongPress: onSelectionLongPress != null
              ? () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  onSelectionLongPress!();
                }
              : null,
          child: MekaarFocusable(
            enabled: isSelectionMode || canCallBack || onSelectionLongPress != null,
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            onActivate: (isSelectionMode || canCallBack) ? handleTap : null,
            child: GestureDetector(
              onTap: (isSelectionMode || canCallBack) ? handleTap : null,
              onLongPress: onSelectionLongPress != null
                  ? () {
                      HapticService.trigger(MekaarHapticIntent.selection);
                      onSelectionLongPress!();
                    }
                  : null,
              child: Tooltip(
                message: !isSelectionMode && canCallBack
                    ? 'Ketuk untuk memanggil balik'
                    : '',
                excludeFromSemantics: true,
                child: ThemedBubbleContainer(
                  spec: effectiveSpec,
                  // Kartu tanpa paruh Solar Punk selalu memakai siluet daun arah masuk
                  isMe: isEco ? false : isOutgoing,
                  isSelected: isSelected,
                  selectionColor: MekaarColors.blue,
                  constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                  child: effectiveSpec.contentScrimColor != null
                      ? BubbleContentScrim(
                          scrimColor: effectiveSpec.contentScrimColor,
                          child: innerColumn,
                        )
                      : innerColumn,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
