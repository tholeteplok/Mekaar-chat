import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/widgets/mekaar_phone_mockup.dart';

void main() {
  group('resolvePreviewCameraMode matrix', () {
    test('maps every camera trigger to expected full/bubbleZoom mode', () {
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.presetSelected),
        MekaarPreviewCameraMode.full,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.tabWallpaper),
        MekaarPreviewCameraMode.full,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.wallpaperChanged),
        MekaarPreviewCameraMode.full,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.reset),
        MekaarPreviewCameraMode.full,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.tabShape),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.tabColor),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.tabFont),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.styleChanged),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.colorChanged),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.fontChanged),
        MekaarPreviewCameraMode.bubbleZoom,
      );
      expect(
        resolvePreviewCameraMode(MekaarPreviewCameraTrigger.textScaleChanged),
        MekaarPreviewCameraMode.bubbleZoom,
      );
    });

    test('previewCameraModeLabel returns parallel Indonesian labels', () {
      expect(
        previewCameraModeLabel(MekaarPreviewCameraMode.full),
        equals('Layar Penuh'),
      );
      expect(
        previewCameraModeLabel(MekaarPreviewCameraMode.bubbleZoom),
        equals('Fokus Gelembung'),
      );
      for (final mode in MekaarPreviewCameraMode.values) {
        expect(previewCameraModeLabel(mode), isNot(contains('Zoom Gelembung')));
      }
    });
  });

  group('MekaarPhoneMockup widget', () {
    testWidgets('applies base scale from 300dp internal canvas into 126dp viewport (136x276 frame)', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: MekaarPhoneMockup(
                isDark: false,
                child: MekaarPreviewCameraTransform(
                  mode: MekaarPreviewCameraMode.bubbleZoom,
                  zoomScale: 1.42,
                  child: SizedBox(width: 200, height: 100),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final frameSize = tester.getSize(find.byKey(MekaarPhoneMockup.frameKey));
      expect(frameSize.width, closeTo(136.0, 0.5));
      expect(frameSize.height, closeTo(276.0, 0.5));

      final internalSize =
          tester.getSize(find.byKey(MekaarPhoneMockup.internalCanvasKey));
      expect(internalSize.width, closeTo(300.0, 0.5));

      final scaleTransform = tester.widget<Transform>(
        find.byKey(MekaarPhoneMockup.scaledCanvasKey),
      );
      expect(scaleTransform.transform.storage[0], closeTo(0.42, 0.01));
      expect(scaleTransform.transform.storage[5], closeTo(0.42, 0.01));

      // Zoom adalah transform tambahan di atas skala dasar
      final cameraAnim = tester.widget<AnimatedScale>(
        find.byKey(MekaarPreviewCameraTransform.transformKey),
      );
      expect(cameraAnim.scale, closeTo(1.42, 0.01));
    });

    testWidgets('is display-only via IgnorePointer and updates background for dark mode', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: MekaarPhoneMockup(
                isDark: false,
                child: Text('Isi Contoh'),
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(MekaarPhoneMockup.frameKey), findsOneWidget);
      expect(find.byKey(MekaarPhoneMockup.viewportKey), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byKey(MekaarPhoneMockup.frameKey),
          matching: find.byType(IgnorePointer),
        ),
        findsWidgets,
      );

      final lightContainer = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(MekaarPhoneMockup.viewportKey),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (lightContainer.decoration as BoxDecoration?)?.color,
        equals(AppColors.lightBlue),
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: MekaarPhoneMockup(
                isDark: true,
                child: Text('Isi Contoh'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final darkContainer = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(MekaarPhoneMockup.viewportKey),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (darkContainer.decoration as BoxDecoration?)?.color,
        equals(AppColors.darkBlue),
      );
    });
  });

  group('MekaarPreviewCameraTransform', () {
    testWidgets('interleaving full -> zoom -> full settles on final trigger', (tester) async {
      Widget buildWith(MekaarPreviewCameraMode mode, {bool disableAnimations = false}) {
        return MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: disableAnimations),
            child: Scaffold(
              body: MekaarPreviewCameraTransform(
                mode: mode,
                zoomScale: 1.38,
                child: const SizedBox(width: 100, height: 100),
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildWith(MekaarPreviewCameraMode.full));
      var anim = tester.widget<AnimatedScale>(
        find.byKey(MekaarPreviewCameraTransform.transformKey),
      );
      expect(anim.scale, 1.0);

      // Pindah cepat ke zoom lalu kembali ke full sebelum transisi selesai
      await tester.pumpWidget(buildWith(MekaarPreviewCameraMode.bubbleZoom));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpWidget(buildWith(MekaarPreviewCameraMode.full));
      await tester.pumpAndSettle();

      anim = tester.widget<AnimatedScale>(
        find.byKey(MekaarPreviewCameraTransform.transformKey),
      );
      expect(anim.scale, 1.0);

      // Respect reduce-motion
      await tester.pumpWidget(
        buildWith(MekaarPreviewCameraMode.bubbleZoom, disableAnimations: true),
      );
      anim = tester.widget<AnimatedScale>(
        find.byKey(MekaarPreviewCameraTransform.transformKey),
      );
      expect(anim.duration, Duration.zero);
      expect(anim.scale, 1.38);
    });
  });
}
