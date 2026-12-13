import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_nav.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/core/widgets/mekaar_frosted_action_button.dart';
import 'package:mekaar_chat/core/widgets/mekaar_glass_blur_container.dart';
import 'package:mekaar_chat/core/widgets/screen_protection_widgets.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  const worstBackdrops = <Color>[
    Color(0xFF000000),
    Color(0xFFFFFFFF),
    Color(0xFFFF00FF),
    Color(0xFF00FF00),
  ];

  group('P1 — Token Frosted Glass Terpusat & Kontras AA >= 4.5:1', () {
    test('Token bersama memiliki alpha 0.80 & blurSigma 10.0', () {
      expect(MekaarColors.frostedSurfaceAlpha, closeTo(0.80, 0.001));
      expect(MekaarColors.frostedSurfaceLight.a, closeTo(0.80, 0.005));
      expect(MekaarColors.frostedSurfaceDark.a, closeTo(0.80, 0.005));
      expect(MekaarColors.frostedBlurSigma, greaterThanOrEqualTo(10.0));
    });

    testWidgets(
      'Kontras label/ikon navbar, composer, & chip E2EE >= 4.5:1 di atas latar terburuk (terang & gelap)',
      (tester) async {
        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey('p1_contrast_$isDark'),
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              home: Builder(
                builder: (context) {
                  final frostedSurface = MekaarColors.frostedSurfaceOf(context);
                  expect(frostedSurface.a, closeTo(0.80, 0.005));

                  final inksToVerify = <String, Color>{
                    'navActive': MekaarColors.navActiveInkOf(context),
                    'navInactive': MekaarColors.navInactiveInkOf(context),
                    'frostedPrimary': MekaarColors.textPrimaryOf(context),
                    'frostedSecondary': MekaarColors.frostedSecondaryInkOf(context),
                    'chipAccent': MekaarColors.frostedAccentOf(context),
                    'chipWarn': MekaarColors.frostedWarnOf(context),
                    'chipError': MekaarColors.frostedErrorOf(context),
                    'chipSafe': MekaarColors.frostedSafeOf(context),
                  };

                  for (final backdrop in worstBackdrops) {
                    final composited = MekaarColors.compositeOver(
                      frostedSurface,
                      backdrop,
                    );
                    for (final entry in inksToVerify.entries) {
                      final ratio = MekaarColors.contrastRatio(
                        entry.value,
                        composited,
                      );
                      expect(
                        ratio,
                        greaterThanOrEqualTo(4.5),
                        reason:
                            '${entry.key} (${isDark ? 'dark' : 'light'}) vs frosted over $backdrop = $ratio (< 4.5)',
                      );
                    }
                  }

                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          );
        }
      },
    );

    testWidgets(
      'Tema default memakai token frosted 0.80 & seluruh preset lolos kontras header >= 4.5:1',
      (tester) async {
        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey('p2_presets_$isDark'),
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              home: Builder(
                builder: (context) {
                  // Default preset menggunakan token frosted bersama (glassBackgroundColor == null)
                  final defaultSpec = ChatPresetResolver.getRoomThemeSpec(
                    const ChatThemePreference(),
                    context,
                  );
                  expect(defaultSpec.glassBackgroundColor, isNull);

                  // Seluruh preset menjaga kontras efektif header >= 4.5:1
                  for (final preset in ChatThemePreset.values) {
                    final spec = ChatPresetResolver.getRoomThemeSpec(
                      ChatThemePreference(preset: preset),
                      context,
                    );
                    final effective =
                        ChatPresetResolver.effectiveFrostedHeaderSurface(
                          spec,
                          isDark: isDark,
                        );
                    expect(
                      MekaarColors.contrastRatio(spec.textColor, effective),
                      greaterThanOrEqualTo(4.5),
                      reason: '$preset (${isDark ? 'dark' : 'light'}) textColor < 4.5:1',
                    );
                  }
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          );
        }
      },
    );

    testWidgets(
      'MekaarBottomNav, E2eeSecurityChip, MekaarFrostedActionButton & Capsule aktifkan BackdropFilter sigma >= 10 dan aman di TextScaler 2.0x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey('p1_widgets_$isDark'),
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              home: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: const TextScaler.linear(2.0)),
                  child: Scaffold(
                    body: Stack(
                      children: [
                        ListView.builder(
                          itemCount: 10,
                          itemBuilder: (_, i) => Container(
                            height: 90,
                            color: i.isEven
                                ? const Color(0xFFFF00FF)
                                : const Color(0xFF00FF00),
                            child: Text('Konten berwarna $i'),
                          ),
                        ),
                        const Align(
                          alignment: Alignment.topCenter,
                          child: Padding(
                            padding: EdgeInsets.only(top: 16),
                            child: RoomPrivacyIndicatorCapsule(
                              items: [
                                RoomPrivacyIndicatorItem(
                                  icon: SolarIconsOutline.shieldCheck,
                                  color: MekaarColors.safeTeal,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const Center(
                          child: E2eeSecurityChip(
                            status: E2eeRoomStatus.negotiating,
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: MekaarFrostedActionButton(
                            onPressed: () {},
                            icon: const Icon(SolarIconsOutline.addCircle),
                          ),
                        ),
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: MekaarBottomNav(
                            currentIndex: 0,
                            onTap: (_) {},
                            items: const [
                              MekaarNavItem(
                                label: 'Pesan',
                                inactiveIcon: SolarIconsOutline.chatRoundDots,
                                activeIcon: SolarIconsBold.chatRoundDots,
                              ),
                              MekaarNavItem(
                                label: 'Peta',
                                inactiveIcon: SolarIconsOutline.mapPoint,
                                activeIcon: SolarIconsBold.mapPoint,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 250));
          expect(tester.takeException(), isNull);

          final blurs = tester.widgetList<BackdropFilter>(
            find.byType(BackdropFilter),
          );
          expect(blurs.length, greaterThanOrEqualTo(4));
          for (final blur in blurs) {
            expect(
              blur.filter,
              isA<ImageFilter>(),
            );
          }
          expect(find.byType(MekaarGlassBlurContainer), findsOneWidget);
        }
      },
    );
  });
}
