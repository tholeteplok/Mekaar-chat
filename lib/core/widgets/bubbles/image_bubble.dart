import 'dart:math' as math;
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../../features/chat/providers/private_vault_provider.dart';
import '../../../features/chat/providers/screen_protection_provider.dart';
import '../../constants/colors.dart';
import '../../constants/comic_theme_tokens.dart';
import '../../constants/dimensions.dart';
import '../../constants/icons.dart';
import '../../constants/media_attachment_limits.dart';
import '../../constants/motion.dart';
import '../../utils/e2ee_sentinel_presenter.dart';
import '../animations.dart';
import '../comic_theme_widgets.dart';
import '../mekaar_snackbar.dart';
import 'bubble_media_helper.dart';
import 'frameless_timestamp_pill.dart';
import 'media_outline_frame.dart';
import 'media_preview_size_resolver.dart';
import 'media_sending_overlay.dart';
import 'full_screen_image_viewer.dart';
import 'read_receipt_icon.dart';
import 'themed_bubble_container.dart';
import 'view_once_store.dart';

/// Bungkus image bubble agar pesan "Sekali Lihat" tersembunyi setelah dibuka
/// serta mendukung layout frameless, caption ala Telegram & WhatsApp,
/// dan transisi Hero mulus untuk media yang tidak dilindungi.
class ImageBubble extends ConsumerStatefulWidget {
  final Message message;
  final Color textColor;
  final bool isSticker;
  final bool isComic;
  final bool isMe;
  final BorderRadius borderRadius;
  final bool isPureFrameless;
  final bool isSelected;
  final bool hasReactions;
  final ReadReceiptStatus? receiptStatus;
  final String caption;
  final Widget? metaWidget;
  final Color? contentScrimColor;
  final VoidCallback onViewOnceOpened;
  final VoidCallback? onSaveToVault;

  const ImageBubble({
    super.key,
    required this.message,
    required this.textColor,
    this.isSticker = false,
    this.isComic = false,
    this.isMe = false,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.isPureFrameless = false,
    this.isSelected = false,
    this.hasReactions = false,
    this.receiptStatus,
    this.caption = '',
    this.metaWidget,
    this.contentScrimColor,
    required this.onViewOnceOpened,
    this.onSaveToVault,
  });

  @override
  ConsumerState<ImageBubble> createState() => _ImageBubbleState();
}

class _ImageBubbleState extends ConsumerState<ImageBubble> {
  double? _resolvedAspectRatio;
  String? _probedFilePath;

  @override
  void didUpdateWidget(covariant ImageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id ||
        oldWidget.message.mediaUrl != widget.message.mediaUrl) {
      _resolvedAspectRatio = null;
      _probedFilePath = null;
    }
  }

  double? _currentAspectRatio() {
    if (widget.message.isViewOnce || widget.isSticker) return null;
    final dims = parseMediaDimensions(widget.message);
    final payloadRatio = aspectRatioFromDimensions(dims?.width, dims?.height);
    if (payloadRatio != null) return payloadRatio;
    return getCachedMediaAspectRatio(widget.message.id) ??
        _resolvedAspectRatio;
  }

  void _scheduleDimensionProbeIfNeeded(File file) {
    if (widget.message.isViewOnce || widget.isSticker) return;
    if (_currentAspectRatio() != null || _probedFilePath == file.path) return;
    _probedFilePath = file.path;
    final targetMessageId = widget.message.id;
    unawaited(
      probeImageFileDimensions(file).then((dims) {
        if (dims == null) return;
        registerMediaAspectRatio(targetMessageId, dims.width, dims.height);
        if (!mounted || widget.message.id != targetMessageId) return;
        final nextRatio = dims.width / dims.height;
        if (_resolvedAspectRatio != nextRatio) {
          setState(() => _resolvedAspectRatio = nextRatio);
        }
      }),
    );
  }

  void _openViewer(
    BuildContext context,
    File file, {
    File? tempFileToPurge,
    Object? heroTag,
  }) {
    if (heroTag != null) {
      Navigator.push(
        context,
        PageRouteBuilder<void>(
          opaque: false,
          barrierColor: Colors.black87,
          transitionDuration: context.motion(MekaarMotion.normal),
          reverseTransitionDuration: context.motion(MekaarMotion.normal),
          pageBuilder: (_, _, _) => FullScreenImageViewer(
            imageProvider: FileImage(file),
            tempFileToPurge: tempFileToPurge,
            onSaveToVault: widget.onSaveToVault,
            heroTag: heroTag,
          ),
          transitionsBuilder: (_, anim, _, child) =>
              FadeTransition(opacity: anim, child: child),
        ),
      );
    } else {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => FullScreenImageViewer(
            imageProvider: FileImage(file),
            tempFileToPurge: tempFileToPurge,
            onSaveToVault: widget.onSaveToVault,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final textColor = widget.textColor;
    final isSticker = widget.isSticker;
    final borderRadius = widget.borderRadius;
    final contentScrimColor = widget.contentScrimColor;
    final onViewOnceOpened = widget.onViewOnceOpened;
    final isViewOnce = message.isViewOnce;

    if (isViewOnce) {
      return FutureBuilder<bool>(
        future: ViewOnceStore.isViewed(message.id),
        initialData: message.isOpened,
        builder: (ctx, snap) {
          final alreadyViewed = message.isOpened || (snap.data ?? false);
          if (alreadyViewed) {
            return _viewOnceHidden(textColor);
          }
          final payload = parseMediaPayload(message);
          Future<void> handleViewOnceTap() async {
            onViewOnceOpened();
            try {
              ref
                  .read(chatActionsProvider)
                  .markViewOnceOpened(message.id);
            } catch (_) {}

            if (ctx.mounted && message.mediaUrl != null) {
              final file = await getOrDecryptMedia(
                messageId: message.id,
                url: message.mediaUrl,
                isEncrypted: message.isEncrypted,
                fileKeyB64: payload.fileKeyB64,
                roomId: message.roomId,
                isViewOnce: message.isViewOnce,
              );
              if (file != null && ctx.mounted) {
                await Navigator.push(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) => FullScreenImageViewer(
                      imageProvider: FileImage(file),
                      tempFileToPurge: file,
                    ),
                  ),
                );
                if (file.existsSync()) {
                  unawaited(
                    AegisShredderService.instance.shredFile(file.path),
                  );
                }
              }
            }
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                button: true,
                image: true,
                excludeSemantics: true,
                label: 'Foto sekali lihat, ketuk untuk membuka',
                onTap: handleViewOnceTap,
                child: MekaarFocusable(
                  borderRadius: BorderRadius.circular(MekaarRadius.sub),
                  onActivate: handleViewOnceTap,
                  child: GestureDetector(
                    onTap: handleViewOnceTap,
                    child: Container(
                  height: 180,
                  width: 220,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(MekaarRadius.sub),
                  ),
                  child: const Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          MekaarIcons.visibilityOff,
                          color: Colors.white,
                          size: 30,
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Media Sekali Lihat — Ketuk untuk membuka',
                          style: TextStyle(color: Colors.white, fontSize: 11),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              ),
              ),
              if (payload.caption.isNotEmpty) ...[
                const SizedBox(height: 6),
                BubbleContentScrim(
                  scrimColor: contentScrimColor,
                  child: Text(
                    payload.caption,
                    style: TextStyle(color: textColor, fontSize: 14),
                  ),
                ),
              ],
            ],
          );
        },
      );
    }

    // Evaluasi aturan privasi dan proteksi layar untuk Hero
    final isScreenProtected =
        ref
            .watch(roomScreenProtectionProvider(message.roomId))
            .valueOrNull
            ?.effective ??
        false;
    final isCloaked = ref
        .watch(cloakedRoomIdsProvider)
        .contains(message.roomId);
    final allowHero = !isScreenProtected && !isCloaked;
    final heroTag = allowHero ? 'chat-media-${message.id}' : null;

    // 1. Cek memory cache sinkron (RAM & disk sync): jika ada, render langsung tanpa FutureBuilder & tanpa kedipan!
    final cached = getDecryptedFromMemory(message.id, message.mediaUrl);
    if (cached != null) {
      return _buildImageContent(context, cached, heroTag: heroTag);
    }

    // 2. Jika sentinel atau sudah tercatat gagal pada pasangan (url, key) yang sama,
    // render placeholder statis langsung tanpa FutureBuilder maupun spinner.
    final payload = parseMediaPayload(message);
    if (E2eeSentinelPresenter.isSentinel(message.content) ||
        hasFailedMediaInMemory(
          message.id,
          url: message.mediaUrl,
          isEncrypted: message.isEncrypted,
          fileKeyB64: payload.fileKeyB64,
        )) {
      return _buildUnavailablePlaceholder(context);
    }

    // 3. Jika belum ada di memori RAM/disk, muat via FutureBuilder sekali saja
    return FutureBuilder<File?>(
      future: getOrDecryptMedia(
        messageId: message.id,
        url: message.mediaUrl,
        isEncrypted: message.isEncrypted,
        fileKeyB64: payload.fileKeyB64,
        roomId: message.roomId,
        isViewOnce: message.isViewOnce,
      ),
      builder: (context, snapshot) {
        final file = snapshot.data;
        if (snapshot.connectionState == ConnectionState.waiting &&
            file == null) {
          Widget buildPlaceholder(double width, double height) => Container(
                height: height,
                width: width,
                decoration: BoxDecoration(
                  color: MekaarColors.surface2Of(context),
                  borderRadius: borderRadius,
                  border: isSticker
                      ? null
                      : Border.all(
                          color: MekaarColors.mediaOutlineOf(context),
                          width: MekaarSizes.mediaOutlineWidth,
                        ),
                ),
                child: Center(
                  child: message.isSending
                      ? const MediaSendingOverlay(
                          statusText: 'Mengirim foto...',
                        )
                      : Container(
                          width: 32,
                          height: 32,
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.2),
                            shape: BoxShape.circle,
                          ),
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: MekaarColors.accentOf(context),
                          ),
                        ),
                ),
              );

          if (isSticker) {
            return buildPlaceholder(140, 140);
          }

          return LayoutBuilder(
            builder: (context, constraints) {
              final availableMaxW = constraints.maxWidth.isFinite
                  ? constraints.maxWidth
                  : MediaQuery.sizeOf(context).width * 0.72;
              final previewSize = resolveChatMediaPreviewSize(
                maxWidth: availableMaxW,
                aspectRatio: _currentAspectRatio(),
              );
              return buildPlaceholder(previewSize.width, previewSize.height);
            },
          );
        }

        if (file == null) {
          return _buildUnavailablePlaceholder(context);
        }

        return _buildImageContent(context, file, heroTag: heroTag);
      },
    );
  }

  Widget _buildUnavailablePlaceholder(BuildContext context) {
    final isSticker = widget.isSticker;
    final message = widget.message;
    final borderRadius = widget.borderRadius;
    final isExpired = !isSticker &&
        MediaAttachmentLimits.isServerMediaExpired(message.createdAt);
    void handleExpiredTap() {
      MekaarSnackbar.warning(
        context,
        MediaAttachmentLimits.expiredMediaMessage,
      );
    }

    return Semantics(
      button: isExpired,
      excludeSemantics: isExpired,
      label: isExpired ? 'Media kedaluwarsa' : null,
      onTap: isExpired ? handleExpiredTap : null,
      child: MekaarFocusable(
        enabled: isExpired,
        borderRadius: borderRadius,
        onActivate: isExpired ? handleExpiredTap : null,
        child: GestureDetector(
          onTap: isExpired ? handleExpiredTap : null,
          child: Container(
            height: isSticker ? 120 : 180,
            width: isSticker ? 120 : 220,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context),
              borderRadius: borderRadius,
              border: isSticker
                  ? null
                  : Border.all(
                      color: MekaarColors.mediaOutlineOf(context),
                      width: MekaarSizes.mediaOutlineWidth,
                    ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  MekaarIcons.brokenImage,
                  color: MekaarColors.textMutedOf(context),
                ),
                if (isExpired) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Dihapus dari server (> ${MediaAttachmentLimits.serverRetentionDays} hari)',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: MekaarColors.textMutedOf(context),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static final DateFormat _timeFormat = DateFormat('HH:mm');

  Widget _buildImageContent(
    BuildContext context,
    File file, {
    Object? heroTag,
  }) {
    final message = widget.message;
    final textColor = widget.textColor;
    final isSticker = widget.isSticker;
    final isComic = widget.isComic;
    final isMe = widget.isMe;
    final borderRadius = widget.borderRadius;
    final isPureFrameless = widget.isPureFrameless;
    final isSelected = widget.isSelected;
    final hasReactions = widget.hasReactions;
    final receiptStatus = widget.receiptStatus;
    final caption = widget.caption;
    final metaWidget = widget.metaWidget;
    final contentScrimColor = widget.contentScrimColor;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (isSticker) {
      final stickerCacheWidth = (160 * dpr).round().clamp(160, 480);
      Widget stickerWidget = ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: 160,
          maxHeight: 160,
          minWidth: 80,
          minHeight: 80,
        ),
        child: Image.file(
          file,
          fit: BoxFit.contain,
          cacheWidth: stickerCacheWidth,
          filterQuality: FilterQuality.medium,
        ),
      );

      if (isSelected) {
        stickerWidget = DecoratedBox(
          decoration: BoxDecoration(
            color: MekaarColors.blue.withValues(
              alpha: Theme.of(context).brightness == Brightness.dark
                  ? 0.35
                  : 0.22,
            ),
            borderRadius: BorderRadius.circular(MekaarRadius.sub),
          ),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: stickerWidget,
          ),
        );
      }

      return stickerWidget;
    }

    _scheduleDimensionProbeIfNeeded(file);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableMaxW = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width * 0.72;
        final previewSize = resolveChatMediaPreviewSize(
          maxWidth: availableMaxW,
          aspectRatio: _currentAspectRatio(),
        );
        final imageCacheWidth = (previewSize.width * dpr).round().clamp(
          300,
          1080,
        );

        Widget imageFileWidget = Image.file(
          file,
          width: previewSize.width,
          height: previewSize.height,
          fit: BoxFit.cover,
          cacheWidth: imageCacheWidth,
          filterQuality: FilterQuality.medium,
        );
        if (heroTag != null) {
          imageFileWidget = Hero(tag: heroTag, child: imageFileWidget);
        }

        if (isPureFrameless) {
          final contentStack = Stack(
            alignment: Alignment.bottomRight,
            children: [
              imageFileWidget,
              if (isSelected)
                Positioned.fill(
                  child: Container(
                    color: MekaarColors.blue.withValues(
                      alpha: Theme.of(context).brightness == Brightness.dark
                          ? 0.35
                          : 0.22,
                    ),
                  ),
                ),
              Positioned(
                bottom: hasReactions ? 22 : 6,
                right: 8,
                child: metaWidget ??
                    FramelessTimestampPill(
                      formattedTime:
                          _timeFormat.format(message.createdAt.toLocal()),
                      isMe: isMe,
                      isDeleted: message.isDeleted,
                      isEdited: message.isEdited,
                      hasAutoDelete: message.autoDeleteAt != null,
                      receiptStatus: isMe
                          ? (receiptStatus ?? ReadReceiptStatus.sent)
                          : null,
                    ),
              ),
            ],
          );

          if (isComic) {
            final palette = MekaarComicPalette.of(context);
            final innerRad = math.max(
              2.0,
              MekaarComicMetrics.panelRadius -
                  MekaarComicMetrics.mediaBorderWidth,
            );
            return Semantics(
              button: true,
              image: true,
              excludeSemantics: true,
              label: 'Foto obrolan',
              onTap: () => _openViewer(context, file, heroTag: heroTag),
              child: MekaarFocusable(
                borderRadius:
                    BorderRadius.circular(MekaarComicMetrics.panelRadius),
                onActivate: () => _openViewer(context, file, heroTag: heroTag),
                child: GestureDetector(
                  onTap: () => _openViewer(context, file, heroTag: heroTag),
                  child: Container(
                    decoration: ComicPanelDecoration.panel(
                      backgroundColor: palette.paperBg,
                      borderColor: isMe
                          ? palette.outgoingBorder
                          : palette.incomingBorder,
                      shadowColor: palette.hardShadow,
                      borderWidth: MekaarComicMetrics.mediaBorderWidth,
                      borderRadius: BorderRadius.circular(
                        MekaarComicMetrics.panelRadius,
                      ),
                      shadowOffset: MekaarComicMetrics.shadowOffset,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(innerRad),
                      child: contentStack,
                    ),
                  ),
                ),
              ),
            );
          }

          return Semantics(
            button: true,
            image: true,
            excludeSemantics: true,
            label: 'Foto obrolan',
            onTap: () => _openViewer(context, file, heroTag: heroTag),
            child: MekaarFocusable(
              borderRadius: borderRadius,
              onActivate: () => _openViewer(context, file, heroTag: heroTag),
              child: GestureDetector(
                onTap: () => _openViewer(context, file, heroTag: heroTag),
                child: MekaarMediaOutlineFrame(
                  borderRadius: borderRadius,
                  child: contentStack,
                ),
              ),
            ),
          );
        }

        final hasCaption = caption.isNotEmpty;
        final previewStack = Stack(
          children: [
            imageFileWidget,
            if (message.isSending)
              const Positioned.fill(
                child: Center(
                  child: MediaSendingOverlay(statusText: 'Mengirim foto...'),
                ),
              ),
            if (isSelected)
              Positioned.fill(
                child: Container(
                  color: MekaarColors.blue.withValues(
                    alpha: Theme.of(context).brightness == Brightness.dark
                        ? 0.35
                        : 0.22,
                  ),
                ),
              ),
          ],
        );

        final Widget clippedPreview;
        if (isComic) {
          final palette = MekaarComicPalette.of(context);
          final innerRad = math.max(
            2.0,
            MekaarComicMetrics.panelRadius -
                MekaarComicMetrics.mediaBorderWidth,
          );
          clippedPreview = Container(
            decoration: BoxDecoration(
              border: Border.all(
                color: isMe ? palette.outgoingBorder : palette.incomingBorder,
                width: MekaarComicMetrics.mediaBorderWidth,
              ),
              borderRadius:
                  BorderRadius.circular(MekaarComicMetrics.panelRadius),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(innerRad),
              child: previewStack,
            ),
          );
        } else {
          clippedPreview = MekaarMediaOutlineFrame(
            borderRadius: BorderRadius.only(
              topLeft: borderRadius.topLeft,
              topRight: borderRadius.topRight,
              bottomLeft: hasCaption ? Radius.zero : borderRadius.bottomLeft,
              bottomRight: hasCaption ? Radius.zero : borderRadius.bottomRight,
            ),
            child: previewStack,
          );
        }

        return Semantics(
          button: true,
          image: true,
          excludeSemantics: true,
          label: message.isSending
              ? (hasCaption
                    ? 'Sedang mengirim foto: $caption'
                    : 'Sedang mengirim foto')
              : (hasCaption ? 'Foto: $caption' : 'Foto obrolan'),
          onTap: () => _openViewer(context, file, heroTag: heroTag),
          child: MekaarFocusable(
            borderRadius: borderRadius,
            onActivate: () => _openViewer(context, file, heroTag: heroTag),
            child: GestureDetector(
              onTap: () => _openViewer(context, file, heroTag: heroTag),
              child: SizedBox(
                width: previewSize.width,
                child: Column(
                  crossAxisAlignment: isMe
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    clippedPreview,
                    if (hasCaption)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 7, 10, 4),
                        child: BubbleContentScrim(
                          scrimColor: isComic ? null : contentScrimColor,
                          child: Column(
                            crossAxisAlignment: isMe
                                ? CrossAxisAlignment.end
                                : CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                caption,
                                textAlign: isMe
                                    ? TextAlign.right
                                    : TextAlign.left,
                                style: TextStyle(
                                  color: textColor,
                                  fontSize: 15,
                                  height: 1.35,
                                ),
                              ),
                              if (metaWidget != null) ...[
                                const SizedBox(height: 2),
                                metaWidget,
                              ],
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _viewOnceHidden(Color textColor) {
    return Container(
      height: 180,
      width: 220,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(MekaarRadius.sub),
      ),
      child: const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              MekaarIcons.visibilityOff,
              color: Color(0xFFE2EEFF),
              size: 30,
            ),
            SizedBox(height: 6),
            Text(
              'Media sudah dilihat',
              style: TextStyle(
                color: Color(0xFFE2EEFF),
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
