import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/widgets/bubbles/bubble_media_helper.dart';
import 'package:mekaar_chat/core/widgets/bubbles/image_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/media_preview_size_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/video_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/handlers/chat_media_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Membuat berkas PNG RGBA solid valid dengan dimensi [width] x [height] secara murni.
Uint8List _buildSolidPngBytes(int width, int height) {
  int crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc ^= byte;
      for (var i = 0; i < 8; i++) {
        if ((crc & 1) != 0) {
          crc = (crc >> 1) ^ 0xEDB88320;
        } else {
          crc >>= 1;
        }
      }
    }
    return crc ^ 0xFFFFFFFF;
  }

  List<int> u32be(int v) => [
        (v >> 24) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 8) & 0xFF,
        v & 0xFF,
      ];

  List<int> chunk(String type, List<int> data) {
    final typeBytes = ascii.encode(type);
    final crcInput = [...typeBytes, ...data];
    return [...u32be(data.length), ...typeBytes, ...data, ...u32be(crc32(crcInput))];
  }

  final ihdr = <int>[
    ...u32be(width),
    ...u32be(height),
    8, // bit depth
    6, // color type RGBA
    0, // compression
    0, // filter
    0, // interlace
  ];

  final rawRows = <int>[];
  for (var y = 0; y < height; y++) {
    rawRows.add(0); // filter type None
    for (var x = 0; x < width; x++) {
      rawRows.addAll(const [33, 150, 243, 255]);
    }
  }
  final idat = zlib.encode(rawRows);

  return Uint8List.fromList([
    137, 80, 78, 71, 13, 10, 26, 10, // PNG signature
    ...chunk('IHDR', ihdr),
    ...chunk('IDAT', idat),
    ...chunk('IEND', const []),
  ]);
}

Message _mediaMsg({
  required String id,
  required MessageType type,
  required String content,
  String? mediaUrl,
  bool isEncrypted = true,
  bool isViewOnce = false,
}) {
  final ts = DateTime.utc(2027, 1, 2, 10, 0);
  return Message(
    id: id,
    roomId: 'room-aspect',
    senderId: 'bob',
    content: content,
    mediaUrl: mediaUrl ?? 'https://media.test/$id.bin',
    type: type,
    isEncrypted: isEncrypted,
    isViewOnce: isViewOnce,
    createdAt: ts,
    updatedAt: ts,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File portraitPngFile;

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempDir = Directory.systemTemp.createTempSync('mekaar_media_aspect_');
    portraitPngFile = File('${tempDir.path}/portrait_9x16.png')
      ..writeAsBytesSync(_buildSolidPngBytes(18, 32));
  });

  setUp(() {
    clearDecryptedMediaMemoryCache();
    clearProbedImageDimensionsCache();
  });

  tearDownAll(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('resolveChatMediaPreviewSize & normalizeOrientedDimensions', () {
    test('mempertahankan rasio asli untuk 9:16, 3:4, 1:1, 4:3, dan 16:9', () {
      final p916 = resolveChatMediaPreviewSize(
        maxWidth: 300,
        aspectRatio: 1080 / 1920,
      );
      expect(p916.height, MekaarSizes.chatMediaMaxHeight);
      expect(p916.width, closeTo(191.25, 0.2));
      expect(p916.height, greaterThan(p916.width));

      final p34 = resolveChatMediaPreviewSize(
        maxWidth: 300,
        aspectRatio: 900 / 1200,
      );
      expect(p34.height, MekaarSizes.chatMediaMaxHeight);
      expect(p34.width, closeTo(255.0, 0.2));

      final sq = resolveChatMediaPreviewSize(maxWidth: 300, aspectRatio: 1.0);
      expect(sq.width, MekaarSizes.chatMediaMaxWidth);
      expect(sq.height, MekaarSizes.chatMediaMaxWidth);

      final l43 = resolveChatMediaPreviewSize(maxWidth: 300, aspectRatio: 4 / 3);
      expect(l43.width, MekaarSizes.chatMediaMaxWidth);
      expect(l43.height, closeTo(204.0, 0.2));

      final l169 = resolveChatMediaPreviewSize(
        maxWidth: 300,
        aspectRatio: 16 / 9,
      );
      expect(l169.width, MekaarSizes.chatMediaMaxWidth);
      expect(l169.height, closeTo(153.0, 0.2));
    });

    test('men-clamp rasio ekstrem & menghormati batas layar sempit', () {
      final longShot = resolveChatMediaPreviewSize(
        maxWidth: 300,
        aspectRatio: 9 / 32,
      );
      expect(longShot.height, MekaarSizes.chatMediaMaxHeight);
      expect(
        longShot.width,
        closeTo(MekaarSizes.chatMediaMaxHeight * MekaarSizes.chatMediaMinAspectRatio, 0.2),
      );

      final panorama = resolveChatMediaPreviewSize(
        maxWidth: 300,
        aspectRatio: 4 / 1,
      );
      expect(panorama.width, MekaarSizes.chatMediaMaxWidth);
      expect(
        panorama.height,
        closeTo(MekaarSizes.chatMediaMaxWidth / MekaarSizes.chatMediaMaxAspectRatio, 0.2),
      );

      final narrow = resolveChatMediaPreviewSize(
        maxWidth: 220,
        aspectRatio: 16 / 9,
      );
      expect(narrow.width, lessThanOrEqualTo(220));
    });

    test('normalizeOrientedDimensions menukar w/h pada rotasi 90 dan 270', () {
      expect(
        normalizeOrientedDimensions(width: 1920, height: 1080, orientation: 0),
        (width: 1920, height: 1080),
      );
      expect(
        normalizeOrientedDimensions(width: 1920, height: 1080, orientation: 180),
        (width: 1920, height: 1080),
      );
      expect(
        normalizeOrientedDimensions(width: 1920, height: 1080, orientation: 90),
        (width: 1080, height: 1920),
      );
      expect(
        normalizeOrientedDimensions(width: 1920, height: 1080, orientation: 270),
        (width: 1080, height: 1920),
      );
      expect(
        normalizeOrientedDimensions(width: 1920, height: 1080, orientation: -90),
        (width: 1080, height: 1920),
      );
      expect(
        normalizeOrientedDimensions(width: 0, height: 1080, orientation: 90),
        isNull,
      );
      expect(
        normalizeOrientedDimensions(width: null, height: 1080, orientation: 0),
        isNull,
      );
    });
  });

  group('buildImageContentPayload & parseMediaPayload dimensi opsional', () {
    test('menyematkan dan mengurai w/h dengan kompatibilitas mundur penuh', () {
      final withDims = ChatMediaHandler.buildImageContentPayload(
        fileKeyB64: 'k-123',
        width: 1080,
        height: 1920,
      );
      final withDimsMsg = _mediaMsg(
        id: 'm1',
        type: MessageType.image,
        content: withDims,
      );
      final parsedDims = parseMediaPayload(withDimsMsg);
      expect(parsedDims.fileKeyB64, 'k-123');
      expect(parseMediaDimensions(withDimsMsg), (width: 1080, height: 1920));

      // Tanpa caption, album, kind, maupun dimensi -> tetap string kunci murni.
      final plainLegacy = ChatMediaHandler.buildImageContentPayload(
        fileKeyB64: 'k-raw',
      );
      expect(plainLegacy, 'k-raw');

      // JSON lama tanpa w/h atau nilai tidak valid -> null.
      final legacyJson = jsonEncode({'key': 'k-old', 'caption': 'halo'});
      expect(
        parseMediaDimensions(
          _mediaMsg(id: 'm2', type: MessageType.image, content: legacyJson),
        ),
        isNull,
      );

      final invalidJson = jsonEncode({'key': 'k-bad', 'w': 0, 'h': 1920});
      expect(
        parseMediaDimensions(
          _mediaMsg(id: 'm3', type: MessageType.image, content: invalidJson),
        ),
        isNull,
      );
    });
  });

  group('Widget test ImageBubble & VideoBubble rasio asli', () {
    testWidgets('ImageBubble pesan lama PNG portrait merender tinggi > lebar setelah probe',
        (tester) async {
      final msg = _mediaMsg(
        id: 'legacy-portrait-1',
        type: MessageType.image,
        content: 'foto',
        mediaUrl: 'https://media.test/legacy-portrait.png',
        isEncrypted: false,
      );
      registerLocalMedia(msg.id, portraitPngFile, url: msg.mediaUrl);

      // Probe dijalankan dalam runAsync agar I/O dart:ui tidak terperangkap fake-async testWidgets.
      final probed = await tester.runAsync(
        () => probeImageFileDimensions(portraitPngFile),
      );
      expect(probed, (width: 18, height: 32));

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: ImageBubble(
                    message: msg,
                    textColor: Colors.black,
                    isPureFrameless: true,
                    onViewOnceOpened: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final imgSize = tester.getSize(find.byType(Image));
      expect(imgSize.height, greaterThan(imgSize.width));
      expect(imgSize.height, closeTo(MekaarSizes.chatMediaMaxHeight, 0.5));
      expect(imgSize.width, closeTo(191.25, 0.5));
    });

    testWidgets('ImageBubble dengan w/h portrait dan caption panjang mengunci lebar caption selebar foto',
        (tester) async {
      final content = ChatMediaHandler.buildImageContentPayload(
        fileKeyB64: 'k-img',
        caption: 'Ini adalah caption yang cukup panjang untuk membuktikan teks membungkus selebar gambar portrait.',
        width: 1080,
        height: 1920,
      );
      final msg = _mediaMsg(
        id: 'portrait-cap-1',
        type: MessageType.image,
        content: content,
        mediaUrl: 'https://media.test/portrait-cap.png',
      );
      registerLocalMedia(msg.id, portraitPngFile, url: msg.mediaUrl);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: ImageBubble(
                    message: msg,
                    textColor: Colors.black,
                    isPureFrameless: false,
                    caption:
                        'Ini adalah caption yang cukup panjang untuk membuktikan teks membungkus selebar gambar portrait.',
                    onViewOnceOpened: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final imgSize = tester.getSize(find.byType(Image));
      final bubbleSize = tester.getSize(find.byType(ImageBubble));
      expect(imgSize.height, greaterThan(imgSize.width));
      expect(bubbleSize.width, closeTo(imgSize.width, 0.5));
      expect(bubbleSize.width, lessThanOrEqualTo(192.0));
    });

    testWidgets('VideoBubble portrait 9:16 dan landscape 16:9 mengikuti rasio payload w/h',
        (tester) async {
      final portraitVid = _mediaMsg(
        id: 'vid-portrait',
        type: MessageType.video,
        content: ChatMediaHandler.buildImageContentPayload(
          fileKeyB64: 'k-vid-p',
          width: 1080,
          height: 1920,
        ),
      );
      final landscapeVid = _mediaMsg(
        id: 'vid-landscape',
        type: MessageType.video,
        content: ChatMediaHandler.buildImageContentPayload(
          fileKeyB64: 'k-vid-l',
          width: 1920,
          height: 1080,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: VideoBubble(
                    message: portraitVid,
                    textColor: Colors.black,
                    onViewOnceOpened: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final portraitSize = tester.getSize(find.byType(VideoBubble));
      expect(portraitSize.height, greaterThan(portraitSize.width));
      expect(portraitSize.height, closeTo(MekaarSizes.chatMediaMaxHeight, 0.5));

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: VideoBubble(
                    message: landscapeVid,
                    textColor: Colors.black,
                    onViewOnceOpened: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final landscapeSize = tester.getSize(find.byType(VideoBubble));
      expect(landscapeSize.width, greaterThan(landscapeSize.height));
      expect(landscapeSize.width, closeTo(MekaarSizes.chatMediaMaxWidth, 0.5));
    });

    testWidgets('Stiker dan view-once tetap tidak memakai rasio media payload',
        (tester) async {
      final viewOnceMsg = _mediaMsg(
        id: 'vo-1',
        type: MessageType.image,
        content: ChatMediaHandler.buildImageContentPayload(
          fileKeyB64: 'k-vo',
          width: 1080,
          height: 1920,
        ),
        isViewOnce: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ImageBubble(
                  message: viewOnceMsg,
                  textColor: Colors.black,
                  onViewOnceOpened: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.getSize(find.byType(Container).first), const Size(220, 180));

      final stickerMsg = _mediaMsg(
        id: 'stk-1',
        type: MessageType.image,
        content: 'stiker',
        mediaUrl: 'https://media.test/gboard_sticker.png',
        isEncrypted: false,
      );
      registerLocalMedia(stickerMsg.id, portraitPngFile, url: stickerMsg.mediaUrl);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ImageBubble(
                  message: stickerMsg,
                  textColor: Colors.black,
                  isSticker: true,
                  onViewOnceOpened: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final stickerSize = tester.getSize(find.byType(ImageBubble));
      expect(stickerSize.width, lessThanOrEqualTo(160));
      expect(stickerSize.height, lessThanOrEqualTo(160));
    });

    test('registerVideoThumbnail dan clearDecryptedMediaMemoryCache bekerja benar',
        () {
      expect(getCachedVideoThumbnail('vid-cache-1'), isNull);
      registerVideoThumbnail('vid-cache-1', portraitPngFile);
      expect(
        getCachedVideoThumbnail('vid-cache-1')?.path,
        portraitPngFile.path,
      );
      clearDecryptedMediaMemoryCache();
      expect(getCachedVideoThumbnail('vid-cache-1'), isNull);
    });

    testWidgets(
      'VideoBubble thumbnail portrait langsung tampil dan mengoreksi payload w/h terbalik',
      (tester) async {
        final legacySwappedVid = _mediaMsg(
          id: 'vid-swapped-portrait',
          type: MessageType.video,
          // Payload lama terkena bug swap video_compress Android (landscape 640x360).
          content: ChatMediaHandler.buildImageContentPayload(
            fileKeyB64: 'k-vid-swapped',
            width: 640,
            height: 360,
          ),
        );
        final probed = await tester.runAsync(
          () => probeImageFileDimensions(portraitPngFile),
        );
        expect(probed, (width: 18, height: 32));
        registerVideoThumbnail(legacySwappedVid.id, portraitPngFile);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 300),
                    child: VideoBubble(
                      message: legacySwappedVid,
                      textColor: Colors.black,
                      onViewOnceOpened: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(Image), findsOneWidget);
        final videoSize = tester.getSize(find.byType(VideoBubble));
        expect(videoSize.height, greaterThan(videoSize.width));
        expect(videoSize.height, closeTo(MekaarSizes.chatMediaMaxHeight, 0.5));
        expect(videoSize.width, closeTo(191.25, 0.5));
      },
    );

    testWidgets(
      'VideoBubble view-once tidak menampilkan thumbnail maupun rasio lokal',
      (tester) async {
        final viewOnceVid = _mediaMsg(
          id: 'vid-vo-thumb',
          type: MessageType.video,
          content: ChatMediaHandler.buildImageContentPayload(
            fileKeyB64: 'k-vid-vo',
            width: 1080,
            height: 1920,
          ),
          isViewOnce: true,
        );
        registerVideoThumbnail(viewOnceVid.id, portraitPngFile);
        registerMediaAspectRatio(viewOnceVid.id, 18, 32);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 300),
                    child: VideoBubble(
                      message: viewOnceVid,
                      textColor: Colors.black,
                      onViewOnceOpened: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(Image), findsNothing);
        final size = tester.getSize(find.byType(VideoBubble));
        expect(size.width, greaterThan(size.height));
      },
    );
  });
}
