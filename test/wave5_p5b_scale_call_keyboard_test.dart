import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/animations.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:mekaar_chat/core/widgets/mekaar_sliding_segment_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_tab_header.dart';
import 'package:mekaar_chat/core/widgets/mekaar_top_bar.dart';
import 'package:mekaar_chat/core/widgets/scroll_to_bottom_button.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'wave4b2_screen_accessibility_test.dart' as wave4b2;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('T-P5-3 — Skala Teks 2.0x Tanpa Clipping atau RenderFlex Overflow', () {
    testWidgets('MekaarTopBar di MekaarScaffold menskalakan tinggi tanpa clamp 1.15 pada 2.0x', (
      tester,
    ) async {
      final topBarSrc = File('lib/core/widgets/mekaar_top_bar.dart').readAsStringSync();
      expect(topBarSrc.contains('maxScaleFactor: 1.15'), isFalse);

      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const bar = MekaarTopBar(
        title: 'Pengaturan Keamanan & Privasi Lanjutan',
        subtitle: 'Kelola kunci enkripsi, PIN samaran, dan log perangkat Anda',
        showBackButton: true,
      );

      late double scaledPreferredHeight;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 800),
                textScaler: TextScaler.linear(2.0),
              ),
              child: Builder(
                builder: (ctx) {
                  scaledPreferredHeight = bar.preferredSizeFor(ctx).height;
                  return MekaarScaffold(
                    appBar: bar,
                    body: const Center(child: Text('Konten Utama')),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(scaledPreferredHeight, greaterThan(136.0));
      final renderedSize = tester.getSize(find.byType(MekaarTopBar));
      expect(renderedSize.height, greaterThan(136.0));
      expect(renderedSize.height, lessThanOrEqualTo(scaledPreferredHeight));
    });

    testWidgets('CustomAppBar (standard, floating, materialHeader) aman pada skala teks 2.0x', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (final mode in ['standard', 'floating', 'material']) {
        final bar = CustomAppBar(
          title: 'Kontak Darurat Terpercaya Sekali',
          subtitle: 'Online - Terenkripsi End-to-End',
          avatarInitial: 'K',
          showOnlineIndicator: true,
          isOnline: true,
          isFloating: mode == 'floating',
          isMaterialHeader: mode == 'material',
          onAvatarTap: () {},
        );

        late double scaledHeight;
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(360, 800),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: Builder(
                  builder: (ctx) {
                    scaledHeight = bar.preferredSizeFor(ctx).height;
                    return MekaarScaffold(
                      appBar: bar,
                      body: const SizedBox.expand(),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester.takeException(),
          isNull,
          reason: 'Mode CustomAppBar "$mode" gagal/overflow pada textScale 2.0x',
        );
        expect(
          scaledHeight,
          greaterThan(mode == 'floating' ? (kToolbarHeight + 20.0) : kToolbarHeight),
        );
      }
    });

    testWidgets('E2eeSecurityChip needsRestore & ChatComposer tidak overflow pada skala teks 2.0x', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2.0),
            ),
            child: Scaffold(
              body: Center(
                child: E2eeSecurityChip(
                  status: E2eeRoomStatus.needsRestore,
                  onRestore: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final controller = TextEditingController(
        text: 'Baris 1\nBaris 2\nBaris 3\nBaris 4\nBaris 5',
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 800),
                textScaler: TextScaler.linear(2.0),
              ),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ChatComposer(
                    chatId: 'room-scale-2x',
                    controller: controller,
                    replyMessage: null,
                    onSend: () {},
                    onCancelReply: () {},
                    roomThemeSpec: const ChatRoomThemeSpec(
                      preset: ChatThemePreset.mekaar,
                      primaryAccentColor: MekaarColors.blue,
                      secondaryAccentColor: MekaarColors.darkBlue,
                      iconColor: MekaarColors.blue,
                      textColor: MekaarColors.textPrimaryLight,
                      subtitleColor: MekaarColors.textSecondaryLight,
                    ),
                    e2eeStatus: E2eeRoomStatus.needsRestore,
                    onRestoreE2ee: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('T-P5-3 — Aksesibilitas CallScreen (Kontrol Pembaca Layar, LiveRegion, Kontras, 2.0x)', () {
    test('resolveCallControlsVisibility menjaga kontrol selalu terlihat saat accessibleNavigation aktif', () {
      expect(
        resolveCallControlsVisibility(
          canHideControls: true,
          controlsVisible: false,
          accessibleNavigation: true,
        ),
        isTrue,
      );
      expect(
        resolveCallControlsVisibility(
          canHideControls: true,
          controlsVisible: false,
          accessibleNavigation: false,
        ),
        isFalse,
      );
      expect(
        resolveCallControlsVisibility(
          canHideControls: false,
          controlsVisible: false,
          accessibleNavigation: false,
        ),
        isTrue,
      );
    });

    test('CallScreen memakai 1 liveRegion status panggilan, restore keyboard/semantics, & kontras error >= 4.5:1', () {
      final callSrc = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();

      // Hanya 1 liveRegion utama untuk status panggilan (bukan 2 yang memicu pengumuman ganda)
      expect(callSrc, contains("key: const ValueKey('call_status_live_region')"));
      final liveRegionCount = RegExp(r'liveRegion\s*:\s*true').allMatches(callSrc).length;
      // 1 untuk call_status_live_region + 1 untuk CallRemoteMutedChip + 1 untuk CallWeakConnectionChip
      expect(liveRegionCount, equals(3));

      // Kontrak kontrol error tidak lagi memakai sosRed low-contrast di atas latar gelap CallScreen
      expect(callSrc.contains('MekaarColors.sosRed'), isFalse);
      expect(callSrc, contains('MekaarColors.errorDarkInk'));
      expect(callSrc, contains('MekaarColors.sosDeep'));
      expect(callSrc, contains('Tampilkan kontrol panggilan'));
      expect(callSrc, contains('Expanded(\n                            child: _controlButton('));

      expect(
        MekaarColors.contrastRatio(MekaarColors.errorDarkInk, Colors.black),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          MekaarColors.errorDarkInk,
          MekaarColors.stealthCard,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(MekaarColors.sosDeep, Colors.white),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets('Pola tombol kontrol CallScreen (Expanded x 4) & teks IncomingCall aman pada 2.0x', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.darkTheme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 800),
              textScaler: TextScaler.linear(2.0),
            ),
            child: Scaffold(
              backgroundColor: Colors.black,
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Text(
                    'Panggilan Video Masuk...',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: const [
                      Expanded(
                        child: Text(
                          'Speaker',
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          'Kamera Mati',
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          'Mikrofon',
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          'Akhiri',
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('T-P5-3 — Fokus Keyboard (Tab, Enter, Space) & Audit GestureDetector', () {
    testWidgets('PressableScale(onLongPress:) tanpa onTap dapat difokus Tab, menampilkan ring, & aktif via Enter/Space', (
      tester,
    ) async {
      var longPressCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: PressableScale(
                onLongPress: () => longPressCount++,
                child: const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Tekan Lama'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      final focusDecorations = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .where((d) {
            final dec = d.decoration;
            return dec is BoxDecoration && dec.border != null;
          });
      expect(focusDecorations, isNotEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(longPressCount, equals(2));
    });

    testWidgets('MekaarSlidingSegmentBar, ScrollToBottomButton, & MekaarTabHeader mendukung navigasi Tab & Enter/Space', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        var selectedTab = 0;
        var scrolledCount = 0;
        var searchClosedCount = 0;
        final searchController = TextEditingController(text: 'Budi');
        addTearDown(searchController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: StatefulBuilder(
              builder: (context, setState) {
                return Scaffold(
                  body: Column(
                    children: [
                      MekaarTabHeader(
                        title: 'Obrolan',
                        isSearchActive: true,
                        searchController: searchController,
                        onSearchChanged: (_) => setState(() {}),
                        onSearchClosed: () => searchClosedCount++,
                      ),
                      MekaarSlidingSegmentBar(
                        tabs: const ['Semua', 'Grup'],
                        selectedIndex: selectedTab,
                        onTabSelected: (idx) => setState(() => selectedTab = idx),
                      ),
                      ScrollToBottomButton(
                        visible: true,
                        onTap: () => scrolledCount++,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Hit target tombol clear & Batal pada MekaarTabHeader >= 48dp
        expect(
          tester.getSize(find.bySemanticsLabel('Hapus kata kunci pencarian')).height,
          greaterThanOrEqualTo(48),
        );
        expect(
          tester.getSize(find.bySemanticsLabel('Tutup pencarian')).height,
          greaterThanOrEqualTo(48),
        );

        // Traversal Tab dari TextField -> Hapus -> Batal -> Tab 0 -> Tab 1 -> ScrollToBottom
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(searchController.text, isEmpty);

        // Setelah teks kosong, tombol Hapus non-fokus; Tab berikutnya mendarat ke Batal -> Tutup pencarian
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(searchClosedCount, equals(1));

        // Tab ke segment "Semua", lalu ke segment "Grup", lalu aktifkan via Space
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(selectedTab, equals(1));

        // Tab ke ScrollToBottomButton, lalu aktifkan via Enter
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(scrolledCount, equals(1));
      } finally {
        handle.dispose();
      }
    });

    test('B-11: docs/GESTURE_DETECTOR_ACCESSIBILITY_AUDIT.md cocok 1:1 dengan pengklasifikasi ancestor struktural & verifikasi alternatif Non-Tap + 8 counter-example', () {
      const catFocus = 'Fokusabel Interaktif';
      const catNonTap = 'Gestur Khusus Non-Tap + Alternatif';

      List<({int line, String category, String file})> scanGestureDetectorsInSource(
        String src,
        String path,
      ) {
        bool isIdentStart(int c) =>
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36;
        bool isIdentPart(int c) => isIdentStart(c) || (c >= 48 && c <= 57);

        int skipString(int idx) {
          var i = idx;
          var isRaw = false;
          var qIdx = i;
          if (src.codeUnitAt(i) == 114 &&
              i + 1 < src.length &&
              (src.codeUnitAt(i + 1) == 39 || src.codeUnitAt(i + 1) == 34)) {
            isRaw = true;
            qIdx = i + 1;
          }
          final q = src.codeUnitAt(qIdx);
          final isTriple = qIdx + 2 < src.length &&
              src.codeUnitAt(qIdx + 1) == q &&
              src.codeUnitAt(qIdx + 2) == q;
          i += (qIdx - i) + (isTriple ? 3 : 1);
          while (i < src.length) {
            final ch = src.codeUnitAt(i);
            if (!isRaw && ch == 92) {
              i += 2;
              continue;
            }
            if (!isRaw &&
                ch == 36 &&
                i + 1 < src.length &&
                src.codeUnitAt(i + 1) == 123) {
              i += 2;
              var interpDepth = 1;
              while (i < src.length && interpDepth > 0) {
                final ic = src.codeUnitAt(i);
                if (ic == 39 ||
                    ic == 34 ||
                    (ic == 114 &&
                        i + 1 < src.length &&
                        (src.codeUnitAt(i + 1) == 39 ||
                            src.codeUnitAt(i + 1) == 34))) {
                  i = skipString(i);
                  continue;
                }
                if (ic == 123) {
                  interpDepth++;
                } else if (ic == 125) {
                  interpDepth--;
                }
                i++;
              }
              continue;
            }
            if (ch == q) {
              if (isTriple) {
                if (i + 2 < src.length &&
                    src.codeUnitAt(i + 1) == q &&
                    src.codeUnitAt(i + 2) == q) {
                  return i + 3;
                }
                i += 1;
                continue;
              } else {
                return i + 1;
              }
            }
            if (!isTriple && (ch == 10 || ch == 13)) return i;
            i += 1;
          }
          return i;
        }

        // Pass 1: Pasangkan semua delimiter (), [], {} dengan mengabaikan komentar & string literal,
        // sekaligus tandai indeks bersih kode untuk inspeksi badan metode tanpa komentar/string.
        final matchingClose = <int, int>{};
        final openStack = <int>[];
        final sanitizedChars = List<int>.generate(
          src.length,
          (idx) => src.codeUnitAt(idx) == 10 ? 10 : 32,
          growable: false,
        );
        {
          var p = 0;
          while (p < src.length) {
            final c = src.codeUnitAt(p);
            if (c == 47 && p + 1 < src.length) {
              final next = src.codeUnitAt(p + 1);
              if (next == 47) {
                while (p < src.length && src.codeUnitAt(p) != 10) {
                  p++;
                }
                continue;
              }
              if (next == 42) {
                p += 2;
                var bDepth = 1;
                while (p < src.length && bDepth > 0) {
                  if (src.codeUnitAt(p) == 47 &&
                      p + 1 < src.length &&
                      src.codeUnitAt(p + 1) == 42) {
                    bDepth++;
                    p += 2;
                  } else if (src.codeUnitAt(p) == 42 &&
                      p + 1 < src.length &&
                      src.codeUnitAt(p + 1) == 47) {
                    bDepth--;
                    p += 2;
                  } else {
                    p++;
                  }
                }
                continue;
              }
            }
            if (c == 39 ||
                c == 34 ||
                (c == 114 &&
                    p + 1 < src.length &&
                    (src.codeUnitAt(p + 1) == 39 ||
                        src.codeUnitAt(p + 1) == 34))) {
              p = skipString(p);
              continue;
            }
            sanitizedChars[p] = c;
            if (c == 40 || c == 91 || c == 123) {
              openStack.add(p);
            } else if (c == 41 || c == 93 || c == 125) {
              if (openStack.isNotEmpty) {
                final openIdx = openStack.removeLast();
                matchingClose[openIdx] = p;
              }
            }
            p++;
          }
        }
        final sanitizedSrc = String.fromCharCodes(sanitizedChars);

        // Pass 2: Telusuri ancestor struktural nyata (paren-balanced) & scope metode enclosing
        final activeCallAncestors = <({
          String name,
          int openIdx,
          int closeIdx,
          bool isFocusableOrButtonSemantics,
          bool isNonTapAltSemantics,
        })>[];
        final activeBraces = <({int openIdx, int closeIdx, bool isClassBrace})>[];

        var i = 0;
        var line = 1;
        int? lastNonWsChar;
        var pendingClassDecl = false;

        void advanceTo(int targetIdx) {
          while (i < targetIdx && i < src.length) {
            if (src.codeUnitAt(i) == 10) line++;
            i++;
          }
        }

        void pruneClosed(int idx) {
          while (activeCallAncestors.isNotEmpty &&
              idx >= activeCallAncestors.last.closeIdx) {
            activeCallAncestors.removeLast();
          }
          while (activeBraces.isNotEmpty && idx >= activeBraces.last.closeIdx) {
            activeBraces.removeLast();
          }
        }

        String extractTopLevelHeader(int openParenIdx, int closeParenIdx) {
          final sb = StringBuffer();
          var d = 0;
          for (var p = openParenIdx; p <= closeParenIdx; p++) {
            final ch = sanitizedSrc.codeUnitAt(p);
            if (ch == 40 || ch == 91 || ch == 123) {
              d++;
            } else if (ch == 41 || ch == 93 || ch == 125) {
              d--;
            }
            if (d == 1) {
              sb.writeCharCode(ch);
            }
          }
          return sb.toString();
        }

        // Map nama metode privat (`_buildFoo`) -> body slice tersanitasi di file yang sama,
        // dipakai untuk melacak 1-hop helper pembuat alternatif Semantics/button (mis. _buildVideoMiniCard).
        final methodBodiesByName = <String, String>{};
        final methodDeclRegex = RegExp(
          r'^[ \t]*(?:[A-Za-z0-9_<>?,]+[ \t]+)+(_[A-Za-z0-9_]+)[ \t]*\([^){};\r\n]*\)[ \t]*(?:async[ \t]*)?\{',
          multiLine: true,
        );
        for (final m in methodDeclRegex.allMatches(sanitizedSrc)) {
          final braceOpen = m.end - 1;
          final braceClose = matchingClose[braceOpen];
          if (braceClose != null) {
            methodBodiesByName[m.group(1)!] = sanitizedSrc.substring(
              braceOpen,
              braceClose + 1,
            );
          }
        }

        final pendingGdByVar = <String, ({
          int line,
          int openIdx,
          int closeIdx,
          String header,
          String file,
          bool hasInteractiveAncestor,
          bool hasNonTapAltSemantics,
          int braceScopeOpen,
          int braceScopeClose,
        })>{};
        final resolvedHits = <({int line, String category, String file})>[];
        String? recentAssignedVar;
        var recentVarBraceOpen = -1;

        String classifyGd({
          required String gdHeader,
          required int openIdx,
          required int closeIdx,
          required bool hasInteractiveAncestor,
          required bool hasNonTapAltSemantics,
          required int braceOpen,
          required int braceClose,
        }) {
          final isSpecializedNonTap = RegExp(
            r'\b(onPan\w*|onHorizontalDrag\w*|onVerticalDrag\w*|onScale\w*|onTapUp|onLongPressStart|onDoubleTap)\s*:',
          ).hasMatch(gdHeader);
          final hasPrimaryTapOrLongPress = RegExp(
            r'\b(onTap|onLongPress)\s*:',
          ).hasMatch(gdHeader);

          if (hasInteractiveAncestor &&
              (!isSpecializedNonTap || hasPrimaryTapOrLongPress)) {
            return catFocus;
          }
          if (isSpecializedNonTap) {
            var hasNonTapAlternative = hasNonTapAltSemantics;
            if (!hasNonTapAlternative) {
              var scopeStart = 0;
              var scopeEnd = src.length;
              if (braceOpen != -1 && braceClose != -1) {
                scopeStart = braceOpen;
                scopeEnd = braceClose + 1;
              } else {
                final prevSemi = sanitizedSrc.lastIndexOf(';', openIdx);
                if (prevSemi != -1) scopeStart = prevSemi + 1;
                final nextSemi = sanitizedSrc.indexOf(';', closeIdx);
                if (nextSemi != -1) scopeEnd = nextSemi + 1;
              }
              // Ambil badan metode enclosing termasuk anak GestureDetector (bukan properti gdHeader sendiri),
              // plus 1-hop helper privat (`_build...`) yang dipanggil di dalamnya.
              final rawScope = sanitizedSrc.substring(scopeStart, scopeEnd);
              final helperCalls = RegExp(r'\b(_[A-Za-z0-9_]+)\s*\(')
                  .allMatches(rawScope)
                  .map((m) => methodBodiesByName[m.group(1)!] ?? '')
                  .join('\n');
              final searchSpace = '$rawScope\n$helperCalls';
              hasNonTapAlternative = RegExp(
                    r'\b(IconButton|TextButton|ElevatedButton|FilledButton|OutlinedButton|MekaarFocusable|MekaarFrostedActionButton|FloatingActionButton|CustomSemanticsAction)\b',
                  ).hasMatch(searchSpace) ||
                  RegExp(
                    r'\bInkWell\s*\([^)]*onTap\s*:',
                  ).hasMatch(searchSpace) ||
                  RegExp(
                    r'\bSemantics\s*\([^)]*(onTap|onIncrease|onDecrease|customSemanticsActions)\s*:',
                  ).hasMatch(searchSpace);
            }
            return hasNonTapAlternative ? catNonTap : 'MISSING_ALTERNATIVE';
          }
          return 'UNCLASSIFIED';
        }

        while (i < src.length) {
          pruneClosed(i);
          final c = src.codeUnitAt(i);
          if (c <= 32) {
            advanceTo(i + 1);
            continue;
          }
          if (c == 47 && i + 1 < src.length) {
            final next = src.codeUnitAt(i + 1);
            if (next == 47) {
              while (i < src.length && src.codeUnitAt(i) != 10) {
                advanceTo(i + 1);
              }
              continue;
            }
            if (next == 42) {
              advanceTo(i + 2);
              var depth = 1;
              while (i < src.length && depth > 0) {
                if (src.codeUnitAt(i) == 47 &&
                    i + 1 < src.length &&
                    src.codeUnitAt(i + 1) == 42) {
                  depth++;
                  advanceTo(i + 2);
                } else if (src.codeUnitAt(i) == 42 &&
                    i + 1 < src.length &&
                    src.codeUnitAt(i + 1) == 47) {
                  depth--;
                  advanceTo(i + 2);
                } else {
                  advanceTo(i + 1);
                }
              }
              continue;
            }
          }
          if (c == 39 ||
              c == 34 ||
              (c == 114 &&
                  i + 1 < src.length &&
                  (src.codeUnitAt(i + 1) == 39 ||
                      src.codeUnitAt(i + 1) == 34))) {
            advanceTo(skipString(i));
            lastNonWsChar = 34;
            continue;
          }
          if (c == 123) {
            final closeIdx = matchingClose[i] ?? (src.length - 1);
            activeBraces.add((
              openIdx: i,
              closeIdx: closeIdx,
              isClassBrace: pendingClassDecl,
            ));
            pendingClassDecl = false;
            lastNonWsChar = c;
            advanceTo(i + 1);
            continue;
          }
          if (isIdentStart(c)) {
            final start = i;
            final startLine = line;
            while (i < src.length && isIdentPart(src.codeUnitAt(i))) {
              advanceTo(i + 1);
            }
            final ident = src.substring(start, i);
            if (ident == 'class' || ident == 'mixin' || ident == 'extension') {
              pendingClassDecl = true;
            }

            var j = i;
            while (j < src.length && src.codeUnitAt(j) <= 32) {
              j++;
            }
            // Catat pola `final <var> = GestureDetector(...)` di blok metode aktif (bukan `==` / `=>`).
            if (j < src.length &&
                src.codeUnitAt(j) == 61 &&
                (j + 1 >= src.length ||
                    (src.codeUnitAt(j + 1) != 61 &&
                        src.codeUnitAt(j + 1) != 62))) {
              final curBrace = activeBraces.isNotEmpty
                  ? activeBraces.last.openIdx
                  : -1;
              recentAssignedVar = ident;
              recentVarBraceOpen = curBrace;
            } else if (ident != 'GestureDetector') {
              recentAssignedVar = null;
            }
            if (lastNonWsChar != 46 &&
                j < src.length &&
                src.codeUnitAt(j) == 40) {
              final closeIdx = matchingClose[j] ?? (src.length - 1);
              if (ident == 'MekaarFocusable') {
                final header = extractTopLevelHeader(j, closeIdx);
                final childMatch = RegExp(
                  r'\bchild\s*:\s*([A-Za-z_]\w*)\b',
                ).firstMatch(header);
                if (childMatch != null) {
                  final bound = pendingGdByVar.remove(childMatch.group(1)!);
                  if (bound != null &&
                      (activeBraces.isEmpty ||
                          activeBraces.last.openIdx == bound.braceScopeOpen)) {
                    resolvedHits.add((
                      line: bound.line,
                      category: classifyGd(
                        gdHeader: bound.header,
                        openIdx: bound.openIdx,
                        closeIdx: bound.closeIdx,
                        hasInteractiveAncestor: true,
                        hasNonTapAltSemantics: bound.hasNonTapAltSemantics,
                        braceOpen: bound.braceScopeOpen,
                        braceClose: bound.braceScopeClose,
                      ),
                      file: bound.file,
                    ));
                  }
                }
                activeCallAncestors.add((
                  name: ident,
                  openIdx: j,
                  closeIdx: closeIdx,
                  isFocusableOrButtonSemantics: true,
                  isNonTapAltSemantics: false,
                ));
              } else if (ident == 'Semantics') {
                final header = extractTopLevelHeader(j, closeIdx);
                final hasBtn = RegExp(r'\bbutton:\s*(?!false)').hasMatch(header);
                final hasOnTap = RegExp(r'\bonTap\s*:').hasMatch(header);
                final hasSliderAlt = RegExp(r'\bon(Increase|Decrease)\s*:').hasMatch(header);
                final hasCustomAlt = RegExp(r'\bcustomSemanticsActions\s*:').hasMatch(header);
                activeCallAncestors.add((
                  name: ident,
                  openIdx: j,
                  closeIdx: closeIdx,
                  isFocusableOrButtonSemantics: hasBtn && hasOnTap,
                  isNonTapAltSemantics: (hasBtn && hasOnTap) || hasSliderAlt || hasCustomAlt,
                ));
              } else if (ident == 'GestureDetector') {
                final gdHeader = extractTopLevelHeader(j, closeIdx);
                final hasInteractiveAncestor = activeCallAncestors.any(
                  (a) => a.isFocusableOrButtonSemantics,
                );
                final hasNonTapAltSem = activeCallAncestors.any(
                  (a) => a.isNonTapAltSemantics,
                );
                final methodBrace = activeBraces.firstWhere(
                  (b) => !b.isClassBrace,
                  orElse: () => (openIdx: -1, closeIdx: -1, isClassBrace: false),
                );
                final curBraceOpen = activeBraces.isNotEmpty
                    ? activeBraces.last.openIdx
                    : -1;
                if (lastNonWsChar == 61 &&
                    recentAssignedVar != null &&
                    recentVarBraceOpen == curBraceOpen) {
                  final varName = recentAssignedVar;
                  recentAssignedVar = null;
                  pendingGdByVar[varName] = (
                    line: startLine,
                    openIdx: j,
                    closeIdx: closeIdx,
                    header: gdHeader,
                    file: path,
                    hasInteractiveAncestor: hasInteractiveAncestor,
                    hasNonTapAltSemantics: hasNonTapAltSem,
                    braceScopeOpen: methodBrace.openIdx,
                    braceScopeClose: methodBrace.closeIdx,
                  );
                } else {
                  recentAssignedVar = null;
                  resolvedHits.add((
                    line: startLine,
                    category: classifyGd(
                      gdHeader: gdHeader,
                      openIdx: j,
                      closeIdx: closeIdx,
                      hasInteractiveAncestor: hasInteractiveAncestor,
                      hasNonTapAltSemantics: hasNonTapAltSem,
                      braceOpen: methodBrace.openIdx,
                      braceClose: methodBrace.closeIdx,
                    ),
                    file: path,
                  ));
                }
              } else {
                recentAssignedVar = null;
              }
            } else if (j >= src.length || src.codeUnitAt(j) != 61) {
              // Identifier lain bukan assignment: reset recentAssignedVar jika ada operator lain
              if (j < src.length && src.codeUnitAt(j) != 59) {
                // Keep only until GestureDetector or semicolon
              }
            }
            lastNonWsChar = src.codeUnitAt(i - 1);
            continue;
          }
          if (c == 59) {
            pendingClassDecl = false;
            recentAssignedVar = null;
          }
          lastNonWsChar = c;
          advanceTo(i + 1);
        }
        // Selesaikan variable GestureDetector yang tidak diteruskan ke MekaarFocusable(child: var).
        for (final unbound in pendingGdByVar.values) {
          resolvedHits.add((
            line: unbound.line,
            category: classifyGd(
              gdHeader: unbound.header,
              openIdx: unbound.openIdx,
              closeIdx: unbound.closeIdx,
              hasInteractiveAncestor: unbound.hasInteractiveAncestor,
              hasNonTapAltSemantics: unbound.hasNonTapAltSemantics,
              braceOpen: unbound.braceScopeOpen,
              braceClose: unbound.braceScopeClose,
            ),
            file: unbound.file,
          ));
        }
        resolvedHits.sort((a, b) => a.line.compareTo(b.line));
        return resolvedHits;
      }

      List<String> verifyAuditAgainstSources(
        Map<String, String> sourceFiles,
        String docContent,
      ) {
        final errors = <String>[];
        final actualSet = <String>{};
        for (final entry in sourceFiles.entries) {
          for (final hit in scanGestureDetectorsInSource(entry.value, entry.key)) {
            if (hit.category == 'UNCLASSIFIED') {
              errors.add('GestureDetector tanpa ancestor MekaarFocusable/Semantics(button,onTap): ${hit.file}:${hit.line}');
            } else if (hit.category == 'MISSING_ALTERNATIVE') {
              errors.add('GestureDetector Non-Tap tanpa alternatif tombol/semantik: ${hit.file}:${hit.line}');
            }
            actualSet.add('${hit.file}:${hit.line}|${hit.category}');
          }
        }

        // Parse ringkasan dokumen
        final totalMatch = RegExp(r'seluruh\s+\*\*(\d+)\*\*\s+kemunculan').firstMatch(docContent);
        final focusMatch = RegExp(r'\|\s*\*\*Fokusabel Interaktif\*\*\s*\|\s*(\d+)\s*\|').firstMatch(docContent);
        final nonTapMatch = RegExp(r'\|\s*\*\*Gestur Khusus Non-Tap \+ Alternatif\*\*\s*\|\s*(\d+)\s*\|').firstMatch(docContent);

        if (totalMatch == null || focusMatch == null || nonTapMatch == null) {
          errors.add('Ringkasan kategori dokumen tidak lengkap');
        }

        final docSet = <String>{};
        final docByFile = <String, List<String>>{};
        final actualByFile = <String, List<String>>{};
        for (final entry in sourceFiles.entries) {
          for (final hit in scanGestureDetectorsInSource(entry.value, entry.key)) {
            actualByFile.putIfAbsent(hit.file, () => []).add('${hit.line}|${hit.category}');
          }
        }
        var docFocusCount = 0;
        var docNonTapCount = 0;
        final rowRegex = RegExp(
          r'^\|\s*`(lib/[^`]+)`\s*\|\s*(\d+)\s*\|\s*[^|]+\|\s*(Fokusabel Interaktif|Gestur Khusus Non-Tap \+ Alternatif)\s*\|',
        );
        for (final rawLine in docContent.split('\n')) {
          final m = rowRegex.firstMatch(rawLine);
          if (m != null) {
            final file = m.group(1)!;
            final ln = int.parse(m.group(2)!);
            final cat = m.group(3)!;
            if (cat == catFocus) docFocusCount++;
            if (cat == catNonTap) docNonTapCount++;
            docSet.add('$file:$ln|$cat');
            docByFile.putIfAbsent(file, () => []).add('$ln|$cat');
          }
        }

        for (final file in {...actualByFile.keys, ...docByFile.keys}) {
          final actualRows = actualByFile[file] ?? const <String>[];
          final docRows = docByFile[file] ?? const <String>[];
          if (actualRows.length == docRows.length) {
            for (var idx = 0; idx < actualRows.length; idx++) {
              if (actualRows[idx] != docRows[idx]) {
                errors.add(
                  'Urutan/identitas baris $file index $idx tidak cocok: kode=${actualRows[idx]} vs doc=${docRows[idx]}',
                );
                break;
              }
            }
          }
        }

        if (totalMatch != null && focusMatch != null && nonTapMatch != null) {
          final declaredTotal = int.parse(totalMatch.group(1)!);
          final declaredFocus = int.parse(focusMatch.group(1)!);
          final declaredNonTap = int.parse(nonTapMatch.group(1)!);
          if (declaredFocus != docFocusCount) {
            errors.add('Ringkasan Fokusabel=$declaredFocus != baris=$docFocusCount');
          }
          if (declaredNonTap != docNonTapCount) {
            errors.add('Ringkasan NonTap=$declaredNonTap != baris=$docNonTapCount');
          }
          if (declaredTotal != docFocusCount + docNonTapCount) {
            errors.add('Total=$declaredTotal != jumlah kategori=${docFocusCount + docNonTapCount}');
          }
        }

        final missingInDoc = actualSet.difference(docSet);
        final extraInDoc = docSet.difference(actualSet);
        for (final m in missingInDoc) {
          errors.add('Hilang/tidak cocok di dokumen: $m');
        }
        for (final e in extraInDoc) {
          errors.add('Baris berlebih/salah di dokumen: $e');
        }
        return errors;
      }

      // 1. Verifikasi repo nyata lib/ vs docs/GESTURE_DETECTOR_ACCESSIBILITY_AUDIT.md
      final repoSources = <String, String>{};
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        repoSources[entity.path.replaceAll('\\', '/')] = entity.readAsStringSync();
      }
      final docText = File('docs/GESTURE_DETECTOR_ACCESSIBILITY_AUDIT.md').readAsStringSync();
      expect(verifyAuditAgainstSources(repoSources, docText), isEmpty);

      // 2. Uji 3 counter-example wajib-gagal
      final padLines = List.filled(20, '// separator').join('\n');
      final baseSrc = '''
Widget buildA() => MekaarFocusable(child: GestureDetector(onTap: () {}));
$padLines
Widget buildB() => Semantics(button: true, onTap: () {}, child: GestureDetector(onPanUpdate: (_) {}));
''';
      const validDoc = '''
Dokumen ini mencatat seluruh **2** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 1 |
| **Gestur Khusus Non-Tap + Alternatif** | 1 |
| `lib/sample.dart` | 1 | Aksi A | Fokusabel Interaktif | OK |
| `lib/sample.dart` | 22 | Aksi B | Gestur Khusus Non-Tap + Alternatif | OK |
''';
      expect(verifyAuditAgainstSources({'lib/sample.dart': baseSrc}, validDoc), isEmpty);

      // Counter-example 1: Tukar dua nomor baris dalam berkas sama -> GAGAL
      final swappedDoc = validDoc
          .replaceFirst('| `lib/sample.dart` | 1 |', '| `lib/sample.dart` | 22 |')
          .replaceFirst('| `lib/sample.dart` | 22 | Aksi B', '| `lib/sample.dart` | 1 | Aksi B');
      expect(
        verifyAuditAgainstSources({'lib/sample.dart': baseSrc}, swappedDoc),
        isNotEmpty,
      );

      // Counter-example 2: Ubah kategori satu baris -> GAGAL
      final wrongCatDoc = validDoc
          .replaceFirst('| 1 | Aksi A | Fokusabel Interaktif |', '| 1 | Aksi A | Gestur Khusus Non-Tap + Alternatif |')
          .replaceFirst('| **Fokusabel Interaktif** | 1 |', '| **Fokusabel Interaktif** | 0 |')
          .replaceFirst('| **Gestur Khusus Non-Tap + Alternatif** | 1 |', '| **Gestur Khusus Non-Tap + Alternatif** | 2 |');
      expect(
        verifyAuditAgainstSources({'lib/sample.dart': baseSrc}, wrongCatDoc),
        isNotEmpty,
      );

      // Counter-example 3: Sisipkan GestureDetector( baru tanpa baris di dokumen -> GAGAL
      final extraSrc = '''
$baseSrc
Widget buildC() => MekaarFocusable(child: GestureDetector(onTap: () {}));
''';
      expect(
        verifyAuditAgainstSources({'lib/sample.dart': extraSrc}, validDoc),
        isNotEmpty,
      );

      // Counter-example 4: dua baris dokumen dalam satu berkas yang sama dengan kategori sama
      // tetapi nomor baris tertukar terhadap kode sumber contoh in-memory -> GAGAL
      final sameCatSrc = '''
Widget buildFirst() => MekaarFocusable(child: GestureDetector(onTap: () {}));
$padLines
Widget buildSecond() => MekaarFocusable(child: GestureDetector(onLongPress: () {}));
''';
      const sameCatValidDoc = '''
Dokumen ini mencatat seluruh **2** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 2 |
| **Gestur Khusus Non-Tap + Alternatif** | 0 |
| `lib/sample_same_cat.dart` | 1 | Aksi Satu | Fokusabel Interaktif | OK |
| `lib/sample_same_cat.dart` | 22 | Aksi Dua | Fokusabel Interaktif | OK |
''';
      expect(
        verifyAuditAgainstSources(
          {'lib/sample_same_cat.dart': sameCatSrc},
          sameCatValidDoc,
        ),
        isEmpty,
      );

      final sameCatSwappedDoc = sameCatValidDoc
          .replaceFirst('| `lib/sample_same_cat.dart` | 1 |', '| `lib/sample_same_cat.dart` | 22 |')
          .replaceFirst('| `lib/sample_same_cat.dart` | 22 | Aksi Dua', '| `lib/sample_same_cat.dart` | 1 | Aksi Dua');
      final sameCatErrors = verifyAuditAgainstSources(
        {'lib/sample_same_cat.dart': sameCatSrc},
        sameCatSwappedDoc,
      );
      expect(
        sameCatErrors,
        isNotEmpty,
        reason:
            'dua baris dokumen dalam satu berkas yang sama dengan kategori sama tetapi nomor baris tertukar terhadap kode sumber contoh in-memory harus menghasilkan error penjaga',
      );

      // Counter-example 5 (B-11): sibling-Focusable berada di sebelahnya (bukan ancestor) -> WAJIB UNCLASSIFIED / GAGAL
      const siblingFocusableSrc = '''
Widget buildSibling() => Row(
  children: [
    MekaarFocusable(onActivate: () {}, child: Text('Sebelah')),
    GestureDetector(onTap: () {}, child: Text('Telanjang')),
  ],
);
''';
      const siblingClaimedDoc = '''
Dokumen ini mencatat seluruh **1** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 1 |
| **Gestur Khusus Non-Tap + Alternatif** | 0 |
| `lib/sibling.dart` | 4 | Tap telanjang | Fokusabel Interaktif | Palsu |
''';
      expect(
        verifyAuditAgainstSources({'lib/sibling.dart': siblingFocusableSrc}, siblingClaimedDoc),
        contains(contains('UNCLASSIFIED')),
      );

      // Counter-example 6 (B-11): pan+Focusable-tetangga -> TIDAK boleh diklaim Fokusabel Interaktif
      const panNeighborSrc = '''
Widget buildPanNeighbor() => Column(
  children: [
    MekaarFocusable(onActivate: () {}, child: Text('Tombol')),
    GestureDetector(onPanUpdate: (_) {}, child: SizedBox()),
  ],
);
''';
      const panClaimedFocusDoc = '''
Dokumen ini mencatat seluruh **1** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 1 |
| **Gestur Khusus Non-Tap + Alternatif** | 0 |
| `lib/pan_neighbor.dart` | 4 | Pan saja | Fokusabel Interaktif | Salah |
''';
      expect(
        verifyAuditAgainstSources({'lib/pan_neighbor.dart': panNeighborSrc}, panClaimedFocusDoc),
        isNotEmpty,
      );

      // Valid case (B-11): Semantics(button: true, onTap: ...) murni tanpa MekaarFocusable SAH menjadi Fokusabel Interaktif (bukan UNCLASSIFIED)
      const pureSemanticsSrc = '''
Widget buildPureSemantics() => Semantics(
  button: true,
  label: 'Aksi murni',
  onTap: () {},
  child: GestureDetector(onTap: () {}, child: Text('OK')),
);
''';
      const pureSemanticsDoc = '''
Dokumen ini mencatat seluruh **1** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 1 |
| **Gestur Khusus Non-Tap + Alternatif** | 0 |
| `lib/pure_sem.dart` | 5 | Aksi murni | Fokusabel Interaktif | Semantics |
''';
      expect(
        verifyAuditAgainstSources({'lib/pure_sem.dart': pureSemanticsSrc}, pureSemanticsDoc),
        isEmpty,
      );

      // Counter-example 7 (B-11): Gestur Non-Tap tanpa alternatif tombol/semantik -> WAJIB GAGAL
      const missingAltSrc = '''
Widget buildBarePan() => GestureDetector(
  onHorizontalDragEnd: (_) {},
  child: const Text('Geser tanpa alternatif'),
);
''';
      const missingAltDoc = '''
Dokumen ini mencatat seluruh **1** kemunculan `GestureDetector(`
| **Fokusabel Interaktif** | 0 |
| **Gestur Khusus Non-Tap + Alternatif** | 1 |
| `lib/bare_pan.dart` | 1 | Geser tanpa alternatif | Gestur Khusus Non-Tap + Alternatif | Tidak ada |
''';
      expect(
        verifyAuditAgainstSources({'lib/bare_pan.dart': missingAltSrc}, missingAltDoc),
        contains(contains('tanpa alternatif')),
      );
    });
  });

  group('T-P5-4 — Kejujuran Guardrail Leksikal IconButton Tooltip', () {
    test('Seluruh repo lib/ lolos scanner leksikal tanpa IconButton tanpa tooltip', () {
      expect(wave4b2.findIconButtonsWithoutTooltipInRepo(), isEmpty);
    });

    test('Counter-example: komentar & string literal "tooltip:" tidak boleh mengecoh scanner (WAJIB GAGAL)', () {
      const bogusLineCommentAndString = '''
Widget build(BuildContext context) {
  return IconButton(
    // tooltip: 'Komentar palsu'
    icon: const Icon(Icons.add),
    onPressed: () => debugPrint('tooltip: string palsu'),
  );
}
''';
      expect(
        wave4b2.findIconButtonsWithoutTooltipInSource(bogusLineCommentAndString),
        equals(['<memory>:2']),
      );

      const bogusBlockCommentAndMultiline = """
Widget build(BuildContext context) {
  const hint = '''tooltip: multiline palsu''';
  const rawHint = r"tooltip: raw string palsu";
  return IconButton.outlined(
    /* /* nested comment tooltip: 'palsu' */ tooltip: 'luar' */
    icon: Icon(Icons.close, semanticLabel: '\${hint + rawHint}'),
    onPressed: () {},
  );
}
""";
      expect(
        wave4b2.findIconButtonsWithoutTooltipInSource(bogusBlockCommentAndMultiline),
        equals(['<memory>:4']),
      );

      const nestedChildTooltipOnly = '''
Widget build(BuildContext context) {
  return IconButton(
    icon: Tooltip(message: 'Anak saja', child: Icon(Icons.info)),
    onPressed: () {},
  );
}
''';
      expect(
        wave4b2.findIconButtonsWithoutTooltipInSource(nestedChildTooltipOnly),
        equals(['<memory>:2']),
      );
    });

    test('Valid case: tanda ) di dalam string/komentar sebelum tooltip asli tetap LOLOS, dan styleFrom diabaikan', () {
      const validWithParenInString = '''
Widget build(BuildContext context) {
  return Column(
    children: [
      IconButton(
        onPressed: () => debugPrint('close ) safely /* ) */'),
        style: IconButton.styleFrom(backgroundColor: Colors.red),
        icon: const Icon(Icons.close /* ) */),
        tooltip: 'Tutup dialog',
      ),
      IconButton.filledTonal(
        icon: const Icon(Icons.check),
        onPressed: () {},
        tooltip: 'Simpan',
      ),
    ],
  );
}
''';
      expect(
        wave4b2.findIconButtonsWithoutTooltipInSource(validWithParenInString),
        isEmpty,
      );
    });
  });
}
