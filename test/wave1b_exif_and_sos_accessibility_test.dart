import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';
import 'package:mekaar_chat/core/widgets/sos_button.dart';
import 'package:mekaar_chat/data/services/media_compressor.dart';
import 'package:mekaar_chat/features/guardian/widgets/guardian_sos_alert_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Gelombang 1B — EXIF & Metadata Fail-Closed (EX-01, EX-03, EX-04, EX-05)', () {
    test('EX-03/EX-05: compressImage fail-closed (lempar MediaSanitizationException) saat encoder gagal/null', () async {
      final tempDir = await Directory.systemTemp.createTemp('wave1b_img_null_');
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

      try {
        final rawFile = File('${tempDir.path}${Platform.pathSeparator}sample.jpg');
        await rawFile.writeAsBytes(List<int>.filled(64, 1));

        await expectLater(
          () => MediaCompressor.compressImage(rawFile, shredOriginal: false),
          throwsA(isA<MediaSanitizationException>()),
        );
      } finally {
        MediaCompressor.resetTestOverrides();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('EX-05: compressImage tidak pernah fallback ke berkas mentah meski hasil kompresi lebih besar', () async {
      final tempDir = await Directory.systemTemp.createTemp('wave1b_img_larger_');
      bool? capturedKeepExif;
      bool? capturedAutoCorrectionAngle;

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
        capturedKeepExif = keepExif;
        capturedAutoCorrectionAngle = autoCorrectionAngle;
        await File(targetPath).writeAsBytes(List<int>.filled(512, 9));
        return XFile(targetPath);
      };

      try {
        final rawFile = File('${tempDir.path}${Platform.pathSeparator}small_raw.jpg');
        await rawFile.writeAsBytes(List<int>.filled(32, 7));

        final result = await MediaCompressor.compressImage(
          rawFile,
          shredOriginal: false,
        );

        expect(result.path, isNot(equals(rawFile.path)));
        expect(result.path, endsWith('_compressed.jpg'));
        expect(MediaCompressor.isAlreadySanitizedImage(result), isTrue);
        expect(capturedKeepExif, isFalse);
        expect(capturedAutoCorrectionAngle, isTrue);
      } finally {
        MediaCompressor.resetTestOverrides();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('EX-03/EX-05: compressVideo fail-closed dan tidak fallback ke berkas mentah meski membesar', () async {
      final tempDir = await Directory.systemTemp.createTemp('wave1b_vid_null_');
      MediaCompressor.debugVideoCompressorOverride = (_) async => null;

      try {
        final rawVideo = File('${tempDir.path}${Platform.pathSeparator}clip.mp4');
        await rawVideo.writeAsBytes(List<int>.filled(128, 3));

        await expectLater(
          () => MediaCompressor.compressVideo(rawVideo, shredOriginal: false),
          throwsA(isA<MediaSanitizationException>()),
        );

        final reencodedVideo = File(
          '${tempDir.path}${Platform.pathSeparator}clip_reencoded.mp4',
        );
        await reencodedVideo.writeAsBytes(List<int>.filled(512, 5));
        MediaCompressor.debugVideoCompressorOverride = (_) async => reencodedVideo;

        final sanitized = await MediaCompressor.compressVideo(
          rawVideo,
          shredOriginal: false,
        );
        expect(sanitized.path, equals(reencodedVideo.path));
        expect(MediaCompressor.isAlreadySanitizedVideo(sanitized), isTrue);
      } finally {
        MediaCompressor.resetTestOverrides();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('EX-01..EX-05 Struktur Source: keepExif=false, requestFullMetadata=false, dan gerbang upload ter-sanitasi', () {
      final compressorSrc = File('lib/data/services/media_compressor.dart').readAsStringSync();
      expect(compressorSrc, contains('keepExif: false'));
      expect(compressorSrc, contains('autoCorrectionAngle: true'));
      expect(compressorSrc, contains('class MediaSanitizationException'));
      expect(compressorSrc, isNot(contains('if (compressedSize >= originalSize)')));

      final mediaHandlerSrc = File('lib/features/chat/handlers/chat_media_handler.dart').readAsStringSync();
      expect(mediaHandlerSrc, contains('MediaCompressor.compressImage'));
      expect(mediaHandlerSrc, contains('MediaCompressor.compressVideo'));
      expect(mediaHandlerSrc, contains('on MediaSanitizationException'));

      final chatRepoSrc = File('lib/data/repositories/chat_repository.dart').readAsStringSync();
      expect(chatRepoSrc, contains('Future<String?> uploadGroupAvatar'));
      expect(chatRepoSrc, contains('MediaCompressor.compressImage'));

      final pickerFiles = <String>[
        'lib/data/services/image_picker_service.dart',
        'lib/features/chat/screens/create_group_details_screen.dart',
        'lib/features/chat/screens/group_details_screen.dart',
        'lib/features/settings/screens/chat_theme_settings_screen.dart',
        'lib/features/chat/widgets/chat_composer.dart',
      ];
      for (final path in pickerFiles) {
        final content = File(path).readAsStringSync();
        expect(
          content,
          contains('requestFullMetadata: false'),
          reason: '$path wajib menyetel requestFullMetadata: false pada ImagePicker',
        );
      }

      final imagePickerSvcSrc = File('lib/data/services/image_picker_service.dart').readAsStringSync();
      expect(imagePickerSvcSrc, contains('keepExif: false'));
    });
  });

  group('Gelombang 1B — Aksesibilitas Banner SOS & Kontrol Darurat (AK-01, AK-02)', () {
    testWidgets('AK-01: MekaarBanner(isSolid: true) merender latar solid dan ikon putih', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: MekaarBanner(
              color: MekaarColors.sosDeep,
              isSolid: true,
              icon: Icons.warning_rounded,
              content: Text('Konten Darurat', style: TextStyle(color: Colors.white)),
            ),
          ),
        ),
      );

      final container = tester.widget<Container>(
        find.descendant(
          of: find.byType(MekaarBanner),
          matching: find.byType(Container),
        ).first,
      );
      final decoration = container.decoration! as BoxDecoration;
      expect(decoration.color, equals(MekaarColors.sosDeep));

      final icon = tester.widget<Icon>(find.byIcon(Icons.warning_rounded));
      expect(icon.color, equals(Colors.white));
    });

    testWidgets('AK-01: GuardianSOSAlertBanner pakai sosDeep solid, bebas hex hardcoded, dan target sentuh >= 48x48', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeGuardedSessionsProvider.overrideWith(
              (ref) async => [
                {
                  'id': 'sess-1',
                  'user_id': 'u-1',
                  'user_name': 'Sari',
                  'message': 'Butuh bantuan segera',
                },
              ],
            ),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: GuardianSOSAlertBanner(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      final banner = tester.widget<MekaarBanner>(find.byType(MekaarBanner));
      expect(banner.isSolid, isTrue);
      expect(banner.color, equals(MekaarColors.sosDeep));

      // Pastikan tombol mute dan lacak berukuran minimal 48x48dp dan berlabel aksesibel
      final muteInk = find.ancestor(
        of: find.byTooltip('Bisukan alarm'),
        matching: find.byType(Semantics),
      );
      expect(muteInk, findsWidgets);

      final muteTooltipBox = tester.getSize(find.byTooltip('Bisukan alarm'));
      expect(muteTooltipBox.width, greaterThanOrEqualTo(48.0));
      expect(muteTooltipBox.height, greaterThanOrEqualTo(48.0));

      final trackTooltipBox = tester.getSize(find.byTooltip('Lacak lokasi darurat'));
      expect(trackTooltipBox.width, greaterThanOrEqualTo(48.0));
      expect(trackTooltipBox.height, greaterThanOrEqualTo(48.0));

      // Pastikan tidak ada hardcoded Color(0xFFFEF08A) yang kontrasnya buruk di source
      final bannerSrc = File(
        'lib/features/guardian/widgets/guardian_sos_alert_banner.dart',
      ).readAsStringSync();
      expect(bannerSrc, isNot(contains('0xFFFEF08A')));
    });

    testWidgets('AK-02: SOSButton mendukung aktivasi screen-reader (SemanticsAction.tap) via dialog konfirmasi 2 langkah', (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      var triggeredCount = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SOSButton(
                  isActive: false,
                  onPressed: () => triggeredCount++,
                ),
              ),
            ),
          ),
        );

        final sosFinder = find.byType(SOSButton);
        final semNode = tester.getSemantics(sosFinder);
        expect(semNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

        // Jalankan aksi semantik tap (simulasi TalkBack / Switch Access)
        semNode.owner!.performAction(
          semNode.id,
          SemanticsAction.tap,
        );
        await tester.pumpAndSettle();

        // Belum langsung memicu sebelum konfirmasi
        expect(triggeredCount, equals(0));
        expect(find.text('Aktifkan SOS Darurat?'), findsOneWidget);

        // Konfirmasi lewat dialog
        await tester.tap(find.text('Aktifkan SOS'));
        await tester.pumpAndSettle();

        expect(triggeredCount, equals(1));
      } finally {
        semanticsHandle.dispose();
      }
    });

    testWidgets('AK-02: SOSButton saat isActive=true memanggil onPressed langsung lewat SemanticsAction.tap', (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      var openedStatus = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SOSButton(
                  isActive: true,
                  onPressed: () => openedStatus++,
                ),
              ),
            ),
          ),
        );

        final semNode = tester.getSemantics(find.byType(SOSButton));
        expect(semNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

        semNode.owner!.performAction(
          semNode.id,
          SemanticsAction.tap,
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(openedStatus, equals(1));
      } finally {
        semanticsHandle.dispose();
      }
    });
  });
}
