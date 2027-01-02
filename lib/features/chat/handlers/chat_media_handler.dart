import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mime/mime.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:video_compress/video_compress.dart';

import '../../../core/constants/media_attachment_limits.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/utils/message_preview_resolver.dart';
import '../../../core/widgets/bubbles/bubble_media_helper.dart';
import '../../../core/widgets/bubbles/media_preview_size_resolver.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/models/message_model.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../../data/models/location_payload.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/location_service.dart';
import '../../../data/services/media_compressor.dart';
import '../../../data/services/media_upload_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../providers/chat_provider.dart';
import '../widgets/document_send_preview_sheet.dart';
import '../widgets/image_send_preview_sheet.dart';

class MediaPostSanitizeSizeException implements Exception {
  final int sizeBytes;
  const MediaPostSanitizeSizeException(this.sizeBytes);

  @override
  String toString() =>
      'Ukuran berkas (${MediaAttachmentLimits.formatBytes(sizeBytes)}) melebihi batas maksimal 10.0 MB.';
}

/// Handler terisolasi untuk pipeline media (gambar, berkas dokumen),
/// share intent berkas, serta pengiriman sensor lokasi GPS & live location.
class ChatMediaHandler {
  const ChatMediaHandler._();

  /// Menyalurkan [DocumentSendResult] dari pratinjau dokumen baik pada komposer
  /// maupun share intent / drag-drop agar opsi konversi visual (EX-02a) konsisten.
  static Future<void> dispatchDocumentSendResult(
    DocumentSendResult result,
    Future<void> Function(
      File file,
      MessageType type, {
      String? caption,
      bool? isViewOnce,
      String? albumId,
    })
    onSendMedia, {
    bool Function()? shouldAbort,
  }) async {
    for (var i = 0; i < result.items.length; i++) {
      if (shouldAbort != null && shouldAbort()) return;
      final item = result.items[i];
      final cap = i == 0 ? result.caption : null;
      if (result.sendVisualAsMedia && item.isConvertibleImage) {
        await onSendMedia(item.file, MessageType.image, caption: cap);
      } else if (result.sendVisualAsMedia && item.isConvertibleVideo) {
        await onSendMedia(item.file, MessageType.video, caption: cap);
      } else {
        await onSendMedia(item.file, MessageType.file, caption: cap);
      }
    }
  }

  /// Gerbang sanitasi media fail-closed sebelum pembuatan pending message atau
  /// pengunggahan (EX-01):
  /// - Flag `preSanitized` hanya berlaku dari 4 titik komposer terdaftar.
  /// - Tidak memakai heuristik nama berkas (`_compressed.jpg` / `gboard_`).
  /// - Stiker/GIF dilewati hanya bila `mediaKind` eksplisit dari jalur keyboard.
  /// - Melakukan cek ulang batas `maxSingleFileBytes` pasca-sanitasi.
  static Future<File> sanitizeMediaBeforeUpload({
    required File file,
    required MessageType type,
    bool preSanitized = false,
    String? mediaKind,
    int maxBytes = MediaAttachmentLimits.maxSingleFileBytes,
  }) async {
    var fileToUpload = file;
    final isExplicitStickerOrGif =
        type == MessageType.image &&
        (mediaKind == 'sticker' || mediaKind == 'gif');

    if (type == MessageType.image && !preSanitized && !isExplicitStickerOrGif) {
      fileToUpload = await MediaCompressor.compressImage(
        file,
        shredOriginal: false,
      );
    } else if (type == MessageType.video && !preSanitized) {
      fileToUpload = await MediaCompressor.compressVideo(
        file,
        shredOriginal: false,
      );
    }

    if (type == MessageType.image || type == MessageType.video) {
      final finalSize = await fileToUpload.length();
      if (finalSize > maxBytes) {
        if (fileToUpload.absolute.path != file.absolute.path) {
    try {
            if (await fileToUpload.exists()) {
              await fileToUpload.delete();
            }
          } catch (_) {}
        }
        throw MediaPostSanitizeSizeException(finalSize);
      }
    }

    return fileToUpload;
  }

  /// Menangani daftar berkas yang diterima dari share intent atau drag-drop
  /// dengan validasi kuota ketat dan pratinjau multi-item sebelum dikirim.
  static Future<void> handleInitialSharedFiles(
    BuildContext context, {
    required WidgetRef ref,
    required List<String> filePaths,
    required Future<void> Function(
      File file,
      MessageType type, {
      String? caption,
      bool? isViewOnce,
      String? albumId,
    })
    onSendMedia,
  }) async {
    final imageFiles = <File>[];
    final videoFiles = <File>[];
    final documentItems = <DocumentDraftItem>[];

    for (final path in filePaths) {
      final file = File(path);
      if (!await file.exists()) continue;

      final mimeType = lookupMimeType(path) ?? '';
      if (mimeType.startsWith('image/')) {
        imageFiles.add(file);
      } else if (mimeType.startsWith('video/')) {
        videoFiles.add(file);
      } else {
        final fileName = path.split(Platform.pathSeparator).last;
        final fileSize = await file.length();
        documentItems.add(
          DocumentDraftItem(
            file: file,
            fileName: fileName,
            fileSize: fileSize,
          ),
        );
      }
    }

    if (!context.mounted) return;
    final chatPref =
        ref.read(chatThemeProvider).valueOrNull ??
        const ChatThemePreference();
    final spec = ChatPresetResolver.getRoomThemeSpec(chatPref, context);

    // Aturan ultra ketat: video hanya boleh tunggal (tidak dicampur dalam multi-pilih)
    if (videoFiles.isNotEmpty) {
      if (videoFiles.length > 1 ||
          imageFiles.isNotEmpty ||
          documentItems.isNotEmpty) {
        MekaarSnackbar.warning(
          context,
          'Video tidak didukung dalam lampiran jamak; hanya berkas non-video yang diproses.',
        );
      } else {
        final videoFile = videoFiles.single;
        final videoSize = await videoFile.length();
        if (!context.mounted) return;
        if (videoSize > MediaAttachmentLimits.maxSingleFileBytes) {
          MekaarSnackbar.error(
            context,
            'Ukuran video (${MediaAttachmentLimits.formatBytes(videoSize)}) melebihi batas maksimal 10.0 MB.',
          );
          return;
        }
        await onSendMedia(videoFile, MessageType.video);
        return;
      }
    }

    if (imageFiles.isNotEmpty) {
      final validated = MediaAttachmentLimits.validateBatch<File>(
        items: imageFiles,
        sizeOf: (f) => f.lengthSync(),
        nameOf: (f) => f.path.split(Platform.pathSeparator).last,
        maxItems: MediaAttachmentLimits.maxImagesPerBatch,
      );
      if (validated.warnings.isNotEmpty && context.mounted) {
        MekaarSnackbar.warning(context, validated.warnings.first);
      }
      if (validated.accepted.isEmpty || !context.mounted) return;

      final result = await Navigator.of(context).push<ImageSendResult>(
        MaterialPageRoute(
          builder: (_) => ImageSendPreviewSheet.multi(
            imageFiles: validated.accepted,
            roomThemeSpec: spec,
          ),
        ),
      );
      if (result != null && context.mounted) {
        final albumId = result.files.length > 1 ? const Uuid().v4() : null;
        for (var i = 0; i < result.files.length; i++) {
          if (!context.mounted) return;
          await onSendMedia(
            result.files[i],
            MessageType.image,
            caption: i == 0 ? result.caption : null,
            isViewOnce: result.files.length == 1 ? result.isViewOnce : false,
            albumId: albumId,
          );
        }
      }
    }

    if (documentItems.isNotEmpty && context.mounted) {
      final validated = MediaAttachmentLimits.validateBatch<DocumentDraftItem>(
        items: documentItems,
        sizeOf: (d) => d.fileSize,
        nameOf: (d) => d.fileName,
        maxItems: MediaAttachmentLimits.maxDocumentsPerBatch,
      );
      if (validated.warnings.isNotEmpty && context.mounted) {
        MekaarSnackbar.warning(context, validated.warnings.first);
      }
      if (validated.accepted.isEmpty || !context.mounted) return;

      final result = await Navigator.of(context).push<DocumentSendResult>(
        MaterialPageRoute(
          builder: (_) => DocumentSendPreviewSheet.multi(
            documents: validated.accepted,
            roomThemeSpec: spec,
          ),
        ),
      );
      if (result != null && context.mounted) {
        await dispatchDocumentSendResult(
          result,
          onSendMedia,
          shouldAbort: () => !context.mounted,
        );
      }
    }
  }

  /// Menyusun payload `content` untuk pesan gambar/stiker/GIF yang kompatibel
  /// mundur dengan penguraian kunci E2EE (`parseMediaPayload`).
  static String buildImageContentPayload({
    String? fileKeyB64,
    String? caption,
    String? mediaKind,
    String? albumId,
    int? width,
    int? height,
  }) {
    final trimmedCaption = caption?.trim();
    final hasCaption = trimmedCaption != null && trimmedCaption.isNotEmpty;
    final hasKey = fileKeyB64 != null && fileKeyB64.isNotEmpty;
    final trimmedAlbumId = albumId?.trim();
    final hasAlbumId = trimmedAlbumId != null && trimmedAlbumId.isNotEmpty;
    final hasDims =
        width != null && width > 0 && height != null && height > 0;
    final normalizedKind = (mediaKind == 'sticker' || mediaKind == 'gif')
        ? mediaKind
        : null;

    if (normalizedKind != null) {
      return jsonEncode({
        if (hasKey) 'key': fileKeyB64,
        'kind': normalizedKind,
        if (hasCaption) 'caption': trimmedCaption,
        if (hasAlbumId) 'album_id': trimmedAlbumId,
        if (hasDims) 'w': width,
        if (hasDims) 'h': height,
      });
    }

    if (hasKey && (hasCaption || hasAlbumId || hasDims)) {
      return jsonEncode({
        'key': fileKeyB64,
        if (hasCaption) 'caption': trimmedCaption,
        if (hasAlbumId) 'album_id': trimmedAlbumId,
        if (hasDims) 'w': width,
        if (hasDims) 'h': height,
      });
    }
    if (hasAlbumId || hasDims) {
      return jsonEncode({
        if (hasCaption) 'caption': trimmedCaption,
        if (hasAlbumId) 'album_id': trimmedAlbumId,
        if (hasDims) 'w': width,
        if (hasDims) 'h': height,
      });
    }
    if (hasKey) {
      return fileKeyB64;
    }
    return trimmedCaption ?? '';
  }

  /// Mengunggah media ke Supabase Storage (dengan enkripsi E2EE jika peer key tersedia)
  /// dan mengirim pesan media ke ruang obrolan.
  static Future<void> sendMedia(
    BuildContext context, {
    required WidgetRef ref,
    required String chatId,
    required bool isGroup,
    required String? otherUserId,
    required File file,
    required MessageType type,
    String? caption,
    bool? isViewOnce,
    String? mediaKind,
    bool preSanitized = false,
    String? albumId,
    Message? replyMessage,
    required int autoDeleteHours,
    int? autoDeleteMinutes,
    required DateTime? scheduledWipeTargetAt,
    required VoidCallback onScrollToBottom,
    VoidCallback? onAfterSend,
  }) async {
    final tempId = 'temp_media_${DateTime.now().microsecondsSinceEpoch}';
    final cancelToken = MediaUploadCancelToken();
    final currentUserId = SupabaseService.isInitialized
        ? (Supabase.instance.client.auth.currentUser?.id ?? '')
        : '';
    final nowUtc = DateTime.now().toUtc();
    final isDeferredVideoCompression =
        type == MessageType.video && !preSanitized;
    bool pendingRegistered = false;

    void registerPendingIfNeeded(String filePath, {String? statusLabel}) {
      if (pendingRegistered) return;
      pendingRegistered = true;
      final fileName = filePath.split(Platform.pathSeparator).last;
      ref.read(pendingMessagesProvider(chatId).notifier).addPending(
        Message(
          id: tempId,
          roomId: chatId,
          senderId: currentUserId,
          content: caption?.trim() ?? '',
          mediaUrl: filePath,
          type: type,
          isViewOnce: isViewOnce ?? false,
          replyToId: replyMessage?.id,
          createdAt: nowUtc,
          updatedAt: nowUtc,
          isSending: true,
        ),
      );
      ref.read(activeMediaUploadsProvider(chatId).notifier).addUpload(
        ActiveMediaUpload(
          tempId: tempId,
          fileName: fileName,
          type: type,
          cancelToken: cancelToken,
          statusLabel: statusLabel,
        ),
      );
      onScrollToBottom();
    }

    if (isDeferredVideoCompression) {
      registerPendingIfNeeded(file.path, statusLabel: 'Mengompresi…');
    }

    // EX-01: Sanitasi fail-closed & cek ulang maxSingleFileBytes SEBELUM
    // memulai pengunggahan ke server.
    File fileToUpload;
    try {
      fileToUpload = await sanitizeMediaBeforeUpload(
        file: file,
        type: type,
        preSanitized: preSanitized,
        mediaKind: mediaKind,
      );
    } on MediaSanitizationException catch (e) {
      if (pendingRegistered) {
        ref.read(pendingMessagesProvider(chatId).notifier).removePending(tempId);
        ref.read(activeMediaUploadsProvider(chatId).notifier).removeUpload(tempId);
      }
      if (context.mounted) {
        MekaarSnackbar.error(context, e.message);
      }
      return;
    } on MediaPostSanitizeSizeException catch (e) {
      if (pendingRegistered) {
        ref.read(pendingMessagesProvider(chatId).notifier).removePending(tempId);
        ref.read(activeMediaUploadsProvider(chatId).notifier).removeUpload(tempId);
      }
      if (context.mounted) {
        MekaarSnackbar.error(context, e.toString());
      }
      return;
    } catch (_) {
      if (pendingRegistered) {
        ref.read(pendingMessagesProvider(chatId).notifier).removePending(tempId);
        ref.read(activeMediaUploadsProvider(chatId).notifier).removeUpload(tempId);
      }
      if (context.mounted) {
        MekaarSnackbar.error(context, MediaCompressor.sanitizationFailedMessage);
      }
      return;
    }

    if (cancelToken.isCancelled) {
      if (pendingRegistered) {
        ref.read(pendingMessagesProvider(chatId).notifier).removePending(tempId);
        ref.read(activeMediaUploadsProvider(chatId).notifier).removeUpload(tempId);
      }
      return;
    }

    final File? sanitizedTempFile =
        fileToUpload.absolute.path != file.absolute.path ? fileToUpload : null;

    String? uploadedUrl;
    final uploader = MediaUploadService(Supabase.instance.client);

    if (pendingRegistered) {
      ref
          .read(activeMediaUploadsProvider(chatId).notifier)
          .updateStatus(tempId, 'Mengirim…');
    } else {
      registerPendingIfNeeded(
        fileToUpload.path,
        statusLabel: type == MessageType.video ? 'Mengirim…' : null,
      );
    }

    Future<void> cleanupTempFileIfScratch() async {
      final extraScratch = sanitizedTempFile;
      for (final candidate in [
        file,
        if (extraScratch != null) extraScratch,
      ]) {
    try {
          final sysTemp = Directory.systemTemp.path.toLowerCase();
          final filePathLower = candidate.path.toLowerCase();
          if (filePathLower.startsWith(sysTemp) && await candidate.exists()) {
            await candidate.delete();
          }
        } catch (_) {}
      }
    }

    final mediaSendSw = Stopwatch()..start();
    try {
      final explicitMediaKind =
          (type == MessageType.image &&
                  (mediaKind == 'sticker' || mediaKind == 'gif'))
              ? mediaKind
              : null;

      // S-05: Semua media chat wajib dienkripsi di klien (AES-256-GCM + padding)
      // ke blobs/<uuid>.bin sebelum diunggah ke bucket chat-media, baik pada room E2EE
      // maupun room warisan non-E2EE agar tidak ada byte plaintext yang tersimpan di server.
      final result = await uploader.uploadEncryptedChatMedia(
        fileToUpload,
        chatId,
        cancelToken: cancelToken,
      );
      final url = result.url;
      final fileKeyB64 = result.keyB64;

      if (cancelToken.isCancelled) {
        await uploader.deleteMediaByUrl(url);
        throw const MediaUploadCancelledException();
      }

      uploadedUrl = url;
      final effectiveMediaKind = explicitMediaKind;
      final isViewOnceToSend = effectiveMediaKind != null
          ? false
          : (isViewOnce ?? false);

      int? mediaWidth;
      int? mediaHeight;
      File? videoThumbnailFile;
      if (!isViewOnceToSend && effectiveMediaKind == null) {
        if (type == MessageType.image) {
          final dims = await probeImageFileDimensions(fileToUpload);
          if (dims != null) {
            mediaWidth = dims.width;
            mediaHeight = dims.height;
          }
        } else if (type == MessageType.video) {
          try {
            // Hindari VideoCompress.getMediaInfo karena bug swap width/height
            // pada video_compress 3.1.4 Android (Utility.kt:isLandscapeImage).
            final thumb = await VideoCompress.getFileThumbnail(
              fileToUpload.path,
              quality: 50,
              position: -1,
            );
            if (await thumb.exists()) {
              videoThumbnailFile = thumb;
              final dims = await probeImageFileDimensions(thumb);
              if (dims != null) {
                mediaWidth = dims.width;
                mediaHeight = dims.height;
              }
            }
          } catch (_) {}
        }
        registerMediaAspectRatio(tempId, mediaWidth, mediaHeight);
        if (videoThumbnailFile != null) {
          registerVideoThumbnail(tempId, videoThumbnailFile);
        }
      }

      final trimmedCaption = caption?.trim();
      String contentPayload;
      if (type == MessageType.file) {
        final originalFileName = fileToUpload.path.split(Platform.pathSeparator).last;
        final fileSize = await fileToUpload.length();
        final mimeType =
            lookupMimeType(fileToUpload.path) ?? 'application/octet-stream';
        contentPayload = FileAttachmentMeta(
          fileName: originalFileName,
          fileSize: fileSize,
          mimeType: mimeType,
          keyB64: fileKeyB64,
          caption: trimmedCaption,
        ).toContentJson();
      } else {
        contentPayload = buildImageContentPayload(
          fileKeyB64: fileKeyB64,
          caption: trimmedCaption,
          mediaKind: effectiveMediaKind,
          albumId: albumId,
          width: mediaWidth,
          height: mediaHeight,
        );
      }

      final replyId = replyMessage?.id;

      final sentMsg = await ref
          .read(chatActionsProvider)
          .sendMessage(
            chatId,
            contentPayload,
            mediaUrl: url,
            type: type,
            isViewOnce: isViewOnceToSend,
            replyToId: replyId,
            autoDeleteHours: autoDeleteHours,
            autoDeleteMinutes: autoDeleteMinutes,
            scheduledWipeTargetAt: scheduledWipeTargetAt,
            isGroup: isGroup,
          );

      // Daftarkan langsung berkas lokal ke memory & disk cache agar tidak berkedip
      registerLocalMedia(sentMsg.id, fileToUpload, url: url);
      registerMediaAspectRatio(sentMsg.id, mediaWidth, mediaHeight);
      if (videoThumbnailFile != null) {
        registerVideoThumbnail(sentMsg.id, videoThumbnailFile);
      }

      ref
          .read(chatRoomsProvider.notifier)
          .updateLastMessageLocally(
            roomId: chatId,
            previewText: MessagePreviewResolver.formatChatListPreview(
              type: type,
              content: contentPayload,
              isUnreadFromOther: false,
            ),
            timestamp: sentMsg.createdAt,
            isFromOtherUser: false,
            isCurrentlyInRoom: true,
          );

      onAfterSend?.call();
      onScrollToBottom();
    } on MediaSanitizationException catch (e) {
      await cleanupTempFileIfScratch();
      if (context.mounted) {
        MekaarSnackbar.error(context, e.message);
      }
    } on MediaUploadCancelledException {
      if (uploadedUrl != null && uploadedUrl.isNotEmpty) {
    try {
          await uploader.deleteMediaByUrl(uploadedUrl);
        } catch (_) {}
      }
      await cleanupTempFileIfScratch();
      if (context.mounted) {
        MekaarSnackbar.info(context, 'Pengunggahan media dibatalkan.');
      }
    } catch (e) {
      if (uploadedUrl == null && !cancelToken.isCancelled) {
        OptInDiagnosticsService.instance.chatCollector.recordSend(
          isGroup: isGroup,
          encryptionVersion: 1,
          type: type,
          success: false,
          isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(
            chatId,
            isGroup: isGroup,
          ),
          isViewOnce: isViewOnce ?? false,
          failStage: OptInDiagnosticsService.classifySendFailureStage(
            e,
            activeStage: 'upload',
          ),
          latencyMs: mediaSendSw.elapsedMilliseconds,
        );
      }
      // Pembersihan media remote jika pembuatan pesan gagal
      if (uploadedUrl != null && uploadedUrl.isNotEmpty) {
    try {
          await uploader.deleteMediaByUrl(uploadedUrl);
        } catch (_) {}
      }
      if (cancelToken.isCancelled) {
        await cleanupTempFileIfScratch();
        if (context.mounted) {
          MekaarSnackbar.info(context, 'Pengunggahan media dibatalkan.');
        }
      } else if (context.mounted) {
        final msg = e is GroupSenderKeyDistributionException
            ? e.toUserMessage()
            : 'Gagal mengirim media: ${ErrorResolver.resolve(e)}';
        MekaarSnackbar.error(context, msg);
      }
    } finally {
      ref.read(pendingMessagesProvider(chatId).notifier).removePending(tempId);
      ref.read(activeMediaUploadsProvider(chatId).notifier).removeUpload(tempId);
    }
  }

  /// Membaca koordinat GPS pengguna (atau menggunakan koordinat terpilih)
  /// dan mengirimkan pesan lokasi ke ruang obrolan.
  static Future<void> sendLocation(
    BuildContext context, {
    required WidgetRef ref,
    required String chatId,
    required bool isGroup,
    required int autoDeleteHours,
    int? autoDeleteMinutes,
    required DateTime? scheduledWipeTargetAt,
    required VoidCallback onScrollToBottom,
    double? latitude,
    double? longitude,
  }) async {
    try {
      final double lat;
      final double lng;
      if (latitude != null && longitude != null) {
        lat = latitude;
        lng = longitude;
      } else {
        final locationData = await LocationService.getCurrentLocation();
        if (locationData == null) return;
        lat = locationData.latitude;
        lng = locationData.longitude;
      }

      final payloadContent = LocationPayload.formatStatic(lat, lng);
      final sentMsg = await ref
          .read(chatActionsProvider)
          .sendMessage(
            chatId,
            payloadContent,
            type: MessageType.location,
            autoDeleteHours: autoDeleteHours,
            autoDeleteMinutes: autoDeleteMinutes,
            scheduledWipeTargetAt: scheduledWipeTargetAt,
            isGroup: isGroup,
          );

      ref
          .read(chatRoomsProvider.notifier)
          .updateLastMessageLocally(
            roomId: chatId,
            previewText: MessagePreviewResolver.formatChatListPreview(
              type: MessageType.location,
              content: payloadContent,
              isUnreadFromOther: false,
            ),
            timestamp: sentMsg.createdAt,
            isFromOtherUser: false,
            isCurrentlyInRoom: true,
          );
      onScrollToBottom();
    } catch (e) {
      if (context.mounted) {
        final msg = e is GroupSenderKeyDistributionException
            ? e.toUserMessage()
            : 'Gagal mendapatkan lokasi: ${ErrorResolver.resolve(e)}';
        MekaarSnackbar.error(context, msg);
      }
    }
  }

  /// Memulai sesi berbagi live location terenkripsi.
  static Future<void> shareLiveLocation(
    BuildContext context, {
    required WidgetRef ref,
    required String chatId,
    required int durationMinutes,
  }) async {
    try {
      await ref
          .read(chatActionsProvider)
          .shareLiveLocation(chatId, durationMinutes);
      if (context.mounted) {
        HapticService.trigger(MekaarHapticIntent.success);
        MekaarSnackbar.success(
          context,
          'Lokasi live dibagikan selama $durationMinutes menit',
        );
      }
    } catch (e) {
      if (context.mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal membagikan lokasi live: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }
}
