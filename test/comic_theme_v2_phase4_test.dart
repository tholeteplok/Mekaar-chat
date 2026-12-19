import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mekaar_chat/core/constants/comic_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/typography.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/avatar.dart';
import 'package:mekaar_chat/core/widgets/comic_theme_widgets.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_glass_blur_container.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';

void main() {
  group('Tema Comic v2 Phase 4 — T8 Masthead & Panel Komposer', () {
    testWidgets(
      'CustomAppBar isMaterialHeader merender ComicPortraitFrame & comicDisplay saat isComic true di Light & Dark',
      (tester) async {
        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey('appbar_comic_$isDark'),
              theme: isDark ? ThemeData.dark() : ThemeData.light(),
              home: const Scaffold(
                appBar: CustomAppBar(
                  isMaterialHeader: true,
                  isComic: true,
                  title: 'Tim Garda Mekaar',
                  avatarInitial: 'T',
                  subtitle: 'Online',
                ),
              ),
            ),
          );

          expect(find.byType(ComicPortraitFrame), findsOneWidget);
          final titleWidget = tester.widget<Text>(find.text('Tim Garda Mekaar'));
          expect(
            titleWidget.style?.fontFamily,
            equals(MekaarTypography.brandFontFamily),
          );
          expect(titleWidget.style?.fontWeight, equals(FontWeight.w800));
          expect(tester.takeException(), isNull);
        }

        await tester.pumpWidget(
          const MaterialApp(
            key: ValueKey('appbar_default'),
            home: Scaffold(
              appBar: CustomAppBar(
                isMaterialHeader: true,
                isComic: false,
                title: 'Tim Garda Mekaar',
                avatarInitial: 'T',
              ),
            ),
          ),
        );

        expect(find.byType(ComicPortraitFrame), findsNothing);
        expect(find.byType(Avatar), findsOneWidget);
      },
    );

    testWidgets(
      'ChatComposer merender panel komik bertepi tegas tanpa MekaarGlassBlurContainer saat tema Comic aktif',
      (tester) async {
        final controller = TextEditingController();
        final focusNode = FocusNode();
        addTearDown(() {
          controller.dispose();
          focusNode.dispose();
        });

        SharedPreferences.setMockInitialValues({
          'mekaar_chat_theme_pref': jsonEncode(ChatThemePreference.comic.toJson()),
        });

        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('composer_comic_scope'),
            child: MaterialApp(
              theme: ThemeData.light(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: Builder(
                    builder: (context) {
                      final spec = ChatPresetResolver.getRoomThemeSpec(
                        ChatThemePreference.comic,
                        context,
                      );
                      return ChatComposer(
                        controller: controller,
                        focusNode: focusNode,
                        replyMessage: null,
                        onCancelReply: () {},
                        onSend: () {},
                        roomThemeSpec: spec,
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const ValueKey('chat_composer_text_field')),
          findsOneWidget,
        );
        expect(find.byType(MekaarGlassBlurContainer), findsNothing);

        final comicPanelFinder = find.byWidgetPredicate((widget) {
          if (widget is! Container) return false;
          final dec = widget.decoration;
          if (dec is! BoxDecoration) return false;
          final border = dec.border;
          if (border is! Border) return false;
          return border.top.width == MekaarComicMetrics.borderWidth &&
              dec.boxShadow != null &&
              dec.boxShadow!.isNotEmpty &&
              dec.boxShadow!.first.blurRadius == 0;
        });
        expect(comicPanelFinder, findsNWidgets(3));
        expect(tester.takeException(), isNull);

        SharedPreferences.setMockInitialValues({
          'mekaar_chat_theme_pref': jsonEncode(ChatThemePreference.mekaar.toJson()),
        });

        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('composer_mekaar_scope'),
            child: MaterialApp(
              theme: ThemeData.light(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: Builder(
                    builder: (context) {
                      final spec = ChatPresetResolver.getRoomThemeSpec(
                        ChatThemePreference.mekaar,
                        context,
                      );
                      return ChatComposer(
                        controller: controller,
                        focusNode: focusNode,
                        replyMessage: null,
                        onCancelReply: () {},
                        onSend: () {},
                        roomThemeSpec: spec,
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(MekaarGlassBlurContainer), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
