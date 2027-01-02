import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../../data/models/message_model.dart';
import '../../../features/chat/providers/screen_protection_provider.dart';
import '../../../features/settings/providers/chat_theme_provider.dart';
import '../../constants/colors.dart';
import '../../constants/comic_theme_tokens.dart';
import '../../constants/icons.dart';
import '../../constants/motion.dart';
import '../../theme/chat_preset_resolver.dart';
import '../../utils/e2ee_sentinel_presenter.dart';
import '../animations.dart';
import '../avatar.dart';
import '../comic_theme_widgets.dart';
import 'bubble_media_helper.dart';
import 'full_screen_image_viewer.dart';
import 'media_outline_frame.dart';
import 'media_sending_overlay.dart';
import 'read_receipt_icon.dart';
import 'themed_bubble_container.dart';

/// Bubble album kolase tersentralisasi untuk 2–4+ pesan foto berturut-turut
/// yang memiliki `album_id` terenkripsi yang sama.
class MediaAlbumBubble extends ConsumerWidget {
  final List<Message> messages;
  final bool isMe;
  final bool isSelected;
  final bool isSelectionMode;
  final String? senderName;
  final String? senderAvatarUrl;
  final bool showSenderAvatar;
  final VoidCallback? onSenderTap;
  final VoidCallback? onSelectionTap;
  final VoidCallback? onSelectionLongPress;
  final bool showReadReceipts;
  final DateTime? otherLastReadAt;
  final void Function(Message msg)? onSaveToVault;

  const MediaAlbumBubble({
    super.key,
    required this.messages,
    required this.isMe,
    this.isSelected = false,
    this.isSelectionMode = false,
    this.senderName,
    this.senderAvatarUrl,
    this.showSenderAvatar = false,
    this.onSenderTap,
    this.onSelectionTap,
    this.onSelectionLongPress,
    this.showReadReceipts = true,
    this.otherLastReadAt,
    this.onSaveToVault,
  });

  static final DateFormat _timeFormat = DateFormat('HH:mm');

  String _extractSharedCaption() {
    for (final msg in messages) {
      final caption = parseMediaPayload(msg).caption.trim();
      if (caption.isNotEmpty) return caption;
    }
    return '';
  }

  ReadReceiptStatus? _resolveReceiptStatus(Message latest) {
    if (!isMe) return null;
    if (latest.isSending) return ReadReceiptStatus.pending;
    if (otherLastReadAt != null &&
        !latest.createdAt.isAfter(otherLastReadAt!)) {
      return ReadReceiptStatus.read;
    }
    return ReadReceiptStatus.delivered;
  }

  Future<void> _openAlbumViewer(
    BuildContext context,
    int tappedIndex,
    bool allowHero,
  ) async {
    final items = <AlbumViewerItem>[];
    for (final msg in messages) {
      final payload = parseMediaPayload(msg);
      final cached = getDecryptedFromMemory(msg.id, msg.mediaUrl);
      final file = cached ??
          await getOrDecryptMedia(
            messageId: msg.id,
            url: msg.mediaUrl,
            isEncrypted: msg.isEncrypted,
            fileKeyB64: payload.fileKeyB64,
            roomId: msg.roomId,
            isViewOnce: msg.isViewOnce,
          );
      if (file == null) continue;
      items.add(
        AlbumViewerItem(
          imageProvider: FileImage(file),
          heroTag: allowHero ? 'chat-media-${msg.id}' : null,
          caption: payload.caption,
          onSaveToVault: onSaveToVault != null && isMessageEligibleForVault(msg)
              ? () => onSaveToVault!(msg)
              : null,
        ),
      );
    }

    if (items.isEmpty || !context.mounted) return;
    final safeIndex = tappedIndex.clamp(0, items.length - 1);

    await Navigator.push(
      context,
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: Colors.black87,
        transitionDuration: context.motion(MekaarMotion.normal),
        reverseTransitionDuration: context.motion(MekaarMotion.normal),
        pageBuilder: (_, _, _) => FullScreenImageViewer.album(
          items: items,
          initialIndex: safeIndex,
        ),
        transitionsBuilder: (_, anim, _, child) =>
            FadeTransition(opacity: anim, child: child),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (messages.isEmpty) return const SizedBox.shrink();

    final latest = messages.last;
    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ??
        const ChatThemePreference();
    final isComic = ChatPresetResolver.isComicBubbleStyle(chatPref);
    final comicPalette = MekaarComicPalette.of(context);
    final activeFontFamily = chatPref.effectiveFontFamily;
    final spec = ChatPresetResolver.getBubbleSpec(
      chatPref,
      context,
      isMe: isMe,
      fontFamily: activeFontFamily,
    );

    final isScreenProtected =
        ref
            .watch(roomScreenProtectionProvider(latest.roomId))
            .valueOrNull
            ?.effective ??
        false;
    final allowHero = !isScreenProtected;
    final sharedCaption = _extractSharedCaption();
    final receiptStatus = _resolveReceiptStatus(latest);
    final gradColors = spec.gradient is LinearGradient
        ? (spec.gradient! as LinearGradient).colors
        : const <Color>[];
    final canvasBg = MekaarColors.backgroundOf(context);
    final baseBg1 = MekaarColors.compositeOver(spec.backgroundColor, canvasBg);
    final baseBg2 = gradColors.length >= 2
        ? MekaarColors.compositeOver(gradColors.last, canvasBg)
        : null;
    final scrimColor = isComic ? null : spec.contentScrimColor;
    final isCustomColors = !isComic && chatPref.useCustomBubbleColors;
    final bg1 = scrimColor != null
        ? MekaarColors.compositeOver(scrimColor, baseBg1)
        : baseBg1;
    final bg2 = baseBg2 != null
        ? (scrimColor != null
              ? MekaarColors.compositeOver(scrimColor, baseBg2)
              : baseBg2)
        : null;
    final metaColor = MekaarColors.metaInkFor(bg1, bg2);
    final albumWidth = (MediaQuery.sizeOf(context).width * 0.72).clamp(
      210.0,
      300.0,
    );

    final canFocusBubble = isSelectionMode || onSelectionLongPress != null;
    final bubbleBody = MekaarFocusable(
      enabled: canFocusBubble,
      borderRadius: BorderRadius.circular(14),
      onActivate: isSelectionMode ? onSelectionTap : onSelectionLongPress,
      child: GestureDetector(
        onTap: isSelectionMode ? onSelectionTap : null,
        onLongPress: onSelectionLongPress,
        child: ThemedBubbleContainer(
        spec: spec,
        isMe: isMe,
        isSelected: isSelected,
        selectionColor: MekaarColors.blue.withValues(alpha: 0.25),
        customPadding: const EdgeInsets.all(6),
        constraints: BoxConstraints(
          maxWidth:
              albumWidth + 12 + ThemedBubbleContainer.tailInsetFor(spec.tailType),
        ),
        child: Column(
          crossAxisAlignment: isMe
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isMe && senderName != null && senderName!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                child: isComic
                    ? ComicNameplate(
                        senderName: senderName!,
                        senderKey: latest.senderId,
                        onTap: onSenderTap,
                      )
                    : BubbleContentScrim(
                        scrimColor: isCustomColors ? scrimColor : null,
                        child: Text(
                          senderName!,
                          style: resolveBubbleTextStyle(
                            color: isCustomColors
                                ? spec.textColor
                                : MekaarColors.primaryOf(context),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            fontFamily: activeFontFamily,
                          ),
                        ),
                      ),
              ),
            if (isComic)
              Container(
                decoration: BoxDecoration(
                  color: comicPalette.hardShadow,
                  border: Border.all(
                    color: isMe
                        ? comicPalette.outgoingBorder
                        : comicPalette.incomingBorder,
                    width: MekaarComicMetrics.mediaBorderWidth,
                  ),
                  borderRadius: BorderRadius.circular(
                    MekaarComicMetrics.panelRadius,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    math.max(
                      2.0,
                      MekaarComicMetrics.panelRadius -
                          MekaarComicMetrics.mediaBorderWidth,
                    ),
                  ),
                  child: SizedBox(
                    width: albumWidth,
                    child: _buildCollageGrid(context, albumWidth, allowHero),
                  ),
                ),
              )
            else
              MekaarMediaOutlineFrame(
                borderRadius: spec.shapeType == BubbleShapeType.solarLeafBox
                    ? spec.borderRadius
                    : BorderRadius.circular(12),
                child: SizedBox(
                  width: albumWidth,
                  child: _buildCollageGrid(context, albumWidth, allowHero),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 4, 2),
              child: BubbleContentScrim(
                scrimColor: scrimColor,
                child: Column(
                  crossAxisAlignment: isMe
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (sharedCaption.isNotEmpty) ...[
                      Text(
                        sharedCaption,
                        textAlign: isMe ? TextAlign.right : TextAlign.left,
                        style: resolveBubbleTextStyle(
                          color: spec.textColor,
                          fontSize: 14.5,
                          height: 1.38,
                          fontFamily: activeFontFamily,
                        ),
                      ),
                      const SizedBox(height: 4),
                    ],
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: isMe
                          ? MainAxisAlignment.end
                          : MainAxisAlignment.start,
                      children: [
                        Text(
                          _timeFormat.format(latest.createdAt.toLocal()),
                          style: TextStyle(
                            fontSize: 11,
                            color: metaColor,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        if (isMe && showReadReceipts && receiptStatus != null) ...[
                          const SizedBox(width: 4),
                          ReadReceiptIcon(
                            status: receiptStatus,
                            color: metaColor,
                            readColor: isComic
                                ? comicPalette.readCheck
                                : MekaarColors.readReceiptColorFor(bg1, bg2),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Row(
        mainAxisAlignment:
            isMe ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!isMe && showSenderAvatar) ...[
            if (isComic)
              ComicPortraitFrame(
                size: MekaarComicMetrics.portraitSize,
                initial: senderName ?? '?',
                imageUrl: senderAvatarUrl,
                onTap: onSenderTap,
              )
            else
              Semantics(
                button: onSenderTap != null,
                excludeSemantics: true,
                label: 'Lihat profil ${senderName ?? 'pengirim'}',
                onTap: onSenderTap,
                child: MekaarFocusable(
                  enabled: onSenderTap != null,
                  borderRadius: BorderRadius.circular(999),
                  onActivate: onSenderTap,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onSenderTap,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: onSenderTap != null ? 48 : 0,
                        minHeight: onSenderTap != null ? 48 : 0,
                      ),
                      child: Center(
                        widthFactor: 1.0,
                        heightFactor: 1.0,
                        child: Avatar(
                          initial: senderName ?? '?',
                          imageUrl: senderAvatarUrl,
                          size: 30,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            const SizedBox(width: 6),
          ],
          bubbleBody,
        ],
      ),
    );
  }

  Widget _buildCollageGrid(
    BuildContext context,
    double albumWidth,
    bool allowHero,
  ) {
    const gap = 2.5;
    if (messages.length == 2) {
      return SizedBox(
        height: 190,
        child: Row(
          children: [
            Expanded(
              child: _buildTile(context, 0, albumWidth / 2, allowHero),
            ),
            const SizedBox(width: gap),
            Expanded(
              child: _buildTile(context, 1, albumWidth / 2, allowHero),
            ),
          ],
        ),
      );
    }

    if (messages.length == 3) {
      return SizedBox(
        height: 230,
        child: Row(
          children: [
            Expanded(
              flex: 3,
              child: _buildTile(context, 0, albumWidth * 0.6, allowHero),
            ),
            const SizedBox(width: gap),
            Expanded(
              flex: 2,
              child: Column(
                children: [
                  Expanded(
                    child: _buildTile(context, 1, albumWidth * 0.4, allowHero),
                  ),
                  const SizedBox(height: gap),
                  Expanded(
                    child: _buildTile(context, 2, albumWidth * 0.4, allowHero),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    // 4+ foto: grid 2x2 dengan badge +N pada tile ke-4 jika >4
    final extraCount = messages.length - 4;
    return SizedBox(
      height: 240,
      child: Column(
        children: [
          Expanded(
            child: Row(
              children: [
                Expanded(
                  child: _buildTile(context, 0, albumWidth / 2, allowHero),
                ),
                const SizedBox(width: gap),
                Expanded(
                  child: _buildTile(context, 1, albumWidth / 2, allowHero),
                ),
              ],
            ),
          ),
          const SizedBox(height: gap),
          Expanded(
            child: Row(
              children: [
                Expanded(
                  child: _buildTile(context, 2, albumWidth / 2, allowHero),
                ),
                const SizedBox(width: gap),
                Expanded(
                  child: _buildTile(
                    context,
                    3,
                    albumWidth / 2,
                    allowHero,
                    extraCount: extraCount > 0 ? extraCount : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTile(
    BuildContext context,
    int index,
    double logicalWidth,
    bool allowHero, {
    int? extraCount,
  }) {
    final msg = messages[index];
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cacheWidth = (logicalWidth * dpr).round().clamp(180, 640);
    final cached = getDecryptedFromMemory(msg.id, msg.mediaUrl);
    final payload = cached == null ? parseMediaPayload(msg) : null;

    Widget buildImage(File file) {
      Widget img = Image.file(
        file,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: cacheWidth,
        filterQuality: FilterQuality.medium,
      );
      if (allowHero) {
        img = Hero(tag: 'chat-media-${msg.id}', child: img);
      }
      if (extraCount != null && extraCount > 0) {
        img = Stack(
          fit: StackFit.expand,
          children: [
            img,
            ColoredBox(
              color: Colors.black.withValues(alpha: 0.52),
              child: Center(
                child: Text(
                  '+$extraCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
            if (msg.isSending)
              const Positioned(
                left: 0,
                right: 0,
                bottom: 6,
                child: Center(
                  child: MediaSendingOverlay(
                    statusText: 'Mengirim foto...',
                    compact: true,
                  ),
                ),
              ),
          ],
        );
      }
      if (msg.isSending && (extraCount == null || extraCount <= 0)) {
        img = Stack(
          fit: StackFit.expand,
          children: [
            img,
            const Center(
              child: MediaSendingOverlay(
                statusText: 'Mengirim foto...',
                compact: true,
              ),
            ),
          ],
        );
      }
      final tileCaption = (payload?.caption ?? parseMediaPayload(msg).caption).trim();
      final baseLabel = extraCount != null && extraCount > 0
          ? 'Foto ${index + 1} dari ${messages.length}, dan $extraCount foto lainnya'
          : 'Foto ${index + 1} dari ${messages.length}${tileCaption.isNotEmpty ? ': $tileCaption' : ''}';
      return Semantics(
        button: true,
        image: true,
        excludeSemantics: true,
        label: msg.isSending ? 'Sedang mengirim foto, $baseLabel' : baseLabel,
        onTap: isSelectionMode
            ? onSelectionTap
            : () => _openAlbumViewer(context, index, allowHero),
        child: MekaarFocusable(
          borderRadius: BorderRadius.circular(10),
          onActivate: isSelectionMode
              ? onSelectionTap
              : () => _openAlbumViewer(context, index, allowHero),
          child: GestureDetector(
            onTap: isSelectionMode
                ? onSelectionTap
                : () => _openAlbumViewer(context, index, allowHero),
            child: img,
          ),
        ),
      );
    }

    if (cached != null) {
      return buildImage(cached);
    }

    if (E2eeSentinelPresenter.isSentinel(msg.content) ||
        hasFailedMediaInMemory(
          msg.id,
          url: msg.mediaUrl,
          isEncrypted: msg.isEncrypted,
          fileKeyB64: payload!.fileKeyB64,
        )) {
      return Container(
        color: MekaarColors.surface2Of(context),
        child: Center(
          child: Icon(
            MekaarIcons.brokenImage,
            color: MekaarColors.textMutedOf(context),
          ),
        ),
      );
    }

    return FutureBuilder<File?>(
      future: getOrDecryptMedia(
        messageId: msg.id,
        url: msg.mediaUrl,
        isEncrypted: msg.isEncrypted,
        fileKeyB64: payload.fileKeyB64,
        roomId: msg.roomId,
        isViewOnce: msg.isViewOnce,
      ),
      builder: (context, snapshot) {
        final file = snapshot.data;
        if (file != null) {
          return buildImage(file);
        }
        return Container(
          color: MekaarColors.surface2Of(context),
          child: Center(
            child: snapshot.connectionState == ConnectionState.waiting
                ? SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: MekaarColors.accentOf(context),
                    ),
                  )
                : Icon(
                    MekaarIcons.brokenImage,
                    color: MekaarColors.textMutedOf(context),
                  ),
          ),
        );
      },
    );
  }
}
