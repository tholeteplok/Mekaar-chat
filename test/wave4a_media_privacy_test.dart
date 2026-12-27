import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/file_export_service.dart';
import 'package:mekaar_chat/data/services/media_compressor.dart';
import 'package:mekaar_chat/data/services/media_metadata_stripper.dart';
import 'package:mekaar_chat/features/chat/widgets/document_send_preview_sheet.dart';

Uint8List _pngChunk(String type, List<int> data) {
  final bd = ByteData(12 + data.length);
  bd.setUint32(0, data.length, Endian.big);
  final typeBytes = ascii.encode(type);
  final out = Uint8List(12 + data.length);
  out.setRange(0, 4, bd.buffer.asUint8List(0, 4));
  out.setRange(4, 8, typeBytes);
  out.setRange(8, 8 + data.length, data);
  // CRC dummy 4 bytes (stripper menyalin chunk utuh tanpa menghitung ulang CRC)
  return out;
}

Uint8List _webpChunk(String fourCc, List<int> data) {
  final padded = data.length.isOdd ? 1 : 0;
  final out = Uint8List(8 + data.length + padded);
  out.setRange(0, 4, ascii.encode(fourCc));
  final bd = ByteData(4)..setUint32(0, data.length, Endian.little);
  out.setRange(4, 8, bd.buffer.asUint8List());
  out.setRange(8, 8 + data.length, data);
  return out;
}

int _indexOfBytes(List<int> haystack, List<int> needle, [int start = 0]) {
  for (var i = start; i <= haystack.length - needle.length; i++) {
    var matched = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return i;
  }
  return -1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  group('Gelombang 4A — MediaMetadataStripper (EX-08)', () {
    test('PNG: menghapus tEXt & tIME sambil mempertahankan signature, IHDR, IDAT, IEND', () {
      const pngSig = <int>[137, 80, 78, 71, 13, 10, 26, 10];
      final builder = BytesBuilder()
        ..add(pngSig)
        ..add(_pngChunk('IHDR', List<int>.filled(13, 1)))
        ..add(_pngChunk('tEXt', ascii.encode('Comment\x00secret')))
        ..add(_pngChunk('IDAT', <int>[9, 8, 7, 6]))
        ..add(_pngChunk('tIME', <int>[7, 234, 12, 10, 14, 0, 0]))
        ..add(_pngChunk('IEND', const <int>[]));

      final input = builder.toBytes();
      final stripped = MediaMetadataStripper.stripKeyboardMedia(input);

      expect(stripped.sublist(0, 8), equals(pngSig));
      final ihdrIdx = _indexOfBytes(stripped, ascii.encode('IHDR'));
      final idatIdx = _indexOfBytes(stripped, ascii.encode('IDAT'));
      final iendIdx = _indexOfBytes(stripped, ascii.encode('IEND'));
      expect(ihdrIdx, greaterThanOrEqualTo(8));
      expect(idatIdx, greaterThan(ihdrIdx));
      expect(iendIdx, greaterThan(idatIdx));

      expect(_indexOfBytes(stripped, ascii.encode('tEXt')), equals(-1));
      expect(_indexOfBytes(stripped, ascii.encode('tIME')), equals(-1));
      expect(_indexOfBytes(stripped, ascii.encode('secret')), equals(-1));
    });

    test('WebP: menghapus EXIF & XMP, membersihkan flag VP8X 0x0C, dan memperbarui ukuran RIFF', () {
      final vp8xData = List<int>.filled(10, 0)..[0] = 0x08 | 0x04 | 0x10;
      final chunks = BytesBuilder()
        ..add(_webpChunk('VP8X', vp8xData))
        ..add(_webpChunk('VP8L', <int>[1, 2, 3, 4, 5])) // ukuran ganjil -> pad 1 byte
        ..add(_webpChunk('EXIF', ascii.encode('GPS!')))
        ..add(_webpChunk('XMP ', <int>[10, 20, 30])); // ukuran ganjil -> pad 1 byte

      final payload = chunks.toBytes();
      final header = Uint8List(12);
      header.setRange(0, 4, ascii.encode('RIFF'));
      ByteData.sublistView(header).setUint32(4, 4 + payload.length, Endian.little);
      header.setRange(8, 12, ascii.encode('WEBP'));

      final input = (BytesBuilder()
            ..add(header)
            ..add(payload))
          .toBytes();
      final stripped = MediaMetadataStripper.stripKeyboardMedia(input);

      expect(ascii.decode(stripped.sublist(0, 4)), equals('RIFF'));
      expect(ascii.decode(stripped.sublist(8, 12)), equals('WEBP'));
      expect(_indexOfBytes(stripped, ascii.encode('EXIF')), equals(-1));
      expect(_indexOfBytes(stripped, ascii.encode('XMP ')), equals(-1));
      expect(_indexOfBytes(stripped, ascii.encode('VP8L')), greaterThan(12));

      // VP8X byte flags mulai di offset 12 (header RIFF) + 8 (chunk hdr) = 20
      expect(stripped[20] & 0x0C, equals(0));
      expect(stripped[20] & 0x10, equals(0x10));

      final riffSize = ByteData.sublistView(stripped).getUint32(4, Endian.little);
      expect(riffSize, equals(stripped.length - 8));
    });

    test('Input korup ditolak fail-closed (MediaSanitizationException) & GIF valid diteruskan', () {
      final broken = Uint8List.fromList([1, 2, 3]);
      expect(
        () => MediaMetadataStripper.stripKeyboardMedia(broken),
        throwsA(isA<MediaSanitizationException>()),
      );

      final truncatedPng = Uint8List.fromList([
        137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
      ]);
      expect(
        () => MediaMetadataStripper.stripPng(truncatedPng),
        throwsA(isA<MediaSanitizationException>()),
      );

      final gifBytes = Uint8List.fromList([
        ...ascii.encode('GIF89a'),
        1, 0, 1, 0, 0x80, 0, 0, 0x3B,
      ]);
      expect(MediaMetadataStripper.stripKeyboardMedia(gifBytes), equals(gifBytes));
    });
  });

  group('Gelombang 4A — FileExportService Media Key & Nama Kanonis (EX-07)', () {
    final ts = DateTime.parse('2026-12-10T14:00:00Z');

    Message makeMessage({
      required MessageType type,
      required String content,
      bool isEncrypted = true,
    }) {
      return Message(
        id: 'msg-4a-1',
        roomId: 'room-1',
        senderId: 'user-1',
        content: content,
        mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/blobs/x.bin',
        type: type,
        isEncrypted: isEncrypted,
        createdAt: ts,
        updatedAt: ts,
      );
    }

    test('resolveMediaKeyB64 mendukung payload JSON media, legacy raw key, dan fileMeta', () {
      final imgJson = makeMessage(
        type: MessageType.image,
        content: '{"key":"abc","caption":"x"}',
      );
      expect(FileExportService.resolveMediaKeyB64(imgJson), equals('abc'));

      final legacyImg = makeMessage(
        type: MessageType.video,
        content: 'rawkey',
        isEncrypted: true,
      );
      expect(FileExportService.resolveMediaKeyB64(legacyImg), equals('rawkey'));

      final fileMsg = makeMessage(
        type: MessageType.file,
        content: jsonEncode({
          'key': 'file-secret-key',
          'file_name': 'kontrak.pdf',
          'file_size': 1024,
          'mime_type': 'application/pdf',
        }),
      );
      expect(
        FileExportService.resolveMediaKeyB64(fileMsg),
        equals('file-secret-key'),
      );
    });

    test('resolveExportMetadata menghasilkan nama anonim kanonis & mendeteksi header PNG', () {
      final imgMsg = makeMessage(type: MessageType.image, content: '{"key":"k"}');
      final defaultImg = FileExportService.resolveExportMetadata(imgMsg);
      expect(defaultImg.fileName, startsWith('mekaar_foto_'));
      expect(defaultImg.fileName, endsWith('.jpg'));
      expect(defaultImg.mimeType, equals('image/jpeg'));

      final pngImg = FileExportService.resolveExportMetadata(
        imgMsg,
        headerBytes: const [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13],
      );
      expect(pngImg.fileName, startsWith('mekaar_foto_'));
      expect(pngImg.fileName, endsWith('.png'));
      expect(pngImg.mimeType, equals('image/png'));

      final vidMsg = makeMessage(type: MessageType.video, content: '{"key":"k"}');
      final vidMeta = FileExportService.resolveExportMetadata(vidMsg);
      expect(vidMeta.fileName, startsWith('mekaar_video_'));
      expect(vidMeta.fileName, endsWith('.mp4'));
      expect(vidMeta.mimeType, equals('video/mp4'));

      final voiceMsg = makeMessage(type: MessageType.voice, content: '{"key":"k"}');
      final voiceMeta = FileExportService.resolveExportMetadata(voiceMsg);
      expect(voiceMeta.fileName, startsWith('mekaar_suara_'));
      expect(voiceMeta.fileName, endsWith('.m4a'));
      expect(voiceMeta.mimeType, equals('audio/mp4'));

      final docMsg = makeMessage(
        type: MessageType.file,
        content: jsonEncode({
          'key': 'k',
          'file_name': 'laporan_audit.pdf',
          'file_size': 512,
          'mime_type': 'application/pdf',
        }),
      );
      final docMeta = FileExportService.resolveExportMetadata(docMsg);
      expect(docMeta.fileName, equals('laporan_audit.pdf'));
      expect(docMeta.mimeType, equals('application/pdf'));
    });
  });

  group('Gelombang 4A — Peringatan Metadata Dokumen & Konversi Media (EX-02)', () {
    testWidgets('Foto di sheet Dokumen menampilkan peringatan & mengembalikan sendVisualAsMedia=true', (
      tester,
    ) async {
      final tempDir = Directory.systemTemp.createTempSync('mekaar_wave4a_img_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final jpgFile = File('${tempDir.path}${Platform.pathSeparator}foto.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);

      DocumentSendResult? result;

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await Navigator.of(context).push<DocumentSendResult>(
                    MaterialPageRoute(
                      builder: (_) => DocumentSendPreviewSheet.multi(
                        documents: [
                          DocumentDraftItem(
                            file: jpgFile,
                            fileName: 'foto.jpg',
                            fileSize: jpgFile.lengthSync(),
                          ),
                        ],
                      ),
                    ),
                  );
                },
                child: const Text('Buka Pratinjau'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Pratinjau'));
      await tester.pumpAndSettle();

      expect(find.text('Foto/video dikirim utuh'), findsOneWidget);
      final convertBtn = find.byKey(const ValueKey('send_visual_as_media_button'));
      expect(convertBtn, findsOneWidget);

      await tester.tap(convertBtn);
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.sendVisualAsMedia, isTrue);
    });

    testWidgets('Dokumen PDF saja menampilkan catatan info tanpa tombol konversi', (
      tester,
    ) async {
      final tempDir = Directory.systemTemp.createTempSync('mekaar_wave4a_pdf_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final pdfFile = File('${tempDir.path}${Platform.pathSeparator}laporan.pdf')
        ..writeAsBytesSync([0x25, 0x50, 0x44, 0x46]);

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: DocumentSendPreviewSheet.multi(
            documents: [
              DocumentDraftItem(
                file: pdfFile,
                fileName: 'laporan.pdf',
                fileSize: pdfFile.lengthSync(),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Berkas dikirim utuh beserta nama dan propertinya (mis. penulis dokumen).',
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('send_visual_as_media_button')),
        findsNothing,
      );
    });
  });

  group('Gelombang 4A — Kontrak Sumber & Dokumentasi (EX-06, EX-07, EX-08, EX-09)', () {
    test('Kontrak chat_composer, message_context_menu, about_mekaar_screen, & MEDIA_METADATA_VERIFICATION.md', () {
      final composerSrc =
          File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      expect(composerSrc, contains('MediaMetadataStripper.stripKeyboardMedia'));
      expect(composerSrc, contains('sendVisualAsMedia'));

      final aboutSrc =
          File('lib/features/settings/screens/about_mekaar_screen.dart')
              .readAsStringSync();
      expect(aboutSrc, contains('dokumen dikirim utuh'));
      expect(
        aboutSrc,
        isNot(
          contains(
            'Media obrolan tersimpan sebagai blob biner acak (.bin) tanpa memuat nama file asli',
          ),
        ),
      );

      final ctxMenuSrc =
          File('lib/core/widgets/bubbles/message_context_menu.dart')
              .readAsStringSync();
      expect(ctxMenuSrc, contains('exportMessageToDownloads'));

      final docFile = File('docs/MEDIA_METADATA_VERIFICATION.md');
      expect(docFile.existsSync(), isTrue);
      expect(docFile.readAsStringSync(), contains('exiftool'));
    });
  });
}
