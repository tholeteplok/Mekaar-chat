import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:video_compress/video_compress.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../constants/colors.dart';
import '../../constants/comic_theme_tokens.dart';
import '../../constants/dimensions.dart';
import '../../constants/media_attachment_limits.dart';
import '../../services/haptic_service.dart';
import '../animations.dart';
import '../mekaar_snackbar.dart';
import '../video/mekaar_video_player_controller.dart';
import '../video/mekaar_video_player_screen.dart';
import 'bubble_media_helper.dart';
import 'media_outline_frame.dart';
import 'media_preview_size_resolver.dart';
import 'media_sending_overlay.dart';
import 'read_receipt_icon.dart';
import 'themed_bubble_container.dart';
import 'view_once_store.dart';

/// Komponen bubble terpusat untuk pesan media video.
///
/// Mendukung:
/// 1. Tampilan thumbnail cerdas atau backdrop bergradien elegan.
/// 2. Tombol Play semi-transparan dengan loading spinner saat unduh/dekripsi.
/// 3. Peluncuran pemutar video internal layar penuh via [MekaarVideoPlayerScreen].
/// 4. Penanganan batas retensi server (7 hari).
/// 5. Caption teks, timestamp, dan tanda terima baca (read receipt).
class VideoBubble extends ConsumerStatefulWidget {
  final Message message;
  final Color textColor;
  final bool isComic;
  final bool isMe;
  final BorderRadius borderRadius;
  final bool isSelected;
  final ReadReceiptStatus? receiptStatus;
  final String caption;
  final Widget? metaWidget;
  final Color? contentScrimColor;
  final String? fontFamily;
  final VoidCallback? onSaveToVault;
  final Future<void> Function()? onOpenVideo;
  final VoidCallback? onViewOnceOpened;
  final MekaarVideoAdapterFactory? adapterFactory;
  final VideoPlaybackLifecycleService? lifecycleService;
  final Future<File?> Function()? mediaDownloaderOverride;

  const VideoBubble({
    super.key,
    required this.message,
    required this.textColor,
    this.isComic = false,
    this.isMe = false,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.isSelected = false,
    this.receiptStatus,
    this.caption = '',
    this.metaWidget,
    this.contentScrimColor,
    this.fontFamily,
    this.onSaveToVault,
    this.onOpenVideo,
    this.onViewOnceOpened,
    this.adapterFactory,
    this.lifecycleService,
    this.mediaDownloaderOverride,
  });

  @override
  ConsumerState<VideoBubble> createState() => _VideoBubbleState();
}

class _VideoBubbleState extends ConsumerState<VideoBubble> {
  bool _isDownloading = false;
  bool _isViewOnceConsumed = false;
  File? _thumbnailFile;
  double? _resolvedAspectRatio;
  String? _probedThumbnailPath;
  bool _isGeneratingThumbnail = false;

  VideoPlaybackLifecycleService get _lifecycle =>
      widget.lifecycleService ?? VideoPlaybackLifecycleService.instance;

  @override
  void initState() {
    super.initState();
    _isViewOnceConsumed = widget.message.isOpened;
    if (widget.message.isViewOnce && !_isViewOnceConsumed) {
      unawaited(_syncViewOnceState());
    }
    _syncLocalThumbnail(allowSetState: false);
  }

  @override
  void didUpdateWidget(covariant VideoBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id ||
        oldWidget.message.mediaUrl != widget.message.mediaUrl) {
      _thumbnailFile = null;
      _resolvedAspectRatio = null;
      _probedThumbnailPath = null;
      _isGeneratingThumbnail = false;
      _syncLocalThumbnail(allowSetState: false);
    }
  }

  void _syncLocalThumbnail({bool allowSetState = true}) {
    if (widget.message.isViewOnce) return;
    final targetId = widget.message.id;
    final cachedThumb = getCachedVideoThumbnail(targetId);
    if (cachedThumb != null) {
      if (allowSetState && mounted) {
        setState(() => _thumbnailFile = cachedThumb);
      } else {
        _thumbnailFile = cachedThumb;
      }
      if (_probedThumbnailPath != cachedThumb.path &&
          getCachedMediaAspectRatio(targetId) == null) {
        _probedThumbnailPath = cachedThumb.path;
        unawaited(
          probeImageFileDimensions(cachedThumb).then((dims) {
            if (dims == null) return;
            registerMediaAspectRatio(targetId, dims.width, dims.height);
            if (!mounted || widget.message.id != targetId) return;
            final nextRatio = dims.width / dims.height;
            if (_resolvedAspectRatio != nextRatio) {
              setState(() => _resolvedAspectRatio = nextRatio);
            }
          }),
        );
      }
      return;
    }

    final cachedVideo = getDecryptedFromMemory(
      targetId,
      widget.message.mediaUrl,
    );
    if (cachedVideo != null && !_isGeneratingThumbnail) {
      unawaited(_generateThumbnail(cachedVideo));
    }
  }

  double? _currentAspectRatio() {
    if (widget.message.isViewOnce) return null;
    // Prioritaskan rasio aktual dari thumbnail/cache lokal agar video lama
    // dengan metadata w/h terbalik ikut pulih otomatis.
    final localRatio =
        getCachedMediaAspectRatio(widget.message.id) ?? _resolvedAspectRatio;
    if (localRatio != null) return localRatio;
    final dims = parseMediaDimensions(widget.message);
    return aspectRatioFromDimensions(dims?.width, dims?.height);
  }

  Future<void> _syncViewOnceState() async {
    final viewed = await ViewOnceStore.isViewed(widget.message.id);
    if (mounted && viewed) {
      setState(() => _isViewOnceConsumed = true);
    }
  }

  Future<void> _generateThumbnail(File video) async {
    if (_isGeneratingThumbnail || widget.message.isViewOnce) return;
    _isGeneratingThumbnail = true;
    final targetId = widget.message.id;
    try {
      final thumb = await VideoCompress.getFileThumbnail(
        video.path,
        quality: 50,
        position: -1,
      );
      if (await thumb.exists()) {
        registerVideoThumbnail(targetId, thumb);
        final dims = await probeImageFileDimensions(thumb);
        if (dims != null) {
          registerMediaAspectRatio(targetId, dims.width, dims.height);
        }
        if (mounted && widget.message.id == targetId) {
          setState(() {
            _thumbnailFile = thumb;
            _probedThumbnailPath = thumb.path;
            if (dims != null) {
              _resolvedAspectRatio = dims.width / dims.height;
            }
          });
        }
      }
    } catch (_) {
      // Abaikan jika platform tidak mendukung VideoCompress, fallback ke backdrop kartu
    } finally {
      _isGeneratingThumbnail = false;
    }
  }

  Future<void> _handleTap() async {
    if (widget.message.isSending || _isDownloading) return;
    if (widget.onOpenVideo != null) {
      await widget.onOpenVideo!();
      return;
    }

    if (widget.message.isViewOnce && _isViewOnceConsumed) return;

    HapticService.trigger(MekaarHapticIntent.selection);

    final isViewOnce = widget.message.isViewOnce;
    final kind =
        isViewOnce ? VideoPlaybackKind.viewOnce : VideoPlaybackKind.regular;

    // 1. Untuk video biasa, coba dekripsi dari cache terenkripsi sandbox dulu
    if (!isViewOnce) {
      final cachedPlayable = await _lifecycle.tryDecryptCachedRegular(
        mediaId: widget.message.id,
        roomId: widget.message.roomId,
      );
      if (cachedPlayable != null && await cachedPlayable.exists()) {
        if (!mounted) {
          await _lifecycle.onPlayerClosed(
            playbackFile: cachedPlayable,
            kind: kind,
          );
          return;
        }
        await MekaarVideoPlayerScreen.open(
          context,
          file: cachedPlayable,
          kind: kind,
          caption: widget.caption,
          roomId: widget.message.roomId,
          adapterFactory: widget.adapterFactory,
          onClosed: (f, k) =>
              _lifecycle.onPlayerClosed(playbackFile: f, kind: k),
        );
        return;
      }
    }

    // 2. Cek apakah berkas di server telah melewati batas retensi (7 hari)
    final isExpired =
        MediaAttachmentLimits.isServerMediaExpired(widget.message.createdAt);
    if (isExpired) {
      if (mounted) {
        MekaarSnackbar.warning(
          context,
          MediaAttachmentLimits.expiredMediaMessage,
        );
      }
      return;
    }

    setState(() => _isDownloading = true);

    try {
      File? decrypted;
      if (widget.mediaDownloaderOverride != null) {
        decrypted = await widget.mediaDownloaderOverride!();
      } else {
        final payload = parseMediaPayload(widget.message);
        decrypted = await getOrDecryptMedia(
          messageId: widget.message.id,
          url: widget.message.mediaUrl,
          isEncrypted: widget.message.isEncrypted,
          fileKeyB64: payload.fileKeyB64,
          roomId: widget.message.roomId,
          isViewOnce: widget.message.isViewOnce,
        );
      }

      if (!mounted) return;

      if (decrypted == null || !await decrypted.exists()) {
        setState(() => _isDownloading = false);
        if (mounted) {
          MekaarSnackbar.error(context, 'Gagal mengunduh berkas video.');
        }
        return;
      }

      if (!isViewOnce) {
        unawaited(_generateThumbnail(decrypted));
      }

      final playableFile = await _lifecycle.preparePlayableFile(
        mediaId: widget.message.id,
        sourceFile: decrypted,
        kind: kind,
        roomId: widget.message.roomId,
      );

      if (!mounted) {
        await _lifecycle.onPlayerClosed(playbackFile: playableFile, kind: kind);
        return;
      }

      setState(() => _isDownloading = false);

      var consumedThisSession = false;
      await MekaarVideoPlayerScreen.open(
        context,
        file: playableFile,
        kind: kind,
        caption: widget.caption,
        roomId: widget.message.roomId,
        adapterFactory: widget.adapterFactory,
        onFirstFrameRendered: isViewOnce
            ? () {
                if (consumedThisSession) return;
                consumedThisSession = true;
                ViewOnceStore.markViewed(widget.message.id);
                widget.onViewOnceOpened?.call();
                try {
                  ref
                      .read(chatActionsProvider)
                      .markViewOnceOpened(widget.message.id);
                } catch (_) {}
                if (mounted) {
                  setState(() => _isViewOnceConsumed = true);
                }
              }
            : null,
        onClosed: (f, k) => _lifecycle.onPlayerClosed(playbackFile: f, kind: k),
      );
    } catch (_) {
      if (mounted) {
        setState(() => _isDownloading = false);
        MekaarSnackbar.error(context, 'Terjadi kesalahan saat memproses video.');
      }
    }
  }

  Widget _viewOnceHidden() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            SolarIconsOutline.eyeClosed,
            size: 18,
            color: widget.textColor.withValues(alpha: 0.7),
          ),
          const SizedBox(width: 8),
          Text(
            'Video sekali lihat sudah dibuka',
            style: TextStyle(
              color: widget.textColor.withValues(alpha: 0.7),
              fontStyle: FontStyle.italic,
              fontSize: 13.5,
              fontFamily: widget.fontFamily,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isViewOnce && _isViewOnceConsumed) {
      return _viewOnceHidden();
    }
    String? activeUploadLabel;
    if (widget.message.isSending) {
      try {
        final uploads =
            ref.watch(activeMediaUploadsProvider(widget.message.roomId));
        for (final upload in uploads) {
          if (upload.tempId == widget.message.id) {
            activeUploadLabel = upload.statusLabel;
            break;
          }
        }
      } catch (_) {}
    }
    final isPreparing = widget.message.isSending || _isDownloading;
    final statusText = widget.message.isSending
        ? (activeUploadLabel ?? 'Menyiapkan…')
        : 'Menyiapkan…';
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasCaption = widget.caption.trim().isNotEmpty;

    final imageBorderRadius = BorderRadius.only(
      topLeft: widget.borderRadius.topLeft,
      topRight: widget.borderRadius.topRight,
      bottomLeft: hasCaption ? Radius.zero : widget.borderRadius.bottomLeft,
      bottomRight: hasCaption ? Radius.zero : widget.borderRadius.bottomRight,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableMaxW = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width * 0.72;
        final previewSize = resolveChatMediaPreviewSize(
          maxWidth: availableMaxW,
          aspectRatio: _currentAspectRatio(),
        );
        final cardWidth = previewSize.width;
        final cardHeight = previewSize.height;

        final thumbnailBox = SizedBox(
          width: cardWidth,
          height: cardHeight,
          child: Stack(
            alignment: Alignment.center,
            fit: StackFit.expand,
            children: [
              // 1. Thumbnail atau Kartu Backdrop
              if (_thumbnailFile != null && _thumbnailFile!.existsSync())
                Image.file(
                  _thumbnailFile!,
                  width: cardWidth,
                  height: cardHeight,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                )
              else
                Container(
                  width: cardWidth,
                  height: cardHeight,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: isDark
                          ? const [Color(0xFF1E2638), Color(0xFF10141D)]
                          : const [Color(0xFF2A3447), Color(0xFF1B2230)],
                    ),
                  ),
                  child: Center(
                    child: Icon(
                      SolarIconsOutline.videocameraRecord,
                      size: 44,
                      color: Colors.white.withValues(alpha: 0.15),
                    ),
                  ),
                ),

              // 2. Kontras overlay gelap (lebih pekat saat mengompresi/menyiapkan)
              Container(
                color: Colors.black.withValues(
                  alpha: isPreparing
                      ? 0.56
                      : (_thumbnailFile != null ? 0.25 : 0.1),
                ),
              ),

              // 3. Badge "VIDEO" di pojok kiri atas
              Positioned(
                top: 8,
                left: 8,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        SolarIconsBold.videocamera,
                        size: 11,
                        color: Colors.white,
                      ),
                      SizedBox(width: 4),
                      Text(
                        'VIDEO',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // 4. Tombol Play / Bubble Gelap + Spinner + Label Status Jujur
              Center(
                child: isPreparing
                    ? MediaSendingOverlay(
                        statusText: statusText,
                        fontFamily: widget.fontFamily,
                      )
                    : Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.black.withValues(alpha: 0.55),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.8),
                            width: 1.5,
                          ),
                        ),
                        child: const Center(
                          child: Icon(
                            SolarIconsBold.play,
                            color: Colors.white,
                            size: 26,
                          ),
                        ),
                      ),
              ),

              // 5. Highlight Seleksi (jika sedang dipilih)
              if (widget.isSelected)
                Positioned.fill(
                  child: Container(
                    color: MekaarColors.blue.withValues(
                      alpha: isDark ? 0.35 : 0.22,
                    ),
                  ),
                ),

              // 6. Timestamp mengambang jika tidak memiliki teks caption
              if (!hasCaption && widget.metaWidget != null)
                Positioned(
                  bottom: 6,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(MekaarRadius.sub),
                    ),
                    child: widget.metaWidget!,
                  ),
                ),
            ],
          ),
        );

        final Widget videoFrame;
        if (widget.isComic) {
          final palette = MekaarComicPalette.of(context);
          final innerRad = math.max(
            2.0,
            MekaarComicMetrics.panelRadius -
                MekaarComicMetrics.mediaBorderWidth,
          );
          videoFrame = Container(
            decoration: BoxDecoration(
              border: Border.all(
                color: widget.isMe
                    ? palette.outgoingBorder
                    : palette.incomingBorder,
                width: MekaarComicMetrics.mediaBorderWidth,
              ),
              borderRadius:
                  BorderRadius.circular(MekaarComicMetrics.panelRadius),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(innerRad),
              child: thumbnailBox,
            ),
          );
        } else {
          videoFrame = MekaarMediaOutlineFrame(
            borderRadius: imageBorderRadius,
            child: thumbnailBox,
          );
        }

        return Semantics(
          button: !widget.message.isSending,
          excludeSemantics: true,
          label: isPreparing
              ? 'Video: $statusText'
              : (hasCaption
                  ? 'Video: ${widget.caption.trim()}, ketuk untuk memutar'
                  : 'Video, ketuk untuk memutar'),
          onTap: widget.message.isSending ? null : _handleTap,
          child: MekaarFocusable(
            enabled: !widget.message.isSending,
            borderRadius: widget.borderRadius,
            onActivate: _handleTap,
            child: GestureDetector(
              onTap: widget.message.isSending ? null : _handleTap,
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: cardWidth,
                child: Column(
                  crossAxisAlignment: widget.isMe
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    videoFrame,

                    // Teks Caption & Meta di bawah jika ada
                    if (hasCaption)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 7, 10, 4),
                        child: BubbleContentScrim(
                          scrimColor:
                              widget.isComic ? null : widget.contentScrimColor,
                          child: Column(
                            crossAxisAlignment: widget.isMe
                                ? CrossAxisAlignment.end
                                : CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                widget.caption,
                                textAlign: widget.isMe
                                    ? TextAlign.right
                                    : TextAlign.left,
                                style: resolveBubbleTextStyle(
                                  color: widget.textColor,
                                  fontSize: 15,
                                  height: 1.35,
                                  fontFamily: widget.fontFamily,
                                ),
                              ),
                              if (widget.metaWidget != null) ...[
                                const SizedBox(height: 2),
                                widget.metaWidget!,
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
}
