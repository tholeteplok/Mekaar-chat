import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/file_export_service.dart';
import 'package:mekaar_chat/data/services/media_compressor.dart';
import 'package:mekaar_chat/data/services/media_metadata_stripper.dart';
import 'package:mekaar_chat/features/chat/handlers/chat_media_handler.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/document_send_preview_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<int> _pngChunk(String type, List<int> data) {
  final bd = ByteData(4)..setUint32(0, data.length, Endian.big);
  return <int>[
    ...bd.buffer.asUint8List(),
    ...ascii.encode(type),
    ...data,
    0, 0, 0, 0,
  ];
}

List<int> _webpChunk(String fourCc, List<int> data) {
  final bd = ByteData(4)..setUint32(0, data.length, Endian.little);
  return <int>[
    ...ascii.encode(fourCc),
    ...bd.buffer.asUint8List(),
    ...data,
    if (data.length.isOdd) 0,
  ];
}

Uint8List _jpegWithApp1Gps() {
  final app1Payload = ascii.encode('Exif\x00\x00GPSLatitude=6.2');
  final app1Len = app1Payload.length + 2;
  final app2Payload = ascii.encode('ICC_PROFILE\x00x');
  final app2Len = app2Payload.length + 2;
  return Uint8List.fromList([
    0xFF, 0xD8, // SOI
    0xFF, 0xE0, 0x00, 0x07, 0x4A, 0x46, 0x49, 0x46, 0x00, // APP0 JFIF
    0xFF, 0xE1, (app1Len >> 8) & 0xFF, app1Len & 0xFF, ...app1Payload,
    0xFF, 0xE2, (app2Len >> 8) & 0xFF, app2Len & 0xFF, ...app2Payload,
    0xFF, 0xFE, 0x00, 0x06, 0x43, 0x4F, 0x4D, 0x31, // COM
    0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, // SOS
    0x11, 0x22, 0x33, // Scan data
    0xFF, 0xD9, // EOI
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    MediaCompressor.resetTestOverrides();
  });

  tearDown(() {
    MediaCompressor.resetTestOverrides();
  });

  group('Gelombang 5 Paket P3 — Gerbang Sanitasi Tanpa Heuristik Nama (T-P3-1)', () {
    test(
      'foto GPS bernama `_compressed.jpg` dari share intent tetap tersanitasi',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p3_share_gps_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final sharedFile = File('${tempDir.path}/IMG_0001_compressed.jpg');
        await sharedFile.writeAsBytes(_jpegWithApp1Gps());

        // Heuristik sufiks _compressed.jpg dihapus -> tidak dianggap pre-sanitized
        expect(MediaCompressor.isAlreadySanitizedImage(sharedFile), isFalse);

        var compressorCalls = 0;
        final sanitizedPayload = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
        MediaCompressor.debugImageCompressorOverride = (
          path,
          targetPath, {
          required format,
          required quality,
          required minWidth,
          required minHeight,
          required keepExif,
          required autoCorrectionAngle,
        }) async {
          compressorCalls++;
          expect(keepExif, isFalse);
          await File(targetPath).writeAsBytes(sanitizedPayload);
          return XFile(targetPath);
        };

        final output = await ChatMediaHandler.sanitizeMediaBeforeUpload(
          file: sharedFile,
          type: MessageType.image,
          preSanitized: false,
        );

        expect(compressorCalls, equals(1));
        expect(output.path, isNot(equals(sharedFile.path)));
        expect(await output.readAsBytes(), equals(sanitizedPayload));
      },
    );

    test('Matriks jalur sanitasi: share/unflagged disanitasi, preSanitized/dokumen/voice/sticker/gif eksplisit tidak dikompres ulang, gboard_ tanpa mediaKind tetap dikompres, >10 MiB ditolak', () async {
      final tempDir = await Directory.systemTemp.createTemp('p3_matrix_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var imageCalls = 0;
      var videoCalls = 0;
      MediaCompressor.debugImageCompressorOverride = (
        path,
        targetPath, {
        required format,
        required quality,
        required minWidth,
        required minHeight,
        required keepExif,
        required autoCorrectionAngle,
      }) async {
        imageCalls++;
        await File(targetPath).writeAsBytes([1, 2, 3, 4]);
        return XFile(targetPath);
      };
      MediaCompressor.debugVideoCompressorOverride = (path) async {
        videoCalls++;
        final out = File('${tempDir.path}/vid_out.mp4');
        await out.writeAsBytes([5, 6, 7, 8]);
        return out;
      };

      final gboardSpoof = File('${tempDir.path}/gboard_spoof.jpg')
        ..writeAsBytesSync([9, 9, 9]);
      final composerImg = File('${tempDir.path}/cam.jpg')
        ..writeAsBytesSync([1, 1, 1]);
      final composerVid = File('${tempDir.path}/cam.mp4')
        ..writeAsBytesSync([2, 2, 2]);
      final docFile = File('${tempDir.path}/doc.pdf')
        ..writeAsBytesSync([3, 3, 3]);
      final voiceFile = File('${tempDir.path}/voice.m4a')
        ..writeAsBytesSync([4, 4, 4]);

      // gboard_* tanpa mediaKind eksplisit wajib lewat kompresor (tidak ada bypass nama)
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: gboardSpoof,
        type: MessageType.image,
      );
      expect(imageCalls, equals(1));

      // Komposer ber-flag preSanitized: true -> 0 tambahan panggilan di gerbang handler
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: composerImg,
        type: MessageType.image,
        preSanitized: true,
      );
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: composerVid,
        type: MessageType.video,
        preSanitized: true,
      );
      // Stiker/GIF dengan mediaKind eksplisit, Dokumen, & Voice -> 0 panggilan
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: gboardSpoof,
        type: MessageType.image,
        mediaKind: 'sticker',
      );
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: gboardSpoof,
        type: MessageType.image,
        mediaKind: 'gif',
      );
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: docFile,
        type: MessageType.file,
      );
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: voiceFile,
        type: MessageType.voice,
      );
      expect(imageCalls, equals(1));
      expect(videoCalls, equals(0));

      // Share video (preSanitized: false) -> dikompres 1x
      await ChatMediaHandler.sanitizeMediaBeforeUpload(
        file: composerVid,
        type: MessageType.video,
        preSanitized: false,
      );
      expect(videoCalls, equals(1));

      // Hasil pasca-sanitasi > batas ukuran -> ditolak & file scratch dibersihkan
      final hugeOut = File('${tempDir.path}/huge.jpg');
      MediaCompressor.debugImageCompressorOverride = (
        path,
        targetPath, {
        required format,
        required quality,
        required minWidth,
        required minHeight,
        required keepExif,
        required autoCorrectionAngle,
      }) async {
        await hugeOut.writeAsBytes(List<int>.filled(64, 7));
        return XFile(hugeOut.path);
      };
      await expectLater(
        () => ChatMediaHandler.sanitizeMediaBeforeUpload(
          file: composerImg,
          type: MessageType.image,
          maxBytes: 32,
        ),
        throwsA(isA<MediaPostSanitizeSizeException>()),
      );
      expect(await hugeOut.exists(), isFalse);
    });

    testWidgets(
      'T-P3-1 fail-closed: kegagalan sanitasi menggagalkan pengiriman sebelum pending & upload dengan pesan verbatim',
      (tester) async {
        late Directory tempDir;
        late File img;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p3_abort_');
          img = File('${tempDir.path}/foto.jpg')..writeAsBytesSync([1, 2, 3]);
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        MediaCompressor.debugImageCompressorOverride = (
          path,
          targetPath, {
          required format,
          required quality,
          required minWidth,
          required minHeight,
          required keepExif,
          required autoCorrectionAngle,
        }) async =>
            null;

        late BuildContext capturedContext;
        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    capturedContext = context;
                    capturedRef = ref;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        );

        await tester.runAsync(() async {
          await ChatMediaHandler.sendMedia(
            capturedContext,
            ref: capturedRef,
            chatId: 'room-test',
            isGroup: false,
            otherUserId: 'peer-1',
            file: img,
            type: MessageType.image,
            autoDeleteHours: 0,
            scheduledWipeTargetAt: null,
            onScrollToBottom: () {},
          );
        });
        await tester.pump();

        expect(capturedRef.read(pendingMessagesProvider('room-test')), isEmpty);
        expect(capturedRef.read(activeMediaUploadsProvider('room-test')), isEmpty);
        expect(
          find.text(MediaCompressor.sanitizationFailedMessage),
          findsOneWidget,
        );
      },
    );
  });

  group('Gelombang 5 Paket P3 — Avatar Grup, Share Konversi & Deteksi Magic Bytes (T-P3-2, T-P3-3, T-P3-4)', () {
    test('T-P3-2: uploadGroupAvatar selalu re-encode 512/q82 dan menamai objek group_<uuid>.jpg tanpa roomId/timestamp', () async {
      final tempDir = await Directory.systemTemp.createTemp('p3_avatar_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      int? capturedMinW;
      int? capturedMinH;
      int? capturedQ;
      MediaCompressor.debugImageCompressorOverride = (
        path,
        targetPath, {
        required format,
        required quality,
        required minWidth,
        required minHeight,
        required keepExif,
        required autoCorrectionAngle,
      }) async {
        capturedMinW = minWidth;
        capturedMinH = minHeight;
        capturedQ = quality;
        await File(targetPath).writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
        return XFile(targetPath);
      };

      final src = File('${tempDir.path}/avatar_compressed.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      await MediaCompressor.compressImage(
        src,
        shredOriginal: false,
        maxDimension: 512,
        qualityOverride: 82,
      );
      expect(capturedMinW, equals(512));
      expect(capturedMinH, equals(512));
      expect(capturedQ, equals(82));

      final chatRepoSrc = File('lib/data/repositories/chat_repository.dart').readAsStringSync();
      final fnStart = chatRepoSrc.indexOf('Future<String?> uploadGroupAvatar(');
      final fnEnd = chatRepoSrc.indexOf('extension ChatRepositoryPagination', fnStart);
      final fnBody = chatRepoSrc.substring(fnStart, fnEnd);
      expect(fnBody, isNot(contains('isAlreadySanitizedImage')));
      expect(fnBody, contains('maxDimension: 512'));
      expect(fnBody, contains('qualityOverride: 82'));
      expect(fnBody, contains(r"'group_${const Uuid().v4()}.jpg'"));
      expect(fnBody, isNot(contains('roomId}_')));
      expect(fnBody, isNot(contains('millisecondsSinceEpoch')));
    });

    test('T-P3-3: dispatchDocumentSendResult membedakan sendVisualAsMedia=true/false pada batch campuran', () async {
      final dir = await Directory.systemTemp.createTemp('p3_doc_dispatch_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final imgFile = File('${dir.path}/pic.jpg')..writeAsBytesSync([0xFF, 0xD8, 0xFF]);
      final vidFile = File('${dir.path}/clip.mp4')..writeAsBytesSync([0, 0, 0, 1]);
      final pdfFile = File('${dir.path}/doc.pdf')..writeAsBytesSync(ascii.encode('%PDF-1.7'));

      final items = [
        DocumentDraftItem(file: imgFile, fileName: 'pic.jpg', fileSize: 3),
        DocumentDraftItem(file: vidFile, fileName: 'clip.mp4', fileSize: 4),
        DocumentDraftItem(file: pdfFile, fileName: 'doc.pdf', fileSize: 8),
      ];

      final sentAsFile = <MessageType>[];
      await ChatMediaHandler.dispatchDocumentSendResult(
        DocumentSendResult.multi(items: items, caption: 'cap', sendVisualAsMedia: false),
        (_, type, {caption, isViewOnce, albumId}) async => sentAsFile.add(type),
      );
      expect(sentAsFile, equals([MessageType.file, MessageType.file, MessageType.file]));

      final sentConverted = <MessageType>[];
      final sentCaptions = <String?>[];
      await ChatMediaHandler.dispatchDocumentSendResult(
        DocumentSendResult.multi(items: items, caption: 'cap', sendVisualAsMedia: true),
        (_, type, {caption, isViewOnce, albumId}) async {
          sentConverted.add(type);
          sentCaptions.add(caption);
        },
      );
      expect(
        sentConverted,
        equals([MessageType.image, MessageType.video, MessageType.file]),
      );
      expect(sentCaptions, equals(['cap', null, null]));
    });

    test('T-P3-4: DocumentDraftItem mendeteksi format tambahan & magic bytes JPEG bernama .bin tanpa false positive', () async {
      final dir = await Directory.systemTemp.createTemp('p3_magic_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final renamedJpeg = File('${dir.path}/rahasia.bin')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
      final jpegDraft = DocumentDraftItem(
        file: renamedJpeg,
        fileName: 'rahasia.bin',
        fileSize: 6,
      );
      expect(jpegDraft.isConvertibleImage, isTrue);
      expect(jpegDraft.isConvertibleVideo, isFalse);

      final renamedWebm = File('${dir.path}/video.bin')
        ..writeAsBytesSync([0x1A, 0x45, 0xDF, 0xA3, 0x9F]);
      final webmDraft = DocumentDraftItem(
        file: renamedWebm,
        fileName: 'video.bin',
        fileSize: 5,
      );
      expect(webmDraft.isConvertibleVideo, isTrue);
      expect(webmDraft.isConvertibleImage, isFalse);

      for (final ext in ['gif', 'bmp', 'tiff', 'avif']) {
        final d = DocumentDraftItem(
          file: File('${dir.path}/x.$ext'),
          fileName: 'x.$ext',
          fileSize: 10,
          headerBytes: const [],
        );
        expect(d.isConvertibleImage, isTrue, reason: '$ext harus dikenali sebagai gambar');
      }
      for (final ext in ['webm', 'avi', 'm4v']) {
        final d = DocumentDraftItem(
          file: File('${dir.path}/v.$ext'),
          fileName: 'v.$ext',
          fileSize: 10,
          headerBytes: const [],
        );
        expect(d.isConvertibleVideo, isTrue, reason: '$ext harus dikenali sebagai video');
      }

      final plainBin = File('${dir.path}/catatan.bin')
        ..writeAsBytesSync(ascii.encode('INI_TEKS_BIASA'));
      final docDraft = DocumentDraftItem(
        file: plainBin,
        fileName: 'catatan.bin',
        fileSize: 14,
      );
      expect(docDraft.isConvertibleImage, isFalse);
      expect(docDraft.isConvertibleVideo, isFalse);
    });
  });

  group('Gelombang 5 Paket P3 — Stripper JPEG/iCCP Fail-Closed, Ekspor & Klaim Jujur (T-P3-5, T-P3-6, T-P3-7)', () {
    test('T-P3-5: stripKeyboardMedia menghapus EXIF/APP1 JPEG, iCCP PNG, & ICCP WebP + fail-closed pada input korup', () {
      final rawJpeg = _jpegWithApp1Gps();
      final strippedJpeg = MediaMetadataStripper.stripKeyboardMedia(rawJpeg);
      expect(strippedJpeg.sublist(0, 2), equals([0xFF, 0xD8]));
      expect(strippedJpeg.sublist(strippedJpeg.length - 2), equals([0xFF, 0xD9]));
      expect(utf8.decode(strippedJpeg, allowMalformed: true), isNot(contains('GPSLatitude')));
      expect(utf8.decode(strippedJpeg, allowMalformed: true), isNot(contains('ICC_PROFILE')));

      // PNG dengan iCCP harus dibersihkan
      const pngSig = <int>[137, 80, 78, 71, 13, 10, 26, 10];
      final pngWithIccp = (BytesBuilder()
            ..add(pngSig)
            ..add(_pngChunk('IHDR', List<int>.filled(13, 1)))
            ..add(_pngChunk('iCCP', ascii.encode('SecretProfile')))
            ..add(_pngChunk('IDAT', [1, 2]))
            ..add(_pngChunk('IEND', const [])))
          .toBytes();
      final strippedPng = MediaMetadataStripper.stripKeyboardMedia(pngWithIccp);
      expect(utf8.decode(strippedPng, allowMalformed: true), isNot(contains('iCCP')));
      expect(utf8.decode(strippedPng, allowMalformed: true), isNot(contains('SecretProfile')));

      // WebP dengan ICCP & bit 0x20 harus dibersihkan
      final vp8xData = List<int>.filled(10, 0)..[0] = 0x20 | 0x08 | 0x04 | 0x10;
      final webpChunks = (BytesBuilder()
            ..add(_webpChunk('VP8X', vp8xData))
            ..add(_webpChunk('ICCP', ascii.encode('ICC')))
            ..add(_webpChunk('VP8L', [1, 2, 3, 4])))
          .toBytes();
      final webpHdr = Uint8List(12);
      webpHdr.setRange(0, 4, ascii.encode('RIFF'));
      ByteData.sublistView(webpHdr).setUint32(4, 4 + webpChunks.length, Endian.little);
      webpHdr.setRange(8, 12, ascii.encode('WEBP'));
      final rawWebp = (BytesBuilder()
            ..add(webpHdr)
            ..add(webpChunks))
          .toBytes();
      final strippedWebp = MediaMetadataStripper.stripKeyboardMedia(rawWebp);
      expect(utf8.decode(strippedWebp, allowMalformed: true), isNot(contains('ICCP')));
      expect(strippedWebp[20] & 0x2C, equals(0));
      expect(strippedWebp[20] & 0x10, equals(0x10));

      // Struktur korup melempar MediaSanitizationException
      expect(
        () => MediaMetadataStripper.stripJpeg(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x20])),
        throwsA(isA<MediaSanitizationException>()),
      );

      // Composer keyboard rute JPEG lewat compressImage & kirim stiker/GIF ber-mediaKind eksplisit
      final composerSrc = File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      expect(composerSrc, contains('MediaMetadataStripper.isJpeg(bytes)'));
      expect(composerSrc, contains('MediaMetadataStripper.stripJpeg(bytes)'));
      expect(composerSrc, contains('mediaKind: kind'));
    });

    test('T-P3-6: Cache ekspor terintegritas, bebas racun kunci kosong, dan nama kanonis anti-tabrakan', () async {
      final tempDir = await Directory.systemTemp.createTemp('p3_export_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final ts = DateTime.parse('2026-12-11T02:00:00Z');

      // 1. Kunci kosong untuk media terenkripsi ditolak & tidak menulis cache
      final noKeyMsg = Message(
        id: 'msg-nokey',
        roomId: 'room-1',
        senderId: 'u1',
        content: '',
        mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/blobs/x.bin',
        type: MessageType.image,
        isEncrypted: true,
        createdAt: ts,
        updatedAt: ts,
      );
      final failedRes = await FileExportService.resolveOrDownloadFile(
        noKeyMsg,
        tempDirOverride: () async => tempDir,
        downloadBytesOverride: (_) async => Uint8List.fromList([9, 9, 9]),
      );
      expect(failedRes, isNull);

      // 2. File cache tanpa marker .ok (bekas ciphertext/parsial lama) diabaikan & ditimpa dekripsi valid
      final poisonedFile = File('${tempDir.path}/mekaar_file_msg-retry_media');
      await poisonedFile.writeAsBytes([0xDE, 0xAD, 0xBE, 0xEF]);

      final validMsg = Message(
        id: 'msg-retry',
        roomId: 'room-1',
        senderId: 'u1',
        content: '{"key":"valid-key"}',
        mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/blobs/x.bin',
        type: MessageType.image,
        isEncrypted: true,
        createdAt: ts,
        updatedAt: ts,
      );
      final cleanPlaintext = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      final recovered = await FileExportService.resolveOrDownloadFile(
        validMsg,
        tempDirOverride: () async => tempDir,
        downloadBytesOverride: (_) async => Uint8List.fromList([1, 2, 3, 4]),
        decryptBytesOverride: (_, _) async => cleanPlaintext,
      );
      expect(recovered, isNotNull);
      expect(await recovered!.readAsBytes(), equals(cleanPlaintext));
      expect(await File('${recovered.path}.ok').exists(), isTrue);

      // 3. Ekspor massal pada detik yang sama tidak saling menimpa
      final name1 = FileExportService.resolveExportMetadata(validMsg).fileName;
      final name2 = FileExportService.resolveExportMetadata(validMsg).fileName;
      expect(name1, isNot(equals(name2)));
      expect(name1, startsWith('mekaar_foto_'));

      // 4. resolveMediaKeyB64 memakai parseMediaPayload (tanpa parser duplikat)
      final exportSrc = File('lib/data/services/file_export_service.dart').readAsStringSync();
      expect(exportSrc, contains('parseMediaPayload(message).fileKeyB64'));
    });

    test('T-P3-7: Klaim video About dilunakkan & docs memberi label inferensi muxer + log fixture', () {
      final aboutSrc = File('lib/features/settings/screens/about_mekaar_screen.dart').readAsStringSync();
      expect(
        aboutSrc,
        isNot(contains('Foto & video dari galeri/kamera di-encode ulang tanpa EXIF/GPS')),
      );
      expect(aboutSrc, contains('Foto/video dibersihkan'));

      final docSrc = File('docs/MEDIA_METADATA_VERIFICATION.md').readAsStringSync();
      expect(docSrc.toLowerCase(), contains('inferensi'));
      expect(docSrc, contains('Log Hasil Uji Fixture Perangkat'));
    });
  });
}
