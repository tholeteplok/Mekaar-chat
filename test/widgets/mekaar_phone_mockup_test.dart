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
  });

  group('MekaarPhoneMockup widget', () {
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
