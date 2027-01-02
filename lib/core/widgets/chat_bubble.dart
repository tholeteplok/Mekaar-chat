import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../data/models/chat_theme_model.dart';
import '../../data/models/location_payload.dart';
import '../../data/models/message_model.dart';
import '../../features/settings/providers/chat_theme_provider.dart';
import '../constants/candy_theme_tokens.dart';
import '../constants/colors.dart';
import '../constants/comic_theme_tokens.dart';
import '../constants/dimensions.dart';
import '../constants/eco_theme_tokens.dart';
import '../constants/icons.dart';
import '../constants/mecha_theme_tokens.dart';
import '../constants/neuro_theme_tokens.dart';
import '../constants/pixel_theme_tokens.dart';
import '../routes/app_routes.dart';
import '../services/haptic_service.dart';
import '../theme/chat_preset_resolver.dart';
import '../utils/e2ee_sentinel_presenter.dart';
import '../utils/emoji_shortcode_parser.dart';
import '../utils/group_resend_marker_resolver.dart';
import 'avatar.dart';
import 'animations.dart';
import 'comic_theme_widgets.dart';
import 'bubbles/animated_preset_bubble_entrance.dart';
import 'bubbles/bubble_media_helper.dart';
import 'bubbles/custom_emoji_glyph.dart';
import 'bubbles/file_bubble_card.dart';
import 'bubbles/group_resend_indicator.dart';
import 'bubbles/image_bubble.dart';
import 'bubbles/location_bubble_card.dart';
import 'bubbles/video_bubble.dart';
import 'bubbles/message_context_menu.dart';
import 'bubbles/reactions_strip.dart';
import 'bubbles/read_receipt_icon.dart';
import 'bubbles/view_once_store.dart';
import 'bubbles/voice_bubble_player.dart';
import 'bubbles/themed_bubble_container.dart';
import 'mekaar_bottom_sheet.dart';
import 'mekaar_expanded_hit_target.dart';
import 'mekaar_link_text.dart';

// Re-exports untuk 100% backward compatibility
export 'bubbles/animated_preset_bubble_entrance.dart';
export 'bubbles/bubble_media_helper.dart';
export 'bubbles/custom_emoji_glyph.dart';
export 'bubbles/file_bubble_card.dart';
export 'bubbles/full_screen_image_viewer.dart';
export 'bubbles/image_bubble.dart';
export 'bubbles/location_bubble_card.dart';
export 'bubbles/media_album_bubble.dart';
export 'bubbles/video_bubble.dart';
export 'bubbles/message_context_menu.dart';
export 'bubbles/reactions_strip.dart';
export 'bubbles/read_receipt_icon.dart';
export 'bubbles/view_once_store.dart';
export 'bubbles/voice_bubble_player.dart';
export 'bubbles/themed_bubble_container.dart';
export 'bubbles/themed_bubble_painter.dart';

final DateFormat _bubbleTimeFormat = DateFormat('HH:mm');
final RegExp _customEmojiTokenRegex = RegExp(r':([a-z0-9_]{2,32}):');
final RegExp _emojiOnlyRegex = RegExp(
  r'^(?:[0-9#*]\u{FE0F}?\u{20E3}|[\u{1F000}-\u{1FAFF}\u{2300}-\u{23FF}\u{2600}-\u{27BF}\u{2B00}-\u{2BFF}\u{203C}\u{2049}\u{2122}\u{2139}\u{2194}-\u{21AA}\u{25AA}-\u{25FE}\u{2934}-\u{2935}\u{3030}\u{303D}\u{3297}\u{3299}\u{1F3FB}-\u{1F3FF}\u{E0020}-\u{E007F}\u{200D}\u{FE0E}\u{FE0F}\s])+$',
  unicode: true,
);

// ─────────────────────────────────────────
// ChatBubble widget
// ─────────────────────────────────────────
class ChatBubble extends ConsumerWidget {
  final Message message;
  final bool isMe;
  final VoidCallback? onDelete;
  final bool canDelete;
  final bool canEdit;
  final bool canForward;
  final Function(Message)? onReply;
  final Function(Message, String)? onEdit;
  final Function(Message)? onForward;
  final Function(Message, String)? onReact;
  final void Function(Message message, String emoji)? onReactionLongPress;
  final VoidCallback? onUnsend;
  final bool canUnsend;
  // Read receipt: the other participant's last_read_at timestamp
  final DateTime? otherLastReadAt;
  // Whether to show the read (blue) receipt. Controlled by the current user's
  // own "Bukti Baca" privacy setting.
  final bool showReadReceipts;
  // Nama & avatar pengirim pada obrolan grup
  final String? senderName;
  final String? senderAvatarUrl;
  final bool showSenderAvatar;
  final bool showSenderName;
  final bool reserveAvatarSpace;
  final bool isGroupedWithPrevious;
  final bool isGroupedWithNext;
  final VoidCallback? onSenderTap;
  // Pesan yang dibalas & nama pengirimnya (untuk tampilan kutipan balas)
  final Message? replyToMessage;
  final String? replyToSenderName;
  // Multi-select context properties
  final bool isSelected;
  final bool isSelectionMode;
  final VoidCallback? onSelectionTap;
  final VoidCallback? onSelectionLongPress;
  final Function(Message)? onSaveToVault;
  final void Function(String messageId)? onReplyTap;
  final String? highlightQuery;
  final bool animateEntrance;
  final VoidCallback? onStopLiveLocation;
  final bool showUnencryptedWarning;
  final Function(Message)? onRequestResend;
  final Function(Message originalMessage)? onApproveResend;
  final bool isReplyToMyMessage;
  final GroupResendMarkerState? resendMarker;

  const ChatBubble({
    super.key,
    required this.message,
    required this.isMe,
    this.onDelete,
    this.canDelete = false,
    this.canEdit = false,
    this.canForward = false,
    this.onReply,
    this.onEdit,
    this.onForward,
    this.onReact,
    this.onReactionLongPress,
    this.onUnsend,
    this.canUnsend = false,
    this.onSaveToVault,
    this.otherLastReadAt,
    this.showReadReceipts = true,
    this.senderName,
    this.senderAvatarUrl,
    this.showSenderAvatar = false,
    this.showSenderName = true,
    this.reserveAvatarSpace = false,
    this.isGroupedWithPrevious = false,
    this.isGroupedWithNext = false,
    this.onSenderTap,
    this.replyToMessage,
    this.replyToSenderName,
    this.isSelected = false,
    this.isSelectionMode = false,
    this.onSelectionTap,
    this.onSelectionLongPress,
    this.onReplyTap,
    this.highlightQuery,
    this.animateEntrance = false,
    this.onStopLiveLocation,
    this.showUnencryptedWarning = false,
    this.onRequestResend,
    this.onApproveResend,
    this.isReplyToMyMessage = false,
    this.resendMarker,
  });

  ReadReceiptStatus _getReceiptStatus() {
    if (message.isSending) return ReadReceiptStatus.pending;
    if (!isMe) return ReadReceiptStatus.pending;
    // Jika pengguna mematikan bukti baca, jangan perlihatkan status "dibaca".
    if (!showReadReceipts) return ReadReceiptStatus.delivered;
    if (otherLastReadAt == null) return ReadReceiptStatus.delivered;
    final msgUtc = message.createdAt.toUtc();
    final otherUtc = otherLastReadAt!.toUtc();
    if (msgUtc.isBefore(otherUtc) || msgUtc.isAtSameMomentAs(otherUtc)) {
      return ReadReceiptStatus.read;
    }
    return ReadReceiptStatus.delivered;
  }

  void _handleLocationTap(BuildContext context) {
    if (message.type == MessageType.location) {
      final parsed = LocationPayload.tryParse(
        message.content,
        messageCreatedAt: message.createdAt,
      );
      if (parsed != null) {
        HapticService.trigger(MekaarHapticIntent.selection);
        Navigator.pushNamed(
          context,
          AppRoutes.map,
          arguments: {
            'latitude': parsed.latitude,
            'longitude': parsed.longitude,
            'locationName': parsed.isLive
                ? 'Lokasi Live'
                : 'Lokasi Terbagikan',
            'roomId': message.roomId,
            'messageId': message.id,
            'isLive': parsed.isLive,
            'isMe': isMe,
            'senderName': senderName,
          },
        );
      }
    }
  }

  void _showContextMenu(BuildContext context) {
    HapticService.trigger(MekaarHapticIntent.warning);
    MekaarBottomSheet.show(
      context: context,
      builder: (ctx) => MessageContextMenu(
        message: message,
        isMe: isMe,
        canDelete: canDelete,
        canEdit: canEdit,
        canForward: canForward,
        canUnsend: canUnsend,
        onReply: onReply,
        onEdit: onEdit,
        onForward: onForward,
        onDelete: onDelete,
        onUnsend: onUnsend,
        onReact: onReact,
        onSaveToVault: onSaveToVault,
      ),
    );
  }

  bool _isStickerOrGifMessage(Message msg) => isStickerOrGifMessage(msg);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (message.isControlEvent) {
      return const SizedBox.shrink();
    }

    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ?? const ChatThemePreference();
    final isComicRoom = ChatPresetResolver.isComicPreference(chatPref);
    final isComic = ChatPresetResolver.isComicBubbleStyle(chatPref);

    final isDeleted = message.isDeleted;
    final isSentinel =
        !isDeleted && E2eeSentinelPresenter.isSentinel(message.content);

    if (message.type == MessageType.system && !isSentinel) {
      if (isComicRoom) {
        return Semantics(
          label: 'Pemberitahuan sistem: ${message.content}',
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: 10,
                horizontal: MekaarSpacing.lg,
              ),
              child: ComicNarrationBox(
                text: message.content,
                isSystemVariant: true,
              ),
            ),
          ),
        );
      }

      return Semantics(
        label: 'Pemberitahuan sistem: ${message.content}',
        child: Center(
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 10),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              message.content,
              style: TextStyle(
                color: MekaarColors.textSecondaryOf(context),
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final isSticker =
        !isDeleted && !isSentinel && _isStickerOrGifMessage(message);
    final emojiCount = (message.type == MessageType.text && !isDeleted)
        ? _getEmojiOnlyCount(message.content)
        : 0;
    final singleCustom = (message.type == MessageType.text && !isDeleted)
        ? isSingleCustomEmoji(message.content)
        : false;
    final isOnlyEmoji = emojiCount > 0 || singleCustom;

    final activeFontFamily = chatPref.effectiveFontFamily;

    // Resolusi spesifikasi visual gelembung secara tersentralisasi via ChatPresetResolver
    final spec = ChatPresetResolver.getBubbleSpec(
      chatPref,
      context,
      isMe: isMe,
      fontFamily: activeFontFamily,
    );

    // Deteksi media (gambar & video) & payload caption cerdas
    final isImage =
        message.type == MessageType.image && !isDeleted && !isSentinel;
    final isVideo =
        message.type == MessageType.video && !isDeleted && !isSentinel;
    final isMedia = isImage || isVideo;
    final mediaPayload = isMedia
        ? parseMediaPayload(message)
        : (fileKeyB64: '', caption: '', kind: null, albumId: null);
    final hasImageCaption = isImage && mediaPayload.caption.trim().isNotEmpty;
    final hasMediaCaption = isMedia && mediaPayload.caption.trim().isNotEmpty;
    final hasReply = message.replyToId != null && !isDeleted;
    final hasHeader = spec.headerWidget != null && !isDeleted;
    final hasSenderName =
        !isMe &&
        showSenderName &&
        senderName != null &&
        senderName!.isNotEmpty &&
        !isDeleted;
    final isPureFramelessImage =
        isImage &&
        !isSticker &&
        !hasImageCaption &&
        !hasReply &&
        !hasHeader &&
        !hasSenderName &&
        !message.isViewOnce &&
        !message.isForwarded;

    final isFrameless = isOnlyEmoji || isSticker || isPureFramelessImage;

    final roomThemeSpec = ChatPresetResolver.getRoomThemeSpec(
      chatPref,
      context,
    );
    final isDefaultRoom =
        ChatPresetResolver.presetOnlyPreference(chatPref).preset ==
        ChatThemePreset.mekaar;
    final isDarkCtx = Theme.of(context).brightness == Brightness.dark;
    final groupSenderAccent = roomThemeSpec.isNeuro
        ? NeuroThemeTokens.senderName(isDark: isDarkCtx)
        : roomThemeSpec.isCandy
        ? CandyThemeTokens.accentText(isDark: isDarkCtx)
        : roomThemeSpec.isEco
        ? EcoThemeTokens.senderName(isDark: isDarkCtx)
        : isDefaultRoom
        ? MekaarColors.groupSenderColorFor(message.senderId, isDark: isDarkCtx)
        : roomThemeSpec.primaryAccentColor;

    final activeSpec = isDeleted
        ? ChatBubbleSpec(
            backgroundColor: MekaarColors.surface3Of(context),
            gradient: null,
            border: (spec.border != null ||
                    spec.shapeType == BubbleShapeType.mechaChamfered)
                ? Border.all(
                    color: MekaarColors.borderOf(context),
                    width: spec.border?.top.width ?? 1.0,
                  )
                : null,
            borderRadius: spec.borderRadius,
            boxShadow: null,
            textColor: MekaarColors.textMutedOf(context),
            fontFamily: spec.fontFamily,
            textStyle: spec.textStyle.copyWith(
              color: MekaarColors.textMutedOf(context),
            ),
            headerWidget: null,
            tailType: spec.tailType,
            shapeType: spec.shapeType,
            voxelBevel: spec.voxelBevel != null
                ? VoxelBevelBorder(
                    highlightColor: MekaarColors.surface2Of(context),
                    shadowColor: MekaarColors.borderOf(context),
                    width: spec.voxelBevel!.width,
                  )
                : null,
            accentVerticalBorderColor: null,
            accentVerticalBorderWidth: null,
            hasInsetDeboss: false,
            debossDarkColor: null,
            debossLightColor: null,
            bubbleMargin: spec.bubbleMargin,
            contentPadding: spec.contentPadding,
            contentScrimColor: null,
            isDeleted: true,
          )
        : spec;

    final textColor = isFrameless
        ? (isMe
              ? MekaarColors.outgoingTextOf(context)
              : MekaarColors.textPrimaryOf(context))
        : activeSpec.textColor;
    final fontFamily = activeSpec.fontFamily ?? activeFontFamily;
    final radius = activeSpec.borderRadius;

    final receiptStatus = _getReceiptStatus();
    final entranceSpec = ChatPresetResolver.getEntranceAnimation(
      chatPref.preset,
    );

    final shouldAnimateEntrance = animateEntrance || message.isSending;

    final bubbleMaxWidth = MediaQuery.sizeOf(context).width *
        ((showSenderAvatar && !isMe) ? 0.68 : 0.76);

    final isMecha = ChatPresetResolver.isMechaBubbleStyle(chatPref);
    final framelessContainer = isFrameless
        ? Container(
            padding: isPureFramelessImage
                ? EdgeInsets.zero
                : (isOnlyEmoji
                      ? const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        )
                      : const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        )),
            constraints: BoxConstraints(maxWidth: bubbleMaxWidth),
            child: Builder(
              builder: (context) {
                final gradColors = activeSpec.gradient is LinearGradient
                    ? (activeSpec.gradient! as LinearGradient).colors
                    : const <Color>[];
                final canvasBg = MekaarColors.backgroundOf(context);
                final baseBg1 = MekaarColors.compositeOver(
                  activeSpec.backgroundColor,
                  canvasBg,
                );
                final baseBg2 = gradColors.length >= 2
                    ? MekaarColors.compositeOver(gradColors.last, canvasBg)
                    : null;
                final activeScrim = isComic ? null : activeSpec.contentScrimColor;
                final bg1 = activeScrim != null
                    ? MekaarColors.compositeOver(activeScrim, baseBg1)
                    : baseBg1;
                final bg2 = baseBg2 != null
                    ? (activeScrim != null
                          ? MekaarColors.compositeOver(activeScrim, baseBg2)
                          : baseBg2)
                    : null;
                final metaColor = isOnlyEmoji
                    ? MekaarColors.textMutedOf(context)
                    : MekaarColors.metaInkFor(bg1, bg2);

                Widget buildTimestampWidget() {
                  if (isSticker && !isDeleted) {
                    return Container(
                      margin: const EdgeInsets.only(top: 2),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.68),
                        borderRadius: BorderRadius.circular(
                          MekaarRadius.pill,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _bubbleTimeFormat.format(message.createdAt.toLocal()),
                            style: const TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w500,
                              color: Colors.white,
                            ),
                          ),

                          if (isMe) ...[
                            const SizedBox(width: 4),
                            ReadReceiptIcon(
                              status: receiptStatus,
                              color: Colors.white,
                              readColor: MekaarColors.readReceiptColorFor(
                                Colors.black,
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  }

                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: isMe
                        ? MainAxisAlignment.end
                        : MainAxisAlignment.start,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (message.autoDeleteAt != null && !isDeleted) ...[
                        Icon(
                          SolarIconsOutline.stopwatch,
                          size: 11,
                          color: metaColor,
                          semanticLabel: 'Pesan menghilang aktif',
                        ),
                        const SizedBox(width: 3),
                      ],
                      if (message.isEdited && !isDeleted) ...[
                        Text(
                          'diedit ',
                          style: resolveBubbleTextStyle(
                            fontSize: 10,
                            fontStyle: FontStyle.italic,
                            color: metaColor,
                            fontFamily: fontFamily,
                          ),
                        ),
                      ],
                      Text(
                        _bubbleTimeFormat.format(message.createdAt.toLocal()),
                        style: resolveBubbleTextStyle(
                          fontSize: 10.5,
                          color: metaColor,
                          fontWeight: FontWeight.w400,
                          fontFamily: fontFamily,
                        ),
                      ),

                      if (isMe && !isDeleted) ...[
                        const SizedBox(width: 3),
                        ReadReceiptIcon(
                          status: receiptStatus,
                          color: metaColor,
                          readColor: MekaarColors.readReceiptColorFor(
                            bg1,
                            bg2,
                          ),
                        ),
                      ],
                    ],
                  );
                }

                final metaWidget = buildTimestampWidget();

                return Column(
                  crossAxisAlignment: isMe
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (spec.headerWidget != null && !isDeleted)
                      spec.headerWidget!,
                    if (message.isForwarded && !isDeleted)
                      _buildForwardedTag(metaColor, fontFamily),
                    if (showUnencryptedWarning && !isDeleted)
                      _buildUnencryptedTag(metaColor, fontFamily),
                    if (!isMe &&
                        senderName != null &&
                        senderName!.isNotEmpty &&
                        !isDeleted) ...[
                      () {
                        final handleSenderTap =
                            (!isSelectionMode && onSenderTap != null)
                            ? () {
                                HapticService.trigger(
                                  MekaarHapticIntent.selection,
                                );
                                onSenderTap!();
                              }
                            : null;
                        return MekaarExpandedHitTarget(
                          enabled: handleSenderTap != null,
                          child: Semantics(
                            button: handleSenderTap != null,
                            excludeSemantics: true,
                            label: 'Lihat profil ${senderName!}',
                            onTap: handleSenderTap,
                            child: MekaarFocusable(
                              enabled: handleSenderTap != null,
                              borderRadius: BorderRadius.circular(8),
                              onActivate: handleSenderTap,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: handleSenderTap,
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: BubbleContentScrim(
                                    scrimColor:
                                        (!isComic &&
                                            chatPref.useCustomBubbleColors)
                                        ? activeSpec.contentScrimColor
                                        : null,
                                    child: Text(
                                      senderName!,
                                      style: resolveBubbleTextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        color:
                                            (!isComic &&
                                                chatPref.useCustomBubbleColors)
                                            ? textColor
                                            : groupSenderAccent,
                                        fontFamily: fontFamily,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }(),
                    ],
                    // Reply preview
                    if (message.replyToId != null && !isDeleted)
                      _buildQuotedReplyBox(
                        context,
                        fontFamily,
                        isPixel: roomThemeSpec.isPixel,
                        isMecha: roomThemeSpec.isMecha,
                        isNeuro: roomThemeSpec.isNeuro,
                        isCandy: roomThemeSpec.isCandy,
                        isEco: roomThemeSpec.isEco,
                        isCustomColors: !isComic && chatPref.useCustomBubbleColors,
                        customTextColor: (!isComic && chatPref.useCustomBubbleColors)
                            ? textColor
                            : null,
                        contentScrimColor: isComic
                            ? null
                            : activeSpec.contentScrimColor,
                      ),
                    // Main content
                    _buildContentWidget(
                      context,
                      textColor,
                      fontFamily,
                      spec.textStyle,
                      isSticker: isSticker,
                      borderRadius: radius,
                      isPureFrameless: isPureFramelessImage,
                      isSelected: isSelected,
                      receiptStatus: receiptStatus,
                      caption: mediaPayload.caption,
                      metaWidget: metaWidget,
                      contentScrimColor: isComic ? null : activeSpec.contentScrimColor,
                      emojiCount: emojiCount,
                      singleCustom: singleCustom,
                    ),
                    if (!isPureFramelessImage &&
                        !hasMediaCaption &&
                        !isVideo) ...[
                      const SizedBox(height: 2),
                      metaWidget,
                    ],
                  ],
                );
              },
            ),
          )
        : null;

    final bubbleWidget = isFrameless
        ? (isPureFramelessImage && isMecha
              ? ClipPath(
                  clipper: MechaChamferClipper(
                    chamfer: MechaThemeTokens.chamfer,
                    sharpBottomRight: isMe,
                    sharpTopLeft: !isMe,
                  ),
                  child: framelessContainer!,
                )
              : framelessContainer!)
        : ThemedBubbleContainer(
            spec: activeSpec,
            isMe: isMe,
            isSelected: isSelected,
            selectionColor: MekaarColors.blue,
            constraints: BoxConstraints(maxWidth: bubbleMaxWidth),
            customPadding: (isImage && hasImageCaption) || isVideo
                ? EdgeInsets.zero
                : null,
            child: Builder(
              builder: (context) {
                final gradColors = activeSpec.gradient is LinearGradient
                    ? (activeSpec.gradient! as LinearGradient).colors
                    : const <Color>[];
                final canvasBg = MekaarColors.backgroundOf(context);
                final baseBg1 = MekaarColors.compositeOver(
                  activeSpec.backgroundColor,
                  canvasBg,
                );
                final baseBg2 = gradColors.length >= 2
                    ? MekaarColors.compositeOver(gradColors.last, canvasBg)
                    : null;
                final activeScrim = isComic ? null : activeSpec.contentScrimColor;
                final bg1 = activeScrim != null
                    ? MekaarColors.compositeOver(activeScrim, baseBg1)
                    : baseBg1;
                final bg2 = baseBg2 != null
                    ? (activeScrim != null
                          ? MekaarColors.compositeOver(activeScrim, baseBg2)
                          : baseBg2)
                    : null;
                final isMecha = ChatPresetResolver.isMechaBubbleStyle(chatPref);
                final isNeuro =
                    ChatPresetResolver.isNeuroPreference(chatPref) &&
                    !chatPref.useCustomBubbleColors;
                final isCandy =
                    ChatPresetResolver.isCandyPreference(chatPref) &&
                    !chatPref.useCustomBubbleColors;
                final isEco =
                    ChatPresetResolver.isEcoPreference(chatPref) &&
                    !chatPref.useCustomBubbleColors;
                final isDarkBubble =
                    Theme.of(context).brightness == Brightness.dark;
                final metaColor = (isOnlyEmoji || isDeleted)
                    ? MekaarColors.textMutedOf(context)
                    : isMecha
                    ? (isMe
                          ? (isDarkBubble
                                ? MechaThemeTokens.slateMuted
                                : MechaThemeTokens.timestampLightOnNavy)
                          : (isDarkBubble
                                ? MechaThemeTokens.timestampDarkIncoming
                                : MechaThemeTokens.slateMuted))
                    : isNeuro
                    ? NeuroThemeTokens.timestamp(
                        isDark: isDarkBubble,
                        isMe: isMe,
                      )
                    : isCandy
                    ? CandyThemeTokens.timestamp(
                        isDark: isDarkBubble,
                        isMe: isMe,
                      )
                    : isEco
                    ? EcoThemeTokens.timestamp(
                        isDark: isDarkBubble,
                        isMe: isMe,
                      )
                    : MekaarColors.metaInkFor(bg1, bg2);

                Widget buildTimestampWidget() {
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: isMe
                        ? MainAxisAlignment.end
                        : MainAxisAlignment.start,
                    children: [
                      if (message.autoDeleteAt != null && !isDeleted) ...[
                        Icon(
                          SolarIconsOutline.stopwatch,
                          size: 10,
                          color: metaColor,
                          semanticLabel: 'Pesan menghilang aktif',
                        ),
                        const SizedBox(width: 3),
                      ],
                      if (message.isEdited && !isDeleted) ...[
                        Text(
                          'diedit ',
                          style: resolveBubbleTextStyle(
                            fontSize: 10,
                            fontStyle: FontStyle.italic,
                            color: metaColor,
                            fontFamily: fontFamily,
                          ),
                        ),
                      ],
                      Text(
                        _bubbleTimeFormat.format(message.createdAt.toLocal()),
                        style: resolveBubbleTextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: metaColor,
                          fontFamily: fontFamily,
                        ),
                      ),

                      if (isMe && !isDeleted) ...[
                        const SizedBox(width: 4),
                        ReadReceiptIcon(
                          status: receiptStatus,
                          color: metaColor,
                          readColor: isComic
                              ? MekaarComicPalette.of(context).readCheck
                              : isMecha
                              ? (isDarkBubble
                                    ? MechaThemeTokens.cyanLight
                                    : MechaThemeTokens.cyanHud)
                              : MekaarColors.readReceiptColorFor(
                                  bg1,
                                  bg2,
                                ),
                        ),
                      ],
                    ],
                  );
                }

                final metaWidget = buildTimestampWidget();

                return Column(
                  crossAxisAlignment: isMe
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (hasHeader) spec.headerWidget!,
                    if (message.isForwarded && !isDeleted)
                      _buildForwardedTag(metaColor, fontFamily),
                    if (showUnencryptedWarning && !isDeleted)
                      _buildUnencryptedTag(metaColor, fontFamily),
                    if (hasSenderName) ...[
                      if (isComic)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: ComicNameplate(
                            senderName: senderName!,
                            senderKey: message.senderId,
                            onTap: (!isSelectionMode && onSenderTap != null)
                                ? () {
                                    HapticService.trigger(
                                      MekaarHapticIntent.selection,
                                    );
                                    onSenderTap!();
                                  }
                                : null,
                          ),
                        )
                      else
                        () {
                          final handleSenderTap =
                              (!isSelectionMode && onSenderTap != null)
                              ? () {
                                  HapticService.trigger(
                                    MekaarHapticIntent.selection,
                                  );
                                  onSenderTap!();
                                }
                              : null;
                          return MekaarExpandedHitTarget(
                            enabled: handleSenderTap != null,
                            child: Semantics(
                              button: handleSenderTap != null,
                              excludeSemantics: true,
                              label: 'Lihat profil ${senderName!}',
                              onTap: handleSenderTap,
                              child: MekaarFocusable(
                                enabled: handleSenderTap != null,
                                borderRadius: BorderRadius.circular(8),
                                onActivate: handleSenderTap,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: handleSenderTap,
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 2),
                                    child: BubbleContentScrim(
                                      scrimColor:
                                          (!isComic &&
                                              chatPref.useCustomBubbleColors)
                                          ? activeSpec.contentScrimColor
                                          : null,
                                      child: Text(
                                        senderName!,
                                        style: resolveBubbleTextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color:
                                              (!isComic &&
                                                  chatPref.useCustomBubbleColors)
                                              ? textColor
                                              : groupSenderAccent,
                                          fontFamily: fontFamily,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }(),
                    ],
                    if (message.replyToId != null && !isDeleted)
                      _buildQuotedReplyBox(
                        context,
                        fontFamily,
                        isComic: isComic,
                        isPixel: roomThemeSpec.isPixel,
                        isMecha: roomThemeSpec.isMecha,
                        isNeuro: roomThemeSpec.isNeuro,
                        isCandy: roomThemeSpec.isCandy,
                        isEco: roomThemeSpec.isEco,
                        isCustomColors: !isComic && chatPref.useCustomBubbleColors,
                        customTextColor: (!isComic && chatPref.useCustomBubbleColors)
                            ? textColor
                            : null,
                        contentScrimColor: isComic
                            ? null
                            : activeSpec.contentScrimColor,
                      ),
                    () {
                      final contentBody = _buildContentWidget(
                        context,
                        textColor,
                        fontFamily,
                        spec.textStyle,
                        isSticker: isSticker,
                        isComic: isComic,
                        borderRadius: radius,
                        isPureFrameless: isPureFramelessImage,
                        isSelected: isSelected,
                        receiptStatus: receiptStatus,
                        caption: mediaPayload.caption,
                        metaWidget: metaWidget,
                        contentScrimColor: isComic ? null : activeSpec.contentScrimColor,
                        emojiCount: emojiCount,
                        singleCustom: singleCustom,
                      );
                      if (activeSpec.contentScrimColor != null &&
                          !isPureFramelessImage &&
                          !hasMediaCaption &&
                          !isVideo) {
                        // Pengecualian terdokumentasi Keputusan 1A: scrim >= 4,6:1
                        // sesudah kuantisasi 8-bit, konsisten dengan pratinjau pemilih.
                        return BubbleContentScrim(
                          scrimColor: activeSpec.contentScrimColor,
                          child: Column(
                            crossAxisAlignment: isMe
                                ? CrossAxisAlignment.end
                                : CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              contentBody,
                              const SizedBox(height: 2),
                              metaWidget,
                            ],
                          ),
                        );
                      }
                      if (!isPureFramelessImage &&
                          !hasMediaCaption &&
                          !isVideo) {
                        final isInlineText =
                            message.type == MessageType.text &&
                            !isDeleted &&
                            !isOnlyEmoji &&
                            !hasReply;
                        if (isInlineText) {
                          return Wrap(
                            alignment: isMe
                                ? WrapAlignment.end
                                : WrapAlignment.start,
                            crossAxisAlignment: WrapCrossAlignment.end,
                            spacing: 8,
                            runSpacing: 2,
                            children: [
                              contentBody,
                              metaWidget,
                            ],
                          );
                        }
                        return Column(
                          crossAxisAlignment: isMe
                              ? CrossAxisAlignment.end
                              : CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            contentBody,
                            const SizedBox(height: 2),
                            metaWidget,
                          ],
                        );
                      }
                      return contentBody;
                    }(),
                  ],
                );
              },
            ),
          );

    final VoidCallback? bubbleActivate = isSelectionMode
        ? onSelectionTap
        : (!isDeleted
              ? () {
                  if (onSelectionLongPress != null) {
                    onSelectionLongPress!();
                  } else {
                    _showContextMenu(context);
                  }
                }
              : null);

    final bubbleBody = Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: MekaarFocusable(
        enabled: bubbleActivate != null,
        borderRadius: BorderRadius.circular(14),
        onActivate: bubbleActivate,
        child: GestureDetector(
          onTap: isSelectionMode ? onSelectionTap : null,
          onLongPress: !isDeleted
              ? () {
                  if (onSelectionLongPress != null) {
                    onSelectionLongPress!();
                  } else {
                    _showContextMenu(context);
                  }
                }
              : null,
          onDoubleTap: (!isDeleted && onReact != null && !isSelectionMode)
              ? () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  onReact!(message, '❤️');
                }
              : null,
          child: MekaarExpandedHitTargetScope(
            child: Column(
              crossAxisAlignment: isMe
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
            Padding(
              padding: EdgeInsets.only(
                top: isGroupedWithPrevious ? 1 : 2,
                bottom: isGroupedWithNext ? 1 : 2,
                left: 16,
                right: 16,
              ),
              child: (showSenderAvatar && !isMe)
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2, right: 4),
                          child: Material(
                            color: Colors.transparent,
                            child: InkWell(
                              onTap: onSenderTap != null
                                  ? () {
                                      HapticService.trigger(
                                        MekaarHapticIntent.selection,
                                      );
                                      onSenderTap!();
                                    }
                                  : null,
                              borderRadius: BorderRadius.circular(
                                isComicRoom
                                    ? MekaarComicMetrics.panelRadius
                                    : MekaarRadius.pill,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: isComicRoom
                                    ? ComicPortraitFrame(
                                        size: MekaarComicMetrics.portraitSize,
                                        imageUrl: senderAvatarUrl,
                                        initial:
                                            (senderName != null &&
                                                senderName!.trim().isNotEmpty)
                                            ? senderName!
                                                  .trim()[0]
                                                  .toUpperCase()
                                            : '?',
                                      )
                                    : Avatar(
                                        size: MekaarSizes.avatarMd,
                                        imageUrl: senderAvatarUrl,
                                        showReticle:
                                            ChatPresetResolver.isMechaPreference(
                                              chatPref,
                                            ),
                                        showPixelFrame:
                                            ChatPresetResolver.isPixelPreference(
                                              chatPref,
                                            ),
                                        initial:
                                            (senderName != null &&
                                                senderName!.trim().isNotEmpty)
                                            ? senderName!
                                                  .trim()[0]
                                                  .toUpperCase()
                                            : '?',
                                      ),
                              ),
                            ),
                          ),
                        ),
                        Flexible(
                          child: bubbleWidget,
                        ),
                      ],
                    )
                  : (reserveAvatarSpace && !isMe)
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        const SizedBox(width: 50),
                        Flexible(
                          child: bubbleWidget,
                        ),
                      ],
                    )
                  : bubbleWidget,
            ),
            // Emoji reactions strip below bubble
            if (message.reactions.isNotEmpty && !isDeleted)
              ReactionsStrip(
                reactions: message.reactions,
                isMe: isMe,
                isComic: isComicRoom,
                isMecha: ChatPresetResolver.isMechaPreference(chatPref),
                isPixel: ChatPresetResolver.isPixelPreference(chatPref),
                isNeuro: ChatPresetResolver.isNeuroPreference(chatPref),
                isCandy: ChatPresetResolver.isCandyPreference(chatPref),
                isEco: ChatPresetResolver.isEcoPreference(chatPref),
                leftIndent: (showSenderAvatar && !isMe) ? 50.0 : 0.0,
                onReact: onReact != null
                    ? (emoji) => onReact!(message, emoji)
                    : null,
                onLongPressReaction: onReactionLongPress != null
                    ? (emoji) => onReactionLongPress!(message, emoji)
                    : null,
              ),
            if (resendMarker != null && !isDeleted)
              GroupResendIndicator(
                state: resendMarker!,
                isMe: isMe,
                leftIndent: (showSenderAvatar && !isMe) ? 50.0 : 0.0,
                onApproveResend: onApproveResend != null
                    ? () => onApproveResend!(message)
                    : null,
                fontFamily: fontFamily,
              ),
          ],
        ),
        ),
      ),
      ),
    );

    if (!shouldAnimateEntrance) {
      return bubbleBody;
    }

    return AnimatedPresetBubbleEntrance(spec: entranceSpec, child: bubbleBody);
  }

  Widget _buildForwardedTag(Color metaColor, String? fontFamily) =>
      _buildMetaBadgeTag(
        icon: MekaarIcons.forward,
        label: 'Diteruskan',
        metaColor: metaColor,
        fontFamily: fontFamily,
      );

  Widget _buildUnencryptedTag(Color metaColor, String? fontFamily) =>
      _buildMetaBadgeTag(
        icon: MekaarIcons.warningAmberRounded,
        label: 'Tidak terenkripsi',
        metaColor: metaColor,
        fontFamily: fontFamily,
      );

  Widget _buildMetaBadgeTag({
    required IconData icon,
    required String label,
    required Color metaColor,
    String? fontFamily,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 13,
            color: metaColor,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: resolveBubbleTextStyle(
              fontSize: 11,
              fontStyle: FontStyle.italic,
              fontWeight: FontWeight.w500,
              color: metaColor,
              fontFamily: fontFamily,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContentWidget(
    BuildContext context,
    Color textColor,
    String? fontFamily,
    TextStyle? customTextStyle, {
    bool isSticker = false,
    bool isComic = false,
    BorderRadius? borderRadius,
    bool isPureFrameless = false,
    bool isSelected = false,
    ReadReceiptStatus? receiptStatus,
    String caption = '',
    Widget? metaWidget,
    Color? contentScrimColor,
    int? emojiCount,
    bool? singleCustom,
  }) {
    if (message.isDeleted) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(MekaarIcons.block, size: 14, color: textColor),
          const SizedBox(width: 6),
          Text(
            'Pesan telah dihapus',
            style: resolveBubbleTextStyle(
              color: textColor,
              fontStyle: FontStyle.italic,
              fontSize: 13,
              fontFamily: fontFamily,
            ),
          ),
        ],
      );
    }

    // Tangani sentinel E2EE untuk seluruh tipe pesan (teks maupun media)
    // sebelum switch(type) agar media rusak/tanpa kunci tidak pernah jatuh
    // ke jalur download/spinner.
    final sentinelKind = E2eeSentinelPresenter.classify(
      message.content,
      createdAt: message.createdAt,
    );
    if (sentinelKind == E2eeSentinelKind.pendingFresh ||
        sentinelKind == E2eeSentinelKind.pendingStale ||
        sentinelKind == E2eeSentinelKind.unrecoverableCounter) {
      final sentinelColor = isMe
          ? textColor.withValues(alpha: 0.85)
          : MekaarColors.textMutedOf(context);
      return _PendingSentinelEscalator(
        content: message.content,
        createdAt: message.createdAt,
        builder: (context, activeKind) {
          final isStalePending =
              activeKind == E2eeSentinelKind.pendingStale ||
              activeKind == E2eeSentinelKind.unrecoverableCounter;
          final labelText = activeKind == E2eeSentinelKind.pendingFresh
              ? E2eeSentinelPresenter.pendingKeyFreshText
              : E2eeSentinelPresenter.staleOrUnrecoverableText;
          final alreadyRequestedByMe = resendMarker?.requestedByMe == true;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    SolarIconsOutline.lockKeyholeMinimalisticUnlocked,
                    size: 16,
                    color: sentinelColor,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      labelText,
                      style: resolveBubbleTextStyle(
                        color: sentinelColor,
                        fontSize: 13,
                        fontStyle: FontStyle.italic,
                        fontFamily: fontFamily,
                      ),
                    ),
                  ),
                ],
              ),
              if (isStalePending &&
                  !isMe &&
                  !message.isViewOnce &&
                  !alreadyRequestedByMe &&
                  onRequestResend != null) ...[
                const SizedBox(height: MekaarSpacing.xs),
                Semantics(
                  button: true,
                  excludeSemantics: true,
                  label: 'Minta kirim ulang pesan',
                  onTap: () => onRequestResend!(message),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                    onTap: () => onRequestResend!(message),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 2,
                        horizontal: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            MekaarIcons.restart,
                            size: 14,
                            color: MekaarColors.primary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Minta kirim ulang',
                            style: resolveBubbleTextStyle(
                              color: MekaarColors.primary,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              fontFamily: fontFamily,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      );
    }
    if (sentinelKind == E2eeSentinelKind.undecryptable) {
      final alreadyRequestedByMe = resendMarker?.requestedByMe == true;
      final canRequestResend =
          message.isPermanentDecryptFailure &&
          !message.isViewOnce &&
          !isMe &&
          !alreadyRequestedByMe &&
          onRequestResend != null;
      final undecryptableColor = isMe
          ? textColor.withValues(alpha: 0.90)
          : MekaarColors.sosCoral;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                SolarIconsOutline.shieldWarning,
                size: 16,
                color: undecryptableColor,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  E2eeSentinelPresenter.undecryptableText,
                  style: resolveBubbleTextStyle(
                    color: undecryptableColor,
                    fontSize: 13,
                    fontStyle: FontStyle.italic,
                    fontFamily: fontFamily,
                  ),
                ),
              ),
            ],
          ),
          if (canRequestResend) ...[
            const SizedBox(height: MekaarSpacing.xs),
            Semantics(
              button: true,
              excludeSemantics: true,
              label: 'Minta kirim ulang pesan',
              onTap: () => onRequestResend!(message),
              child: InkWell(
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                onTap: () => onRequestResend!(message),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 2,
                    horizontal: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        MekaarIcons.restart,
                        size: 14,
                        color: MekaarColors.primary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Minta kirim ulang',
                        style: resolveBubbleTextStyle(
                          color: MekaarColors.primary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFamily: fontFamily,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      );
    }

    switch (message.type) {
      case MessageType.text:
        if (!message.isDeleted &&
            (message.content.startsWith('📍 Auto Check-In') ||
                message.content.startsWith('⚠️ Peringatan Keterlambatan'))) {
          final isWarning = message.content.startsWith('⚠️');
          return Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: isWarning
                  ? MekaarColors.sosCoral.withValues(alpha: 0.15)
                  : MekaarColors.success.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isWarning ? MekaarColors.sosCoral : MekaarColors.success,
                width: 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  isWarning
                      ? MekaarIcons.warningAmberRounded
                      : MekaarIcons.verifiedUserRounded,
                  color: isWarning
                      ? MekaarColors.sosCoral
                      : MekaarColors.success,
                  size: 24,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isWarning
                            ? 'Peringatan Check-In Tertunda'
                            : 'Status Auto Check-In',
                        style: TextStyle(
                          color: isWarning
                              ? MekaarColors.sosCoral
                              : MekaarColors.success,
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        message.content,
                        style: TextStyle(
                          color: textColor,
                          fontSize: 14,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        final count = !message.isDeleted
            ? (emojiCount ?? _getEmojiOnlyCount(message.content))
            : 0;
        final isSingleCustom =
            !message.isDeleted &&
            (singleCustom ?? isSingleCustomEmoji(message.content));
        if (isSingleCustom) {
          // Satu token custom emoji murni → glyph besar ala sticker emoji-only (128px).
          return CustomEmojiGlyph(
            slug: parseEmojiContent(
              message.content,
            ).whereType<CustomEmojiSegment>().first.slug,
            size: 128,
          );
        }
        final contentAlign = isMe ? TextAlign.right : TextAlign.left;
        if (count > 0) {
          return Text(
            message.content,
            textAlign: contentAlign,
            style: TextStyle(fontSize: _getEmojiFontSize(count), height: 1.15),
          );
        }
        if (_customEmojiTokenRegex.hasMatch(message.content)) {
          return RichEmojiContent(
            content: message.content,
            textAlign: contentAlign,
            baseStyle:
                customTextStyle ??
                resolveBubbleTextStyle(
                  color: textColor,
                  fontSize: 16,
                  height: 1.4,
                  fontFamily: fontFamily,
                ),
          );
        }
        return MekaarLinkText(
          text: message.content,
          isMe: isMe,
          textAlign: contentAlign,
          highlightQuery: highlightQuery,
          baseStyle:
              customTextStyle ??
              resolveBubbleTextStyle(
                color: textColor,
                fontSize: 16,
                height: 1.4,
                fontFamily: fontFamily,
              ),
        );

      case MessageType.file:
        return FileBubbleCard(
          message: message,
          isMe: isMe,
          textColor: textColor,
          fontFamily: fontFamily,
          onSaveToVault:
              onSaveToVault != null && isMessageEligibleForVault(message)
                  ? () => onSaveToVault!(message)
                  : null,
        );

      case MessageType.image:
        return ImageBubble(
          message: message,
          textColor: textColor,
          isSticker: isSticker,
          isComic: isComic,
          isMe: isMe,
          borderRadius:
              borderRadius ?? const BorderRadius.all(Radius.circular(16)),
          isPureFrameless: isPureFrameless,
          isSelected: isSelected,
          receiptStatus: receiptStatus,
          caption: caption,
          metaWidget: metaWidget,
          contentScrimColor: contentScrimColor,
          onViewOnceOpened: () => ViewOnceStore.markViewed(message.id),
          onSaveToVault:
              onSaveToVault != null && isMessageEligibleForVault(message)
                  ? () => onSaveToVault!(message)
                  : null,
        );

      case MessageType.voice:
        return VoiceBubblePlayer(
          message: message,
          isMe: isMe,
          textColor: textColor,
        );

      case MessageType.location:
        final locationPayload = LocationPayload.tryParse(
          message.content,
          messageCreatedAt: message.createdAt,
        );
        if (locationPayload == null) {
          return Text(
            '📍 Lokasi Terbagikan',
            style: TextStyle(color: textColor, fontSize: 13),
          );
        }
        return LocationBubbleCard(
          payload: locationPayload,
          isMe: isMe,
          textColor: textColor,
          fontFamily: fontFamily,
          senderName: senderName,
          senderAvatarUrl: senderAvatarUrl,
          onTap: () => _handleLocationTap(context),
          onStopLive: message.isSending ? null : onStopLiveLocation,
        );

      case MessageType.video:
        return VideoBubble(
          message: message,
          textColor: textColor,
          isComic: isComic,
          isMe: isMe,
          borderRadius:
              borderRadius ?? const BorderRadius.all(Radius.circular(16)),
          isSelected: isSelected,
          receiptStatus: receiptStatus,
          caption: caption,
          metaWidget: metaWidget,
          contentScrimColor: contentScrimColor,
          fontFamily: fontFamily,
          onViewOnceOpened: message.isViewOnce
              ? () => ViewOnceStore.markViewed(message.id)
              : null,
          onSaveToVault:
              onSaveToVault != null && isMessageEligibleForVault(message)
                  ? () => onSaveToVault!(message)
                  : null,
        );

      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildQuotedReplyBox(
    BuildContext context,
    String? fontFamily, {
    bool isComic = false,
    bool isPixel = false,
    bool isMecha = false,
    bool isNeuro = false,
    bool isCandy = false,
    bool isEco = false,
    bool isCustomColors = false,
    Color? customTextColor,
    Color? contentScrimColor,
  }) {
    String senderTitle = replyToSenderName ?? 'Pengirim';
    String previewText = 'Pesan yang dibalas';

    if (replyToMessage != null) {
      final target = replyToMessage!;
      if (target.isDeleted) {
        previewText = '🚫 Pesan telah dihapus';
      } else {
        switch (target.type) {
          case MessageType.image:
            final imagePayload = parseMediaPayload(target);
            if (imagePayload.kind == 'sticker') {
              previewText = '✨ Stiker';
            } else if (imagePayload.kind == 'gif') {
              previewText = '🎞️ GIF';
            } else {
              previewText = imagePayload.caption.isNotEmpty
                  ? '📷 ${imagePayload.caption}'
                  : '📷 Foto';
            }
            break;
          case MessageType.voice:
            previewText = '🎙️ Pesan Suara';
            break;
          case MessageType.location:
            previewText = '📍 Lokasi Terbagikan';
            break;
          case MessageType.system:
            if (target.content.contains('auto_checkin')) {
              previewText = '🛡️ Auto Check-In Rute';
            } else if (target.content.contains('delayed_alert')) {
              previewText = 'Peringatan Keterlambatan Kedatangan';
            } else {
              previewText = target.content;
            }
            break;
          case MessageType.video:
            previewText = '🎥 Video';
            break;
          case MessageType.file:
            final fMeta = target.fileMeta;
            final fName = fMeta?.fileName ?? 'Dokumen';
            previewText = '📄 $fName';
            break;
          case MessageType.text:
            previewText =
                E2eeSentinelPresenter.humanTextFor(
                  target.content,
                  createdAt: target.createdAt,
                ) ??
                (target.content.isNotEmpty ? target.content : 'Pesan');
            break;
        }
      }
      // Token custom emoji tidak dirender sebagai gambar di preview —
      // ganti dengan placeholder agar tidak bocor token mentah.
      previewText = replaceCustomEmojiTokens(previewText, (_) => '[emoji]');
    }

    final replyId = message.replyToId;
    final isTargetDeleted = replyToMessage?.isDeleted ?? false;
    final canTap =
        onReplyTap != null &&
        replyId != null &&
        !isSelectionMode &&
        !isTargetDeleted;

    if (isComic) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: ComicFlashbackQuote(
          senderName: senderTitle,
          previewText: previewText,
          onTap: canTap
              ? () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  onReplyTap!(replyId);
                }
              : null,
        ),
      );
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final useResolverColors = !isComic && isCustomColors && customTextColor != null;
    final accentColor = useResolverColors
        ? customTextColor
        : isPixel
        ? PixelThemeTokens.sage
        : isMecha
        ? MechaThemeTokens.redAccent
        : isNeuro
        ? NeuroThemeTokens.coral
        : isCandy
        ? CandyThemeTokens.accentGraphic(isDark: isDark)
        : isEco
        ? EcoThemeTokens.quoteBar(isDark: isDark, isMe: isMe)
        : (isMe
              ? MekaarColors.accentOf(context)
              : (isDark
                    ? MekaarColors.cyan
                    : MekaarColors.guardianTeal));

    final quoteBg = useResolverColors
        ? Colors.transparent
        : isNeuro
        ? NeuroThemeTokens.quoteBg(isDark: isDark, isMe: isMe)
        : isCandy
        ? CandyThemeTokens.quoteBg(isDark: isDark)
        : isEco
        ? EcoThemeTokens.quoteBg(isDark: isDark, isMe: isMe)
        : (isMe
              ? Colors.black.withValues(alpha: 0.15)
              : (isDark
                    ? Colors.black.withValues(alpha: 0.25)
                    : Colors.black.withValues(alpha: 0.05)));

    final titleColor = useResolverColors
        ? customTextColor
        : isNeuro
        ? NeuroThemeTokens.quoteInk(isDark: isDark, isMe: isMe)
        : isCandy
        ? CandyThemeTokens.textPrimary(isDark: isDark)
        : isEco
        ? EcoThemeTokens.quoteInk(isDark: isDark, isMe: isMe)
        : (isMe && !isPixel ? Colors.white : accentColor);
    final bodyColor = useResolverColors
        ? customTextColor
        : isNeuro
        ? NeuroThemeTokens.quoteInk(isDark: isDark, isMe: isMe)
        : isCandy
        ? CandyThemeTokens.textPrimary(isDark: isDark)
        : isEco
        ? EcoThemeTokens.quoteInk(isDark: isDark, isMe: isMe)
        : (isMe && !isPixel
              ? Colors.white.withValues(alpha: 0.85)
              : MekaarColors.textSecondaryOf(context));

    final innerBox = Container(
      margin: useResolverColors
          ? EdgeInsets.zero
          : const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: quoteBg,
        borderRadius: (isPixel || isMecha)
            ? BorderRadius.zero
            : BorderRadius.circular(6),
        border: Border(left: BorderSide(color: accentColor, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            senderTitle,
            style: resolveBubbleTextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: titleColor,
              fontFamily: fontFamily,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Text(
            previewText,
            style: resolveBubbleTextStyle(
              fontSize: 11,
              color: bodyColor,
              fontFamily: fontFamily,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
    final box = useResolverColors
        ? Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: BubbleContentScrim(
              scrimColor: contentScrimColor,
              padding: EdgeInsets.zero,
              child: innerBox,
            ),
          )
        : innerBox;

    if (!canTap) return box;

    return Semantics(
      button: true,
      excludeSemantics: true,
      label: 'Lihat pesan yang dibalas dari $senderTitle',
      onTap: () => onReplyTap!(replyId),
      child: MekaarFocusable(
        borderRadius: BorderRadius.circular(10),
        onActivate: () => onReplyTap!(replyId),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onReplyTap!(replyId),
          child: box,
        ),
      ),
    );
  }
}

class _PendingSentinelEscalator extends StatefulWidget {
  final String content;
  final DateTime createdAt;
  final Widget Function(BuildContext context, E2eeSentinelKind kind) builder;

  const _PendingSentinelEscalator({
    required this.content,
    required this.createdAt,
    required this.builder,
  });

  @override
  State<_PendingSentinelEscalator> createState() =>
      _PendingSentinelEscalatorState();
}

class _PendingSentinelEscalatorState extends State<_PendingSentinelEscalator> {
  Timer? _staleTimer;

  @override
  void initState() {
    super.initState();
    _scheduleTimer();
  }

  @override
  void didUpdateWidget(covariant _PendingSentinelEscalator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.content != widget.content ||
        oldWidget.createdAt != widget.createdAt) {
      _scheduleTimer();
    }
  }

  void _scheduleTimer() {
    _staleTimer?.cancel();
    _staleTimer = null;
    final remaining = E2eeSentinelPresenter.remainingUntilPendingStale(
      widget.content,
      createdAt: widget.createdAt,
    );
    if (remaining != null) {
      _staleTimer = Timer(remaining, () {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _staleTimer?.cancel();
    _staleTimer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kind = E2eeSentinelPresenter.classify(
          widget.content,
          createdAt: widget.createdAt,
        ) ??
        E2eeSentinelKind.unrecoverableCounter;
    return widget.builder(context, kind);
  }
}

// ─────────────────────────────────────────
// Emoji Detection & Dynamic Scaling Helpers
// ─────────────────────────────────────────
int _getEmojiOnlyCount(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 0;

  final chars = trimmed.characters;
  if (chars.length > 4) return 0;

  if (_emojiOnlyRegex.hasMatch(trimmed)) {
    return chars.length;
  }
  return 0;
}

double _getEmojiFontSize(int count) {
  switch (count) {
    case 1:
      return 52.0;
    case 2:
      return 42.0;
    case 3:
      return 34.0;
    case 4:
      return 28.0;
    default:
      return 16.0;
  }
}
