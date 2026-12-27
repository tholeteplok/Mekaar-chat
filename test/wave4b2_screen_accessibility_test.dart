import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_sliding_segment_bar.dart';
import 'package:mekaar_chat/core/widgets/scroll_to_bottom_button.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_list_tile.dart';
import 'package:mekaar_chat/features/settings/widgets/settings_tiles.dart';
import 'package:solar_icons/solar_icons.dart';

class _DartLexScanner {
  final String src;
  int i = 0;

  _DartLexScanner(this.src);

  bool get isEof => i >= src.length;

  static bool isIdentStart(int c) =>
      (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36;

  static bool isIdentPart(int c) => isIdentStart(c) || (c >= 48 && c <= 57);

  bool skipWhitespaceAndComments() {
    var skipped = false;
    while (!isEof) {
      final c = src.codeUnitAt(i);
      if (c <= 32) {
        i++;
        skipped = true;
        continue;
      }
      if (c == 47 && i + 1 < src.length) {
        final next = src.codeUnitAt(i + 1);
        if (next == 47) {
          i += 2;
          while (!isEof && src.codeUnitAt(i) != 10) {
            i++;
          }
          skipped = true;
          continue;
        }
        if (next == 42) {
          i += 2;
          var depth = 1;
          while (!isEof && depth > 0) {
            if (src.codeUnitAt(i) == 47 &&
                i + 1 < src.length &&
                src.codeUnitAt(i + 1) == 42) {
              depth++;
              i += 2;
            } else if (src.codeUnitAt(i) == 42 &&
                i + 1 < src.length &&
                src.codeUnitAt(i + 1) == 47) {
              depth--;
              i += 2;
            } else {
              i++;
            }
          }
          skipped = true;
          continue;
        }
      }
      break;
    }
    return skipped;
  }

  bool trySkipString() {
    if (isEof) return false;
    var isRaw = false;
    var quoteIdx = i;
    final c = src.codeUnitAt(i);
    if (c == 114 &&
        i + 1 < src.length &&
        (src.codeUnitAt(i + 1) == 39 || src.codeUnitAt(i + 1) == 34)) {
      isRaw = true;
      quoteIdx = i + 1;
    }
    final q = src.codeUnitAt(quoteIdx);
    if (q != 39 && q != 34) return false;

    final isTriple = quoteIdx + 2 < src.length &&
        src.codeUnitAt(quoteIdx + 1) == q &&
        src.codeUnitAt(quoteIdx + 2) == q;
    i = quoteIdx + (isTriple ? 3 : 1);

    while (!isEof) {
      final ch = src.codeUnitAt(i);
      if (!isRaw && ch == 92) {
        i += 2;
        continue;
      }
      if (!isRaw && ch == 36 && i + 1 < src.length && src.codeUnitAt(i + 1) == 123) {
        i += 2;
        _skipBracedInterpolation();
        continue;
      }
      if (ch == q) {
        if (isTriple) {
          if (i + 2 < src.length &&
              src.codeUnitAt(i + 1) == q &&
              src.codeUnitAt(i + 2) == q) {
            i += 3;
            return true;
          }
          i++;
          continue;
        } else {
          i++;
          return true;
        }
      }
      if (!isTriple && (ch == 10 || ch == 13)) {
        return true;
      }
      i++;
    }
    return true;
  }

  void _skipBracedInterpolation() {
    var braceDepth = 1;
    while (!isEof && braceDepth > 0) {
      if (skipWhitespaceAndComments()) continue;
      if (trySkipString()) continue;
      final ch = src.codeUnitAt(i);
      if (ch == 123) {
        braceDepth++;
      } else if (ch == 125) {
        braceDepth--;
      }
      i++;
    }
  }
}

/// Memeriksa apakah sumber Dart [src] memiliki konstruktor `IconButton`
/// (`IconButton`, `IconButton.filled`, `IconButton.filledTonal`, `IconButton.outlined`)
/// tanpa argumen bernama `tooltip:` pada kedalaman argumen tingkat pertama.
/// Mengabaikan literal string, interpolasi `${...}`, komentar `//` dan `/* ... */`.
List<String> findIconButtonsWithoutTooltipInSource(
  String src, {
  String path = '<memory>',
}) {
  const widgetConstructors = {'filled', 'filledTonal', 'outlined'};
  final missing = <String>[];
  final scanner = _DartLexScanner(src);
  int? lastNonWsChar;

  while (!scanner.isEof) {
    if (scanner.skipWhitespaceAndComments()) continue;
    if (scanner.trySkipString()) {
      lastNonWsChar = 34;
      continue;
    }

    final c = src.codeUnitAt(scanner.i);
    if (_DartLexScanner.isIdentStart(c)) {
      final identStart = scanner.i;
      scanner.i++;
      while (!scanner.isEof &&
          _DartLexScanner.isIdentPart(src.codeUnitAt(scanner.i))) {
        scanner.i++;
      }
      final ident = src.substring(identStart, scanner.i);
      final identEnd = scanner.i;
      final isMemberAccess = lastNonWsChar == 46;
      lastNonWsChar = src.codeUnitAt(scanner.i - 1);

      if (ident == 'IconButton' && !isMemberAccess) {
        scanner.skipWhitespaceAndComments();
        var isTargetCall = true;
        if (!scanner.isEof && src.codeUnitAt(scanner.i) == 46) {
          scanner.i++;
          scanner.skipWhitespaceAndComments();
          if (!scanner.isEof &&
              _DartLexScanner.isIdentStart(src.codeUnitAt(scanner.i))) {
            final ctorStart = scanner.i;
            scanner.i++;
            while (!scanner.isEof &&
                _DartLexScanner.isIdentPart(src.codeUnitAt(scanner.i))) {
              scanner.i++;
            }
            final ctorName = src.substring(ctorStart, scanner.i);
            isTargetCall = widgetConstructors.contains(ctorName);
          } else {
            isTargetCall = false;
          }
          scanner.skipWhitespaceAndComments();
        }

        if (isTargetCall && !scanner.isEof && src.codeUnitAt(scanner.i) == 40) {
          final openParenIdx = scanner.i;
          scanner.i++;
          var parenDepth = 1;
          var bracketDepth = 0;
          var braceDepth = 0;
          var expectArgName = true;
          var hasTooltip = false;

          while (!scanner.isEof && parenDepth > 0) {
            if (scanner.skipWhitespaceAndComments()) continue;
            if (scanner.trySkipString()) {
              expectArgName = false;
              continue;
            }
            final ch = src.codeUnitAt(scanner.i);
            if (ch == 40) {
              parenDepth++;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 41) {
              parenDepth--;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 91) {
              bracketDepth++;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 93) {
              bracketDepth--;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 123) {
              braceDepth++;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 125) {
              braceDepth--;
              expectArgName = false;
              scanner.i++;
            } else if (ch == 44) {
              if (parenDepth == 1 && bracketDepth == 0 && braceDepth == 0) {
                expectArgName = true;
              }
              scanner.i++;
            } else if (_DartLexScanner.isIdentStart(ch)) {
              final argStart = scanner.i;
              scanner.i++;
              while (!scanner.isEof &&
                  _DartLexScanner.isIdentPart(src.codeUnitAt(scanner.i))) {
                scanner.i++;
              }
              final argIdent = src.substring(argStart, scanner.i);
              if (expectArgName &&
                  parenDepth == 1 &&
                  bracketDepth == 0 &&
                  braceDepth == 0 &&
                  argIdent == 'tooltip') {
                scanner.skipWhitespaceAndComments();
                if (!scanner.isEof &&
                    src.codeUnitAt(scanner.i) == 58 &&
                    !(scanner.i + 1 < src.length &&
                        src.codeUnitAt(scanner.i + 1) == 58)) {
                  hasTooltip = true;
                }
              }
              expectArgName = false;
            } else {
              expectArgName = false;
              scanner.i++;
            }
          }

          if (!hasTooltip) {
            final line = '\n'.allMatches(src.substring(0, identStart)).length + 1;
            missing.add('$path:$line');
          }
          scanner.i = openParenIdx + 1;
          lastNonWsChar = 40;
          continue;
        }
      }

      scanner.i = identEnd;
      continue;
    }

    lastNonWsChar = c;
    scanner.i++;
  }

  return missing;
}

List<String> findIconButtonsWithoutTooltipInRepo() {
  final libDir = Directory('lib');
  final missing = <String>[];

  for (final entity in libDir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final src = entity.readAsStringSync();
    final normalized = entity.path.replaceAll('\\', '/');
    missing.addAll(findIconButtonsWithoutTooltipInSource(src, path: normalized));
  }
  return missing;
}

List<String> _findIconButtonsWithoutTooltip() =>
    findIconButtonsWithoutTooltipInRepo();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  group('Gelombang 4B-2 — AK-03 Guardrail Tooltip & Label Interaktif', () {
    test('0 IconButton tanpa tooltip di seluruh direktori lib/', () {
      final missing = _findIconButtonsWithoutTooltip();
      expect(
        missing,
        isEmpty,
        reason: 'Semua IconButton di lib/ wajib memiliki tooltip:\n${missing.join('\n')}',
      );
    });

    test('Avatar header chat & nama pengirim grup membungkus gestur dengan Semantics button', () {
      final customAppBarSrc = File('lib/core/widgets/custom_app_bar.dart').readAsStringSync();
      expect(customAppBarSrc, contains('button: onAvatarTap != null'));

      final chatBubbleSrc = File('lib/core/widgets/chat_bubble.dart').readAsStringSync();
      expect(chatBubbleSrc, contains("label: 'Lihat profil \${senderName!}'"));
    });
  });

  group('Gelombang 4B-2 — AK-04 & AK-10 Target Sentuh 48dp & Skala Teks', () {
    testWidgets('TextButton tema minimum 48dp & ScrollToBottomButton memiliki hit-area >= 48x48', (
      tester,
    ) async {
      final lightMin = MekaarTheme.lightTheme()
          .textButtonTheme
          .style!
          .minimumSize!
          .resolve(<WidgetState>{});
      final darkMin = MekaarTheme.darkTheme()
          .textButtonTheme
          .style!
          .minimumSize!
          .resolve(<WidgetState>{});
      expect(lightMin!.height, greaterThanOrEqualTo(48));
      expect(darkMin!.height, greaterThanOrEqualTo(48));

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: ScrollToBottomButton(
                visible: true,
                newMessageCount: 3,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final size = tester.getSize(find.byType(ScrollToBottomButton));
      expect(size.width, greaterThanOrEqualTo(48));
      expect(size.height, greaterThanOrEqualTo(48));
    });

    testWidgets('MekaarSlidingSegmentBar aman pada skala teks 1.5x dan menandai selected', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                textScaler: TextScaler.linear(1.5),
              ),
              child: Scaffold(
                body: Center(
                  child: MekaarSlidingSegmentBar(
                    tabs: const ['Semua Kontak', 'Grup Aktif'],
                    selectedIndex: 1,
                    onTabSelected: (_) {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final selectedNode = tester.getSemantics(find.text('Grup Aktif'));
        expect(selectedNode.flagsCollection.isSelected.name, equals('isTrue'));
      } finally {
        handle.dispose();
      }
    });
  });

  group('Gelombang 4B-2 — AK-07, AK-08, AK-09, AK-11, AK-16', () {
    test('AK-07: Meta bubble dinamis >= 4.5:1 & readReceiptColorFor >= 3.0:1 di biru & putih', () {
      final bubbleSrc = File('lib/core/widgets/chat_bubble.dart').readAsStringSync();
      expect(bubbleSrc, contains('MekaarColors.metaInkFor(bg1, bg2)'));
      expect(bubbleSrc, contains('readReceiptColorFor'));

      final checkOnBlue = MekaarColors.readReceiptColorFor(AppColors.blue);
      expect(
        MekaarColors.contrastRatio(checkOnBlue, AppColors.blue),
        greaterThanOrEqualTo(3.0),
      );
      final checkOnWhite = MekaarColors.readReceiptColorFor(Colors.white);
      expect(
        MekaarColors.contrastRatio(checkOnWhite, Colors.white),
        greaterThanOrEqualTo(3.0),
      );
    });

    testWidgets('AK-08: ChatListTile menggabungkan semantics status, unread, & selected', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final room = <String, dynamic>{
          'id': 'room-ak08',
          'name': 'Siti Aminah',
          'avatar': 'S',
          'lastMessage': 'Sampai rumah aman',
          'timestamp': DateTime.parse('2026-12-10T10:00:00Z'),
          'unreadCount': 4,
          'isGuardian': true,
          'isGroup': false,
          'isMuted': true,
          'isPinned': true,
        };

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: ListView(
                  children: [
                    ChatListTile(
                      room: room,
                      isSelectionMode: true,
                      isSelected: true,
                      isPinned: true,
                      onTap: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final tileFinder = find.bySemanticsLabel(
          RegExp(r'Siti Aminah, Guardian, Dibisukan, Disematkan, 4 belum dibaca'),
        );
        expect(tileFinder, findsOneWidget);
        final node = tester.getSemantics(tileFinder);
        expect(node.flagsCollection.isSelected.name, equals('isTrue'));

        final customAppBarSrc =
            File('lib/core/widgets/custom_app_bar.dart').readAsStringSync();
        expect(customAppBarSrc, contains('MekaarColors.successTextOf(context)'));
      } finally {
        handle.dispose();
      }
    });

    testWidgets('AK-09: SettingsSwitchTile mengasosiasikan label ke status toggled', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SettingsSwitchTile(
                icon: SolarIconsOutline.lock,
                title: 'Kunci PIN Otomatis',
                subtitle: 'Kunci saat aplikasi ditutup',
                value: true,
                onChanged: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final switchFinder = find.bySemanticsLabel(
          'Kunci PIN Otomatis, Kunci saat aplikasi ditutup',
        );
        expect(switchFinder, findsOneWidget);
        final node = tester.getSemantics(switchFinder);
        expect(node.flagsCollection.isToggled.name, isNot('none'));
      } finally {
        handle.dispose();
      }
    });

    test('AK-11 & AK-16: Kontrak call_screen, incoming_call, composer reduce-motion, & media semantics', () {
      final callSrc = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callSrc, contains('ExcludeSemantics('));
      expect(callSrc, contains('resolveCallControlsVisibility'));
      expect(callSrc, contains('accessibleNavigation'));
      expect(callSrc, contains('excluding: !controlsVisible'));
      expect(callSrc, contains('formatCallDurationClock'));

      final incomingSrc =
          File('lib/features/chat/screens/incoming_call_screen.dart').readAsStringSync();
      expect(incomingSrc, contains('MekaarColors.textOnTeal'));

      final composerSrc =
          File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      expect(composerSrc, contains('MediaQuery.disableAnimationsOf(context)'));

      final imageBubbleSrc =
          File('lib/core/widgets/bubbles/image_bubble.dart').readAsStringSync();
      expect(imageBubbleSrc, contains('image: true'));

      final voiceBubbleSrc =
          File('lib/core/widgets/bubbles/voice_bubble_player.dart').readAsStringSync();
      expect(voiceBubbleSrc, contains('slider: true'));
      expect(voiceBubbleSrc, contains('minHeight: 48'));
    });
  });
}
