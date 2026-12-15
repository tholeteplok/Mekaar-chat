import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/file_export_service.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../constants/colors.dart';
import '../../constants/dimensions.dart';
import '../../constants/media_attachment_limits.dart';
import '../../services/haptic_service.dart';
import '../../utils/video_file_detector.dart';
import '../mekaar_snackbar.dart';
import '../video/mekaar_video_player_controller.dart';
import '../video/mekaar_video_player_screen.dart';
import 'bubble_media_helper.dart';
import 'media_sending_overlay.dart';

/// Kartu tampilan gelembung berkas/dokumen terenkripsi pada pesan chat.
class FileBubbleCard extends StatefulWidget {
  final Message message;
  final bool isMe;
  final Color textColor;
  final String? fontFamily;
  final VoidCallback? onSaveToVault;
  final VideoPlaybackLifecycleService? lifecycleService;
  final MekaarVideoAdapterFactory? adapterFactory;
  final Future<File?> Function()? fileDownloaderOverride;

  const FileBubbleCard({
    super.key,
    required this.message,
    required this.isMe,
    required this.textColor,
    this.fontFamily,
    this.onSaveToVault,
    this.lifecycleService,
    this.adapterFactory,
    this.fileDownloaderOverride,
  });

  @override
  State<FileBubbleCard> createState() => _FileBubbleCardState();
}

class _FileBubbleCardState extends State<FileBubbleCard> {
  bool _isDownloading = false;
  File? _cachedFile;

  @override
  void initState() {
    super.initState();
    _checkLocalCache();
  }

  Future<void> _checkLocalCache() async {
    final meta = widget.message.fileMeta;
    if (VideoFileDetector.isVideo(
      mimeType: meta?.mimeType,
      fileName: meta?.fileName,
    )) {
      return;
    }
    try {
      final fileName = meta?.fileName ?? 'dokumen';
      final tempDir = await getTemporaryDirectory();
      final safeFileName = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final file =
          File('${tempDir.path}/mekaar_file_${widget.message.id}_$safeFileName');
      if (await file.exists() && await file.length() > 0) {
        if (mounted) setState(() => _cachedFile = file);
      }
    } catch (_) {}
  }

  VideoPlaybackLifecycleService get _lifecycle =>
      widget.lifecycleService ?? VideoPlaybackLifecycleService.instance;

  Future<void> _handleTap() async {
    if (_isDownloading) return;

    final meta = widget.message.fileMeta;
    final isVideoFile = VideoFileDetector.isVideo(
      mimeType: meta?.mimeType,
      fileName: meta?.fileName,
      path: _cachedFile?.path,
    );

    if (isVideoFile) {
      HapticService.trigger(MekaarHapticIntent.selection);
      final cachedPlayable = await _lifecycle.tryDecryptCachedRegular(
        mediaId: widget.message.id,
        roomId: widget.message.roomId,
      );
      if (cachedPlayable != null && await cachedPlayable.exists()) {
        if (!mounted) {
          await _lifecycle.onPlayerClosed(
            playbackFile: cachedPlayable,
            kind: VideoPlaybackKind.regular,
          );
          return;
        }
        await MekaarVideoPlayerScreen.open(
          context,
          file: cachedPlayable,
          kind: VideoPlaybackKind.regular,
          title: meta?.fileName,
          roomId: widget.message.roomId,
          adapterFactory: widget.adapterFactory,
          lifecycleService: _lifecycle,
          onClosed: (f, k) =>
              _lifecycle.onPlayerClosed(playbackFile: f, kind: k),
        );
        return;
      }

      if (MediaAttachmentLimits.isServerMediaExpired(widget.message.createdAt)) {
        if (mounted) {
          MekaarSnackbar.warning(
            context,
            MediaAttachmentLimits.expiredMediaMessage,
          );
        }
        return;
      }

      setState(() => _isDownloading = true);
      final downloaded = widget.fileDownloaderOverride != null
          ? await widget.fileDownloaderOverride!()
          : await FileExportService.resolveOrDownloadFile(widget.message);
      if (!mounted) return;
      setState(() => _isDownloading = false);

      if (downloaded == null || !await downloaded.exists()) {
        if (MediaAttachmentLimits.isServerMediaExpired(
          widget.message.createdAt,
        )) {
          MekaarSnackbar.warning(
            context,
            MediaAttachmentLimits.expiredMediaMessage,
          );
        } else {
          MekaarSnackbar.error(context, 'Gagal mengunduh berkas video.');
        }
        return;
      }

      final playable = await _lifecycle.preparePlayableFile(
        mediaId: widget.message.id,
        sourceFile: downloaded,
        kind: VideoPlaybackKind.regular,
        roomId: widget.message.roomId,
      );
      if (!mounted) {
        await _lifecycle.onPlayerClosed(
          playbackFile: playable,
          kind: VideoPlaybackKind.regular,
        );
        return;
      }

      await MekaarVideoPlayerScreen.open(
        context,
        file: playable,
        kind: VideoPlaybackKind.regular,
        title: meta?.fileName,
        roomId: widget.message.roomId,
        adapterFactory: widget.adapterFactory,
        lifecycleService: _lifecycle,
        onClosed: (f, k) =>
            _lifecycle.onPlayerClosed(playbackFile: f, kind: k),
      );
      return;
    }

    if (_cachedFile != null) {
      final opened = await FileExportService.openFileWithChooser(
        file: _cachedFile!,
        mimeType: meta?.mimeType,
      );
      if (!opened && mounted) {
        MekaarSnackbar.info(
            context, 'Tidak ada aplikasi yang dapat membuka berkas ini.');
      }
      return;
    }

    final isExpired = _cachedFile == null &&
        MediaAttachmentLimits.isServerMediaExpired(widget.message.createdAt);
    if (isExpired) {
      MekaarSnackbar.warning(
        context,
        MediaAttachmentLimits.expiredMediaMessage,
      );
      return;
    }

    setState(() => _isDownloading = true);
    HapticService.trigger(MekaarHapticIntent.selection);

    final file = await FileExportService.resolveOrDownloadFile(widget.message);
    if (!mounted) return;
    setState(() {
      _isDownloading = false;
      _cachedFile = file;
    });

    if (file != null) {
      await FileExportService.openFileWithChooser(
        file: file,
        mimeType: meta?.mimeType,
      );
    } else {
      if (MediaAttachmentLimits.isServerMediaExpired(
        widget.message.createdAt,
      )) {
        MekaarSnackbar.warning(
          context,
          MediaAttachmentLimits.expiredMediaMessage,
        );
      } else {
        MekaarSnackbar.error(context, 'Gagal mengunduh berkas.');
      }
    }
  }

  ({IconData icon, Color color}) _resolveFileTypeStyle(String ext) {
    final cleanExt = ext.toLowerCase();
    if (cleanExt == 'pdf') {
      return (icon: SolarIconsBold.fileText, color: MekaarColors.sosRed);
    }
    if (['doc', 'docx', 'txt', 'rtf', 'odt'].contains(cleanExt)) {
      return (icon: SolarIconsBold.documentText, color: MekaarColors.blue);
    }
    if (['xls', 'xlsx', 'csv', 'ods'].contains(cleanExt)) {
      return (
        icon: SolarIconsBold.documentAdd,
        color: MekaarColors.guardianTeal
      );
    }
    if (['ppt', 'pptx', 'odp'].contains(cleanExt)) {
      return (
        icon: SolarIconsBold.presentationGraph,
        color: Colors.deepOrange
      );
    }
    if (['zip', 'rar', '7z', 'tar', 'gz'].contains(cleanExt)) {
      return (icon: SolarIconsBold.archive, color: Colors.amber.shade800);
    }
    return (icon: SolarIconsBold.file, color: MekaarColors.info);
  }

  @override
  Widget build(BuildContext context) {
    final meta = widget.message.fileMeta ??
        FileAttachmentMeta(
          fileName: 'Berkas Dokumen',
          fileSize: 0,
        );

    final isExpired = _cachedFile == null &&
        MediaAttachmentLimits.isServerMediaExpired(widget.message.createdAt);

    final style = _resolveFileTypeStyle(meta.fileExtension);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = widget.isMe
        ? Colors.black.withValues(alpha: 0.1)
        : (isDark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.black.withValues(alpha: 0.04));

    final cardContent = Container(
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 280),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(MekaarRadius.base),
        border: Border.all(
          color: widget.textColor.withValues(alpha: 0.15),
          width: 1,
        ),
      ),
      child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: style.color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(MekaarRadius.sub),
                  ),
                  child: Icon(
                    style.icon,
                    color: style.color,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        meta.fileName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: resolveBubbleTextStyle(
                          color: widget.textColor,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          height: 1.25,
                          fontFamily: widget.fontFamily,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: style.color.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              meta.fileExtension,
                              style: resolveBubbleTextStyle(
                                color: isExpired
                                    ? Colors.amber.shade800
                                    : style.color,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                                fontFamily: widget.fontFamily,
                              ),
                            ),
                          ),
                          if (isExpired) ...[
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Kedaluwarsa di server',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: resolveBubbleTextStyle(
                                  color: widget.textColor,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  fontFamily: widget.fontFamily,
                                ),
                              ),
                            ),
                          ] else if (meta.formattedFileSize.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Text(
                              meta.formattedFileSize,
                              style: resolveBubbleTextStyle(
                                color: widget.textColor,
                                fontSize: 11.5,
                                fontFamily: widget.fontFamily,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: widget.textColor.withValues(alpha: 0.08),
                    shape: BoxShape.circle,
                  ),
                  child: _isDownloading
                      ? Padding(
                          padding: const EdgeInsets.all(8.0),
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(widget.textColor),
                          ),
                        )
                      : Icon(
                          _cachedFile != null
                              ? SolarIconsOutline.eye
                              : (isExpired
                                  ? SolarIconsOutline.clockCircle
                                  : SolarIconsOutline.download),
                          color: isExpired && _cachedFile == null
                              ? Colors.amber.shade800
                              : widget.textColor,
                          size: 18,
                        ),
                ),
              ],
            ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          excludeSemantics: true,
          label: widget.message.isSending
              ? 'Sedang mengirim berkas: ${meta.fileName}'
              : 'Berkas: ${meta.fileName}',
          onTap: _handleTap,
          child: InkWell(
            onTap: _handleTap,
            borderRadius: BorderRadius.circular(MekaarRadius.base),
            child: widget.message.isSending
                ? Stack(
                    children: [
                      cardContent,
                      Positioned.fill(
                        child: Center(
                          child: MediaSendingOverlay(
                            statusText: 'Mengirim berkas...',
                            compact: true,
                            fontFamily: widget.fontFamily,
                          ),
                        ),
                      ),
                    ],
                  )
                : cardContent,
          ),
        ),
        if (meta.caption != null && meta.caption!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              meta.caption!,
              style: resolveBubbleTextStyle(
                color: widget.textColor,
                fontSize: 14,
                height: 1.35,
                fontFamily: widget.fontFamily,
              ),
            ),
          ),
        ],
      ],
    );
  }
}
