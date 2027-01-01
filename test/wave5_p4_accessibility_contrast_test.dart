import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_nav.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/core/widgets/mekaar_snackbar.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:mekaar_chat/features/guardian/widgets/guardian_sos_alert_banner.dart';
import 'package:mekaar_chat/features/settings/screens/chat_theme_settings_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/widgets/emergency_active_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';

class _FakeAuthRepo extends Fake implements AuthRepository {
  @override
  Future<String> getUnlockMode() async => 'master';
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepo()) {
    state = AuthState(unlockMode: AuthUnlockMode.master);
  }
}

class _FakeSOSRepo extends Fake implements SOSRepository {
  final SOSSession? session;
  _FakeSOSRepo([this.session]);

  @override
  Future<SOSSession?> getActiveSOS() => Completer<SOSSession?>().future;
}

class _FakeSOSNotifier extends SOSNotifier {
  _FakeSOSNotifier(SOSState initial) : super(_FakeSOSRepo(initial.activeSession)) {
    state = initial;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  group('T-P4-1 — Banner Darurat SOS Kontras WCAG AA & Target Sentuh', () {
    testWidgets('GuardianSOSAlertBanner merender subteks putih >= 4.5:1 di atas sosDeep', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeGuardedSessionsProvider.overrideWith(
              (ref) async => [
                {
                  'id': 'sos-sess-1',
                  'user_id': 'victim-1',
                  'user_name': 'Rani',
                  'message': 'Butuh pertolongan darurat sekarang',
                },
              ],
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const Scaffold(
              body: GuardianSOSAlertBanner(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final banner = tester.widget<MekaarBanner>(find.byType(MekaarBanner));
      expect(banner.isSolid, isTrue);
      expect(banner.color, equals(MekaarColors.sosDeep));

      final subText = tester.widget<Text>(
        find.textContaining('Butuh pertolongan darurat sekarang'),
      );
      final ink = subText.style?.color;
      expect(ink, equals(Colors.white));
      final ratio = MekaarColors.contrastRatio(ink!, MekaarColors.sosDeep);
      expect(ratio, greaterThanOrEqualTo(4.5));
    });

    testWidgets('EmergencyActiveBanner memakai sosDeep solid, subteks putih >= 4.5:1, dan tombol >= 48x48dp', (
      tester,
    ) async {
      final session = SOSSession(
        id: 'sos-active-1',
        userId: 'user-1',
        status: 'active',
        startedAt: DateTime.parse('2026-12-11T02:00:00Z'),
        createdAt: DateTime.parse('2026-12-11T02:00:00Z'),
        gpsEnabled: true,
        micEnabled: true,
        videoEnabled: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((ref) => _FakeAuthNotifier()),
            sosProvider.overrideWith(
              (ref) => _FakeSOSNotifier(
                SOSState(
                  status: SOSStatus.active,
                  activeSession: session,
                  isGpsStreaming: true,
                  isAudioStreaming: true,
                  elapsedSeconds: 15,
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const Scaffold(
              body: EmergencyActiveBanner(),
            ),
          ),
        ),
      );
      await tester.pump();

      final banner = tester.widget<MekaarBanner>(find.byType(MekaarBanner));
      expect(banner.isSolid, isTrue);
      expect(banner.color, equals(MekaarColors.sosDeep));

      final subTextFinder = find.textContaining('GPS Aktif');
      expect(subTextFinder, findsOneWidget);
      final subText = tester.widget<Text>(subTextFinder);
      expect(subText.style?.color, equals(Colors.white));
      expect(
        MekaarColors.contrastRatio(subText.style!.color!, MekaarColors.sosDeep),
        greaterThanOrEqualTo(4.5),
      );

      final bukaText = tester.widget<Text>(find.text('Buka'));
      final bukaSurface = MekaarColors.compositeOver(
        Colors.black.withValues(alpha: 0.22),
        MekaarColors.sosDeep,
      );
      expect(
        MekaarColors.contrastRatio(bukaText.style!.color!, bukaSurface),
        greaterThanOrEqualTo(4.5),
      );

      final akhiriText = tester.widget<Text>(find.text('Akhiri'));
      expect(
        MekaarColors.contrastRatio(akhiriText.style!.color!, Colors.white),
        greaterThanOrEqualTo(4.5),
      );

      final bukaSize = tester.getSize(
        find.ancestor(of: find.text('Buka'), matching: find.byType(InkWell)).first,
      );
      expect(bukaSize.width, greaterThanOrEqualTo(48.0));
      expect(bukaSize.height, greaterThanOrEqualTo(48.0));

      final akhiriSize = tester.getSize(
        find.ancestor(of: find.text('Akhiri'), matching: find.byType(InkWell)).first,
      );
      expect(akhiriSize.width, greaterThanOrEqualTo(48.0));
      expect(akhiriSize.height, greaterThanOrEqualTo(48.0));

      final semanticsHandle = tester.ensureSemantics();
      try {
        await tester.pump();
        expect(
          find.bySemanticsLabel(RegExp('Buka layar darurat SOS')),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel(RegExp('Akhiri mode darurat SOS')),
          findsOneWidget,
        );
      } finally {
        semanticsHandle.dispose();
      }
    });
  });

  group('T-P4-2 — Kontras Metadata, Tanda Baca, Header Tema & Bubble Sekunder', () {
    testWidgets('Matriks penuh ChatThemePreset x terang/gelap x isMe memenuhi WCAG AA numerik', (
      tester,
    ) async {
      final failures = <String>[];

      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('p4_matrix_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final canvasBg = MekaarColors.backgroundOf(context);
                for (final preset in ChatThemePreset.values) {
                  final pref = ChatThemePreference(preset: preset);

                  // Header frosted theme spec check (light + dark)
                  final roomSpec = ChatPresetResolver.getRoomThemeSpec(pref, context);
                  final headerSurface = ChatPresetResolver.effectiveFrostedHeaderSurface(
                    roomSpec,
                    isDark: isDark,
                  );

                  final textRatio = MekaarColors.contrastRatioComposited(
                    roomSpec.textColor,
                    headerSurface,
                  );
                  if (textRatio < 4.5) {
                    failures.add(
                      'Header text $preset (${isDark ? 'dark' : 'light'}): ${textRatio.toStringAsFixed(2)}:1 < 4.5',
                    );
                  }

                  final subRatio = MekaarColors.contrastRatioComposited(
                    roomSpec.subtitleColor,
                    headerSurface,
                  );
                  if (subRatio < 4.5) {
                    failures.add(
                      'Header subtitle $preset (${isDark ? 'dark' : 'light'}): ${subRatio.toStringAsFixed(2)}:1 < 4.5',
                    );
                  }

                  final iconRatio = MekaarColors.contrastRatioComposited(
                    roomSpec.iconColor,
                    headerSurface,
                  );
                  if (iconRatio < 4.5) {
                    failures.add(
                      'Header icon $preset (${isDark ? 'dark' : 'light'}): ${iconRatio.toStringAsFixed(2)}:1 < 4.5',
                    );
                  }

                  // Bubble meta & read receipt checks across bg1, midpoint, bg2
                  for (final isMe in [true, false]) {
                    final spec = ChatPresetResolver.getBubbleSpec(pref, context, isMe: isMe);
                    Color raw1 = spec.backgroundColor;
                    Color raw2 = raw1;
                    final grad = spec.gradient;
                    if (grad is LinearGradient && grad.colors.isNotEmpty) {
                      raw1 = grad.colors.first;
                      raw2 = grad.colors.last;
                    }
                    final bg1 = MekaarColors.compositeOver(raw1, canvasBg);
                    final bg2 = MekaarColors.compositeOver(raw2, canvasBg);
                    final mid = Color.lerp(bg1, bg2, 0.5)!;

                    final metaInk = MekaarColors.metaInkFor(bg1, bg2);
                    for (final entry in [('start', bg1), ('mid', mid), ('end', bg2)]) {
                      final r = MekaarColors.contrastRatioComposited(metaInk, entry.$2);
                      if (r < 4.5) {
                        failures.add(
                          'metaInkFor $preset (${isDark ? 'dark' : 'light'}, isMe=$isMe, ${entry.$1}): ${r.toStringAsFixed(2)}:1 < 4.5',
                        );
                      }
                    }

                    final readInk = MekaarColors.readReceiptColorFor(bg1, bg2);
                    for (final entry in [('start', bg1), ('mid', mid), ('end', bg2)]) {
                      final r = MekaarColors.contrastRatioComposited(readInk, entry.$2);
                      if (r < 3.0) {
                        failures.add(
                          'readReceiptColorFor $preset (${isDark ? 'dark' : 'light'}, isMe=$isMe, ${entry.$1}): ${r.toStringAsFixed(2)}:1 < 3.0',
                        );
                      }
                    }
                  }
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }

      expect(failures, isEmpty, reason: failures.join('\n'));
    });

    test('readReceiptColorFor memenuhi >= 3.0:1 pada warna bermasalah (#136CFC, Oak #C6B287, Candy #F472B6-#FB7185)', () {
      const cases = <(Color, Color?)>[
        (Color(0xFF136CFC), null),
        (Color(0xFFC6B287), null),
        (Color(0xFFF472B6), Color(0xFFFB7185)),
      ];

      for (final pair in cases) {
        final c1 = pair.$1;
        final c2 = pair.$2 ?? pair.$1;
        final mid = Color.lerp(c1, c2, 0.5)!;
        final ink = MekaarColors.readReceiptColorFor(c1, pair.$2);

        expect(MekaarColors.contrastRatio(ink, c1), greaterThanOrEqualTo(3.0));
        expect(MekaarColors.contrastRatio(ink, mid), greaterThanOrEqualTo(3.0));
        expect(MekaarColors.contrastRatio(ink, c2), greaterThanOrEqualTo(3.0));
      }
    });

    test('MediaAlbumBubble memakai metaInkFor/readReceiptColorFor & FileBubbleCard memakai widget.textColor penuh', () {
      final mediaAlbumSrc = File('lib/core/widgets/bubbles/media_album_bubble.dart').readAsStringSync();
      expect(mediaAlbumSrc, contains('MekaarColors.metaInkFor(bg1, bg2)'));
      expect(mediaAlbumSrc, contains('MekaarColors.readReceiptColorFor(bg1, bg2)'));

      final fileCardSrc = File('lib/core/widgets/bubbles/file_bubble_card.dart').readAsStringSync();
      expect(fileCardSrc, isNot(contains('withValues(alpha: 0.65)')));
      expect(fileCardSrc, isNot(contains('withValues(alpha: 0.72)')));
    });
  });

  group('T-P4-3 / T-E2-1 / T-E2-2 — Tinta #060606, Nol Pergeseran Warna & Interior Gradien', () {
    double independent1000StepWorstContrast(Color ink, Color bg1, Color? bg2) {
      if (bg2 == null) return MekaarColors.contrastRatio(ink, bg1);
      var worst = double.infinity;
      for (var i = 0; i <= 1000; i++) {
        final t = i / 1000.0;
        final c = Color.lerp(bg1, bg2, t)!;
        final r = MekaarColors.contrastRatio(ink, c);
        if (r < worst) worst = r;
      }
      return worst;
    }

    testWidgets('Warna solid kustom (#FF7A7A, #FF8A00, #7C7C7C) menjaga warna asli & >= 4.5:1 dengan #FFFFFF/#060606', (
      tester,
    ) async {
      const solidPairs = <(String, Color)>[
        ('FFFF7A7A', Color(0xFFFF7A7A)),
        ('FFFF8A00', Color(0xFFFF8A00)),
        ('FF7C7C7C', Color(0xFF7C7C7C)),
        ('FF38BDF8', Color(0xFF38BDF8)),
      ];

      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('e2_solid_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final canvasBg = MekaarColors.backgroundOf(context);
                for (final entry in solidPairs) {
                  final pref = ChatThemePreference(
                    preset: ChatThemePreset.custom,
                    useCustomBubbleColors: true,
                    outgoingColor1: entry.$1,
                    incomingColor1: entry.$1,
                  );

                  final roomSpec = ChatPresetResolver.getRoomThemeSpec(pref, context);
                  final headerSurface = ChatPresetResolver.effectiveFrostedHeaderSurface(
                    roomSpec,
                    isDark: isDark,
                  );
                  expect(
                    MekaarColors.contrastRatioComposited(roomSpec.iconColor, headerSurface),
                    greaterThanOrEqualTo(4.5),
                  );

                  for (final isMe in [true, false]) {
                    final spec = ChatPresetResolver.getBubbleSpec(pref, context, isMe: isMe);
                    // Nol pergeseran warna pengguna
                    expect(spec.backgroundColor, equals(entry.$2));
                    expect(spec.contentScrimColor, isNull);
                    expect(
                      spec.textColor == Colors.white ||
                          spec.textColor == MekaarColors.nearBlackInk,
                      isTrue,
                    );

                    final bg = MekaarColors.compositeOver(spec.backgroundColor, canvasBg);
                    final metaInk = MekaarColors.metaInkFor(bg);
                    expect(MekaarColors.contrastRatio(spec.textColor, bg), greaterThanOrEqualTo(4.5));
                    expect(MekaarColors.contrastRatio(metaInk, bg), greaterThanOrEqualTo(4.5));
                  }
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }
    });

    test('T-E2-2: Gradien tandingan (#FF00FF->#00FF00, #FF0000->#00FFFF) terdeteksi gagal interior & menghasilkan scrim aman', () {
      const counterExamples = <(Color, Color)>[
        (Color(0xFFFF00FF), Color(0xFF00FF00)),
        (Color(0xFFFF0000), Color(0xFF00FFFF)),
      ];

      for (final pair in counterExamples) {
        final resolved = MekaarColors.ensureContrastGradient(
          pair.$1,
          pair.$2,
          canvasBg: MekaarColors.background,
          minContrast: 4.5,
        );

        // Warna asli pengguna tidak digeser
        expect(resolved.color1, equals(pair.$1));
        expect(resolved.color2, equals(pair.$2));

        // Evaluasi interior jujur mendeteksi gagal < 4.5:1 (sinkron dg 1000-step kalkulator)
        final independentWorst = independent1000StepWorstContrast(
          resolved.ink,
          pair.$1,
          pair.$2,
        );
        expect(independentWorst, lessThan(4.5));
        expect(resolved.worstContrast, lessThan(4.5));
        expect(resolved.meetsContrast, isFalse);
        expect((resolved.worstContrast - independentWorst).abs(), lessThan(0.02));

        // Opsi A: Scrim konten menjamin >= 4.5:1 di seluruh 1000 langkah tanpa geser warna bubble
        expect(resolved.contentScrim, isNotNull);
        for (var i = 0; i <= 1000; i++) {
          final stop = Color.lerp(pair.$1, pair.$2, i / 1000.0)!;
          final composited = MekaarColors.compositeOver(resolved.contentScrim!, stop);
          expect(
            MekaarColors.contrastRatio(resolved.ink, composited),
            greaterThanOrEqualTo(4.5),
          );
        }
      }
    });

    testWidgets('Alpha-8-digit (#807A7A7A -> #80FF7A7A) mempertahankan alpha asli & tetap >= 4.5:1 dengan scrim jika perlu', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('e2_alpha_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final canvasBg = MekaarColors.backgroundOf(context);
                const pref = ChatThemePreference(
                  preset: ChatThemePreset.custom,
                  useCustomBubbleColors: true,
                  outgoingColor1: '807A7A7A',
                  outgoingColor2: '80FF7A7A',
                );
                final spec = ChatPresetResolver.getBubbleSpec(pref, context, isMe: true);
                expect(spec.backgroundColor, equals(const Color(0x807A7A7A)));
                final grad = spec.gradient! as LinearGradient;
                expect(grad.colors.last, equals(const Color(0x80FF7A7A)));

                final bg1 = MekaarColors.compositeOver(grad.colors.first, canvasBg);
                final bg2 = MekaarColors.compositeOver(grad.colors.last, canvasBg);
                for (var i = 0; i <= 200; i++) {
                  final stop = Color.lerp(bg1, bg2, i / 200.0)!;
                  final effectiveStop = spec.contentScrimColor != null
                      ? MekaarColors.compositeOver(spec.contentScrimColor!, stop)
                      : stop;
                  expect(
                    MekaarColors.contrastRatio(spec.textColor, effectiveStop),
                    greaterThanOrEqualTo(4.5),
                  );
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }
    });

    test('T-A8: margin scrim >= 4.6:1 pasca kuantisasi 8-bit (#FF00FF->#00FF00), nol scrim pada warna lulus, & komentar Keputusan 1A', () {
      const pair = (Color(0xFFFF00FF), Color(0xFF00FF00));
      final resolved = MekaarColors.ensureContrastGradient(
        pair.$1,
        pair.$2,
        canvasBg: MekaarColors.background,
        minContrast: 4.5,
      );

      expect(resolved.meetsContrast, isFalse);
      expect(resolved.contentScrim, isNotNull);

      final scrimQ = Color(resolved.contentScrim!.toARGB32());
      var worstQ = double.infinity;
      for (var i = 0; i <= 1000; i++) {
        final stopQ = Color(Color.lerp(pair.$1, pair.$2, i / 1000.0)!.toARGB32());
        final blendedQ = Color(MekaarColors.compositeOver(scrimQ, stopQ).toARGB32());
        final r = MekaarColors.contrastRatio(resolved.ink, blendedQ);
        if (r < worstQ) worstQ = r;
      }
      expect(worstQ, greaterThanOrEqualTo(4.6));

      // Warna solid/gradien yang lulus tanpa scrim tidak mendapat scrim
      for (final safeCase in const <(Color, Color?)>[
        (Color(0xFFFF7A7A), null),
        (Color(0xFF7C7C7C), null),
        (Color(0xFF136CFC), Color(0xFF2563EB)),
      ]) {
        final ok = MekaarColors.ensureContrastGradient(
          safeCase.$1,
          safeCase.$2,
          canvasBg: MekaarColors.background,
        );
        expect(ok.meetsContrast, isTrue);
        expect(ok.contentScrim, isNull);
      }

      // Komentar dokumentasi Keputusan 1A dan kedua syaratnya ada pada titik scrim
      final colorsSrc = File('lib/core/constants/colors.dart').readAsStringSync();
      expect(colorsSrc, contains('Keputusan 1A'));
      expect(colorsSrc, contains('4,6:1'));
      expect(colorsSrc, contains('pratinjau'));
    });

    testWidgets('T-A8 (Widget): pratinjau pemilih warna merender BubbleContentScrim identik dengan ChatBubble nyata', (
      tester,
    ) async {
      const extremePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: 'FF00FF',
        outgoingColor2: '00FF00',
        incomingColor1: 'FF00FF',
        incomingColor2: '00FF00',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(extremePref.toJson()),
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const ChatThemeSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final previewScrims = tester
          .widgetList<BubbleContentScrim>(find.byType(BubbleContentScrim))
          .toList();
      expect(previewScrims.length, greaterThanOrEqualTo(2));
      final previewOutgoingScrim = previewScrims.last.scrimColor;
      expect(previewOutgoingScrim, isNotNull);

      // Render ChatBubble nyata dengan preferensi & tema yang sama
      final msg = Message(
        id: 'm_a8',
        roomId: 'r_a8',
        senderId: 'u_me',
        content: 'Pesan uji scrim pratinjau',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 12, 10, 0),
        updatedAt: DateTime.utc(2026, 12, 12, 10, 0),
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: true,
                animateEntrance: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final bubbleScrims = tester
          .widgetList<BubbleContentScrim>(find.byType(BubbleContentScrim))
          .toList();
      expect(bubbleScrims, isNotEmpty);
      expect(bubbleScrims.first.scrimColor, equals(previewOutgoingScrim));

      // Pastikan warna area teks efektif di preview memenuhi >= 4.6 pasca kuantisasi
      final scrimQ = Color(previewOutgoingScrim!.toARGB32());
      final resolved = MekaarColors.ensureContrastGradient(
        const Color(0xFFFF00FF),
        const Color(0xFF00FF00),
        canvasBg: MekaarColors.background,
      );
      for (var i = 0; i <= 200; i++) {
        final stopQ = Color(
          Color.lerp(const Color(0xFFFF00FF), const Color(0xFF00FF00), i / 200.0)!.toARGB32(),
        );
        final blendedQ = Color(MekaarColors.compositeOver(scrimQ, stopQ).toARGB32());
        expect(
          MekaarColors.contrastRatio(resolved.ink, blendedQ),
          greaterThanOrEqualTo(4.6),
        );
      }
    });

    double worstQuantizedWithScrim(Color ink, Color scrim, Color c1, Color c2) {
      final scrimQ = Color(scrim.toARGB32());
      var worst = double.infinity;
      for (var i = 0; i <= 200; i++) {
        final stopQ = Color(Color.lerp(c1, c2, i / 200.0)!.toARGB32());
        final blendedQ = Color(MekaarColors.compositeOver(scrimQ, stopQ).toARGB32());
        final r = MekaarColors.contrastRatio(ink, blendedQ);
        if (r < worst) worst = r;
      }
      return worst;
    }

    testWidgets('T-A9 (Caption media & album): ImageBubble, VideoBubble, dan MediaAlbumBubble ikut scrim >= 4.6 pada #FF00FF->#00FF00 & nol scrim pada warna lulus', (
      tester,
    ) async {
      const extremePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: 'FF00FF',
        outgoingColor2: '00FF00',
        incomingColor1: 'FF00FF',
        incomingColor2: '00FF00',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(extremePref.toJson()),
      });

      final tmpDir = Directory.systemTemp.createTempSync('mekaar_a9_img_');
      addTearDown(() {
        if (tmpDir.existsSync()) {
          tmpDir.deleteSync(recursive: true);
        }
      });
      final pngBytes = const <int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
      ];
      final sampleImg = File('${tmpDir.path}/sample.png')..writeAsBytesSync(pngBytes);
      setDecryptedMemoryCacheForTesting('a9_img', sampleImg);
      setDecryptedMemoryCacheForTesting('a9_alb_1', sampleImg);
      setDecryptedMemoryCacheForTesting('a9_alb_2', sampleImg);

      final now = DateTime.now().toUtc();
      final imgMsg = Message(
        id: 'a9_img',
        roomId: 'a9_room',
        senderId: 'u_me',
        content: '{"key":"k1","caption":"Caption gambar T-A9"}',
        mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/img.bin',
        type: MessageType.image,
        createdAt: now,
        updatedAt: now,
      );
      final vidMsg = Message(
        id: 'a9_vid',
        roomId: 'a9_room',
        senderId: 'u_me',
        content: '{"key":"k2","caption":"Caption video T-A9"}',
        mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/vid.mp4',
        type: MessageType.video,
        createdAt: now,
        updatedAt: now,
      );
      final albMsgs = [
        Message(
          id: 'a9_alb_1',
          roomId: 'a9_room',
          senderId: 'u_me',
          content: '{"key":"a1","caption":"Caption album T-A9","album_id":"alb_a9"}',
          mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/a1.bin',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        ),
        Message(
          id: 'a9_alb_2',
          roomId: 'a9_room',
          senderId: 'u_me',
          content: '{"key":"a2","album_id":"alb_a9"}',
          mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/a2.bin',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    ChatBubble(message: imgMsg, isMe: true, animateEntrance: false),
                    ChatBubble(message: vidMsg, isMe: true, animateEntrance: false),
                    MediaAlbumBubble(messages: albMsgs, isMe: true),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final resolved = MekaarColors.ensureContrastGradient(
        const Color(0xFFFF00FF),
        const Color(0xFF00FF00),
        canvasBg: MekaarColors.background,
      );

      for (final captionText in [
        'Caption gambar T-A9',
        'Caption video T-A9',
        'Caption album T-A9',
      ]) {
        final textWidget = tester.widget<Text>(find.text(captionText));
        expect(textWidget.style?.color, equals(resolved.ink));
        final scrimFinder = find.ancestor(
          of: find.text(captionText),
          matching: find.byType(BubbleContentScrim),
        );
        expect(scrimFinder, findsOneWidget);
        final scrimColor = tester.widget<BubbleContentScrim>(scrimFinder).scrimColor;
        expect(scrimColor, equals(resolved.contentScrim));
        expect(
          worstQuantizedWithScrim(
            textWidget.style!.color!,
            scrimColor!,
            const Color(0xFFFF00FF),
            const Color(0xFF00FF00),
          ),
          greaterThanOrEqualTo(4.6),
        );
      }

      // Warna lulus (#136CFC): caption tanpa scrim & warna asli tak bergeser
      const safePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: '136CFC',
        incomingColor1: '136CFC',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(safePref.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('a9_caption_safe'),
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    ChatBubble(message: imgMsg, isMe: true, animateEntrance: false),
                    ChatBubble(message: vidMsg, isMe: true, animateEntrance: false),
                    MediaAlbumBubble(messages: albMsgs, isMe: true),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      for (final captionText in [
        'Caption gambar T-A9',
        'Caption video T-A9',
        'Caption album T-A9',
      ]) {
        final scrimFinder = find.ancestor(
          of: find.text(captionText),
          matching: find.byType(BubbleContentScrim),
        );
        expect(scrimFinder, findsOneWidget);
        expect(tester.widget<BubbleContentScrim>(scrimFinder).scrimColor, isNull);
      }
    });

    testWidgets('T-A9 (Quoted-reply): kotak balasan memakai tinta resolver & scrim >= 4.6 pada #FF00FF->#00FF00, tanpa scrim pada warna lulus', (
      tester,
    ) async {
      const extremePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: 'FF00FF',
        outgoingColor2: '00FF00',
        incomingColor1: 'FF00FF',
        incomingColor2: '00FF00',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(extremePref.toJson()),
      });
      final now = DateTime.now().toUtc();
      final targetMsg = Message(
        id: 'orig_q',
        roomId: 'a9_room',
        senderId: 'u_other',
        content: 'Isi balasan T-A9',
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
      );
      final replyMsg = Message(
        id: 'rep_q',
        roomId: 'a9_room',
        senderId: 'u_me',
        content: 'Pesan utama',
        replyToId: 'orig_q',
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ChatBubble(
                message: replyMsg,
                replyToMessage: targetMsg,
                replyToSenderName: 'Sari',
                isMe: true,
                animateEntrance: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final resolved = MekaarColors.ensureContrastGradient(
        const Color(0xFFFF00FF),
        const Color(0xFF00FF00),
        canvasBg: MekaarColors.background,
      );

      for (final label in ['Sari', 'Isi balasan T-A9']) {
        final w = tester.widget<Text>(find.text(label));
        expect(w.style?.color, equals(resolved.ink));
        final scrimFinder = find.ancestor(
          of: find.text(label),
          matching: find.byType(BubbleContentScrim),
        );
        expect(scrimFinder, findsOneWidget);
        final scrim = tester.widget<BubbleContentScrim>(scrimFinder).scrimColor!;
        expect(scrim, equals(resolved.contentScrim));
        expect(
          worstQuantizedWithScrim(
            w.style!.color!,
            scrim,
            const Color(0xFFFF00FF),
            const Color(0xFF00FF00),
          ),
          greaterThanOrEqualTo(4.6),
        );
      }

      // Warna lulus (#136CFC): tanpa scrim & tinta kontras
      const safePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: '136CFC',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(safePref.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('a9_quote_safe'),
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ChatBubble(
                message: replyMsg,
                replyToMessage: targetMsg,
                replyToSenderName: 'Sari',
                isMe: true,
                animateEntrance: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<BubbleContentScrim>(
          find.ancestor(
            of: find.text('Isi balasan T-A9'),
            matching: find.byType(BubbleContentScrim),
          ),
        ).scrimColor,
        isNull,
      );
    });

    testWidgets('T-A9 (Nama pengirim): ChatBubble dan MediaAlbumBubble ikut tinta resolver & scrim >= 4.6 pada #FF00FF->#00FF00, tanpa scrim pada warna lulus', (
      tester,
    ) async {
      const extremePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        incomingColor1: 'FF00FF',
        incomingColor2: '00FF00',
        outgoingColor1: 'FF00FF',
        outgoingColor2: '00FF00',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(extremePref.toJson()),
      });
      final now = DateTime.now().toUtc();
      final incomingMsg = Message(
        id: 'a9_sender_msg',
        roomId: 'a9_room',
        senderId: 'u_budi',
        content: 'Halo grup',
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
      );
      final albMsgs = [
        Message(
          id: 'a9_s_alb1',
          roomId: 'a9_room',
          senderId: 'u_budi',
          content: '{"key":"x1","album_id":"alb_s"}',
          mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/s1.bin',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        ),
        Message(
          id: 'a9_s_alb2',
          roomId: 'a9_room',
          senderId: 'u_budi',
          content: '{"key":"x2","album_id":"alb_s"}',
          mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/s2.bin',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    ChatBubble(
                      message: incomingMsg,
                      isMe: false,
                      senderName: 'Budi Chat',
                      animateEntrance: false,
                    ),
                    MediaAlbumBubble(
                      messages: albMsgs,
                      isMe: false,
                      senderName: 'Budi Album',
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final resolved = MekaarColors.ensureContrastGradient(
        const Color(0xFFFF00FF),
        const Color(0xFF00FF00),
        canvasBg: MekaarColors.background,
      );

      for (final name in ['Budi Chat', 'Budi Album']) {
        final w = tester.widget<Text>(find.text(name));
        expect(w.style?.color, equals(resolved.ink));
        final scrimFinder = find.ancestor(
          of: find.text(name),
          matching: find.byType(BubbleContentScrim),
        );
        expect(scrimFinder, findsOneWidget);
        final scrim = tester.widget<BubbleContentScrim>(scrimFinder).scrimColor!;
        expect(scrim, equals(resolved.contentScrim));
        expect(
          worstQuantizedWithScrim(
            w.style!.color!,
            scrim,
            const Color(0xFFFF00FF),
            const Color(0xFF00FF00),
          ),
          greaterThanOrEqualTo(4.6),
        );
      }

      // Warna lulus (#136CFC): tanpa scrim
      const safePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        incomingColor1: '136CFC',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(safePref.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('a9_sender_safe'),
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ChatBubble(
                message: incomingMsg,
                isMe: false,
                senderName: 'Budi Chat',
                animateEntrance: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<BubbleContentScrim>(
          find.ancestor(
            of: find.text('Budi Chat'),
            matching: find.byType(BubbleContentScrim),
          ),
        ).scrimColor,
        isNull,
      );
    });

    testWidgets('T-A9 (Pratinjau tema & anti-duplikasi solver): pratinjau ChatThemeSettingsScreen masuk & keluar memakai scrim >= 4.6 pada #FF00FF->#00FF00 & nol scrim pada #136CFC', (
      tester,
    ) async {
      const extremePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: 'FF00FF',
        outgoingColor2: '00FF00',
        incomingColor1: 'FF00FF',
        incomingColor2: '00FF00',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(extremePref.toJson()),
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const ChatThemeSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final resolved = MekaarColors.ensureContrastGradient(
        const Color(0xFFFF00FF),
        const Color(0xFF00FF00),
        canvasBg: MekaarColors.background,
      );
      for (final previewLabel in [
        'Aman terkendali?',
        'Aman! Rute aktif',
      ]) {
        final w = tester.widget<Text>(find.text(previewLabel));
        expect(w.style?.color, equals(resolved.ink));
        final scrimFinder = find.ancestor(
          of: find.text(previewLabel),
          matching: find.byType(BubbleContentScrim),
        );
        expect(scrimFinder, findsOneWidget);
        final scrim = tester.widget<BubbleContentScrim>(scrimFinder).scrimColor!;
        expect(scrim, equals(resolved.contentScrim));
        expect(
          worstQuantizedWithScrim(
            w.style!.color!,
            scrim,
            const Color(0xFFFF00FF),
            const Color(0xFF00FF00),
          ),
          greaterThanOrEqualTo(4.6),
        );
      }

      // Warna lulus (#136CFC): pratinjau tanpa scrim
      const safePref = ChatThemePreference(
        preset: ChatThemePreset.custom,
        useCustomBubbleColors: true,
        outgoingColor1: '136CFC',
        incomingColor1: '136CFC',
      );
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(safePref.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('a9_preview_safe'),
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const ChatThemeSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final previewLabel in [
        'Aman terkendali?',
        'Aman! Rute aktif',
      ]) {
        expect(
          tester.widget<BubbleContentScrim>(
            find.ancestor(
              of: find.text(previewLabel),
              matching: find.byType(BubbleContentScrim),
            ),
          ).scrimColor,
          isNull,
        );
      }

      // Grep: tidak ada salinan logika penyelesaian alpha scrim baru di luar jalur resolver bersama
      final solverHits = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final src = entity.readAsStringSync();
        if (src.contains('_worstContrastWithScrim')) {
          solverHits.add(entity.path.replaceAll('\\', '/'));
        }
      }
      expect(solverHits, equals(['lib/core/constants/colors.dart']));
    });
  });

  group('T-P4-4 — BottomNav, BottomSheet & Dialog Kontras dan Tata Kelola', () {
    testWidgets('MekaarBottomNav tinta aktif & nonaktif >= 4.5:1 di light & dark atas backdrop hitam & putih', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('p4_nav_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final navTint = MekaarColors.frostedSurfaceOf(context);
                final activeInk = MekaarColors.navActiveInkOf(context);
                final inactiveInk = MekaarColors.navInactiveInkOf(context);

                for (final backdrop in [Colors.black, Colors.white]) {
                  final composited = MekaarColors.compositeOver(navTint, backdrop);
                  expect(
                    MekaarColors.contrastRatio(activeInk, composited),
                    greaterThanOrEqualTo(4.5),
                  );
                  expect(
                    MekaarColors.contrastRatio(inactiveInk, composited),
                    greaterThanOrEqualTo(4.5),
                  );
                }

                return MekaarBottomNav(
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
                );
              },
            ),
          ),
        );
        expect(find.byType(MekaarBottomNav), findsOneWidget);
      }
    });

    testWidgets('MekaarBottomSheet.show tanpa judul tetap merender tombol Tutup >= 48x48dp', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                return Center(
                  child: ElevatedButton(
                    onPressed: () {
                      MekaarBottomSheet.show<void>(
                        context: context,
                        showCloseButton: true,
                        builder: (_) => const Text('Konten sheet tanpa judul'),
                      );
                    },
                    child: const Text('Buka Sheet'),
                  ),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Sheet'));
      await tester.pumpAndSettle();

      final closeFinder = find.byTooltip('Tutup');
      expect(closeFinder, findsOneWidget);
      final closeSize = tester.getSize(closeFinder);
      expect(closeSize.width, greaterThanOrEqualTo(48.0));
      expect(closeSize.height, greaterThanOrEqualTo(48.0));
    });

    test('Guardrail: showModalBottomSheet di lib/ hanya dipanggil oleh MekaarBottomSheet', () {
      final hits = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final src = entity.readAsStringSync();
        if (src.contains('showModalBottomSheet')) {
          hits.add(entity.path.replaceAll('\\', '/'));
        }
      }
      expect(hits, equals(['lib/core/widgets/mekaar_bottom_sheet.dart']));
    });

    testWidgets('MekaarDialog ikon semantik >= 3.0:1 & resolveSafeConfirmColor menolak warna rendah kontras', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('p4_dialog_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final dialogSurface = isDark ? MekaarColors.cardDark : Colors.white;
                expect(
                  MekaarColors.contrastRatio(MekaarColors.safeTextOf(context), dialogSurface),
                  greaterThanOrEqualTo(3.0),
                );
                expect(
                  MekaarColors.contrastRatio(MekaarColors.errorTextOf(context), dialogSurface),
                  greaterThanOrEqualTo(3.0),
                );
                expect(
                  MekaarColors.contrastRatio(MekaarColors.accentTextOf(context), dialogSurface),
                  greaterThanOrEqualTo(3.0),
                );

                // Override rendah kontras terhadap surface dialog (kuning neon di terang / slate gelap di gelap)
                final surface = Theme.of(context).colorScheme.surface;
                final lowContrastOverride =
                    isDark ? const Color(0xFF1E293B) : const Color(0xFFFEF08A);
                final resolved = MekaarDialog.resolveSafeConfirmColor(
                  context,
                  confirmColor: lowContrastOverride,
                  isDestructive: false,
                );
                expect(
                  MekaarColors.contrastRatio(lowContrastOverride, surface),
                  lessThan(4.5),
                );
                expect(
                  MekaarColors.contrastRatio(resolved, surface),
                  greaterThanOrEqualTo(4.5),
                );

                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }
    });
  });

  group('T-P4-5 — E2eeSecurityChip & MekaarSnackbar Kontras dan Live Region', () {
    testWidgets('E2eeSecurityChip semua status >= 4.5:1, tombol >= 48x48dp, liveRegion, & tidak auto-hilang 1.5s', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        for (final status in E2eeRoomStatus.values) {
          var tappedAction = false;
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey('p4_chip_${isDark}_${status.name}'),
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Center(
                  child: E2eeSecurityChip(
                    status: status,
                    onRetry: () => tappedAction = true,
                    onRestore: () => tappedAction = true,
                  ),
                ),
              ),
            ),
          );

          // Pastikan tidak auto-dismiss saat 2 detik berlalu (default autoDismissDelay == null)
          await tester.pump(const Duration(seconds: 2));
          expect(find.byType(E2eeSecurityChip), findsOneWidget);

          final chipContext = tester.element(find.byType(E2eeSecurityChip));
          final chipSurface = MekaarColors.frostedSurfaceOf(chipContext);
          final chipTextInk = MekaarColors.textPrimaryOf(chipContext);
          final chipAccentInk = switch (status) {
            E2eeRoomStatus.preparing ||
            E2eeRoomStatus.negotiating ||
            E2eeRoomStatus.v2PendingApproval =>
              MekaarColors.frostedAccentOf(chipContext),
            E2eeRoomStatus.peerMissingKey ||
            E2eeRoomStatus.v1IdentityConflict ||
            E2eeRoomStatus.v1PublishPending ||
            E2eeRoomStatus.v1IdentityUnconfirmed ||
            E2eeRoomStatus.v1StorageUnavailable ||
            E2eeRoomStatus.groupServerEncrypted ||
            E2eeRoomStatus.v2BootstrapFailed ||
            E2eeRoomStatus.v2IdentityFrozen ||
            E2eeRoomStatus.v2DowngradeBlocked =>
              MekaarColors.frostedWarnOf(chipContext),
            E2eeRoomStatus.ready ||
            E2eeRoomStatus.groupE2eeReady ||
            E2eeRoomStatus.v2Ready ||
            E2eeRoomStatus.v2ReadyFallback =>
              MekaarColors.frostedSafeOf(chipContext),
          };

          for (final backdrop in [Colors.black, Colors.white]) {
            final compositedChipBg = MekaarColors.compositeOver(
              chipSurface,
              backdrop,
            );
            expect(
              MekaarColors.contrastRatio(chipTextInk, compositedChipBg),
              greaterThanOrEqualTo(4.5),
              reason:
                  'Status $status (${isDark ? 'dark' : 'light'}) teks vs frosted chip over $backdrop gagal 4.5:1',
            );
            expect(
              MekaarColors.contrastRatio(chipAccentInk, compositedChipBg),
              greaterThanOrEqualTo(4.5),
              reason:
                  'Status $status (${isDark ? 'dark' : 'light'}) aksen vs frosted chip over $backdrop gagal 4.5:1',
            );
          }
          final containerBg = MekaarColors.compositeOver(
            chipSurface,
            isDark ? Colors.white : Colors.black,
          );

          final liveRegionFinder = find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          );
          expect(liveRegionFinder, findsWidgets);

          if (status == E2eeRoomStatus.peerMissingKey) {
            const actionLabel = 'Coba Lagi';
            final actionTextFinder = find.text(actionLabel);
            final actionTextWidget = tester.widget<Text>(actionTextFinder);
            final pillContainerFinder = find.ancestor(
              of: actionTextFinder,
              matching: find.byWidgetPredicate(
                (w) => w is Container && w.decoration is BoxDecoration,
              ),
            ).first;
            final pillDecoration =
                tester.widget<Container>(pillContainerFinder).decoration! as BoxDecoration;
            final buttonBg = pillDecoration.color!;
            final compositedButtonBg = MekaarColors.compositeOver(buttonBg, containerBg);
            final actionTextColor = actionTextWidget.style!.color!;
            expect(
              MekaarColors.contrastRatio(actionTextColor, compositedButtonBg),
              greaterThanOrEqualTo(4.5),
              reason: 'Tombol $actionLabel ($status, ${isDark ? 'dark' : 'light'}) gagal kontras >= 4.5:1',
            );

            final actionInkWell = find.ancestor(
              of: actionTextFinder,
              matching: find.byType(InkWell),
            ).first;
            expect(actionInkWell, findsOneWidget);
            final size = tester.getSize(actionInkWell);
            expect(size.width, greaterThanOrEqualTo(48.0));
            expect(size.height, greaterThanOrEqualTo(48.0));
            await tester.tap(actionInkWell);
            expect(tappedAction, isTrue);
          }
        }
      }
    });

    testWidgets('MekaarSnackbar 4 varian semantik >= 3.0:1 di light & dark dan membungkus liveRegion', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('p4_snack_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  final pillBg = MekaarColors.surfaceOf(context);
                  expect(
                    MekaarColors.contrastRatio(MekaarColors.safeTextOf(context), pillBg),
                    greaterThanOrEqualTo(3.0),
                  );
                  expect(
                    MekaarColors.contrastRatio(MekaarColors.accentTextOf(context), pillBg),
                    greaterThanOrEqualTo(3.0),
                  );
                  expect(
                    MekaarColors.contrastRatio(MekaarColors.errorTextOf(context), pillBg),
                    greaterThanOrEqualTo(3.0),
                  );
                  expect(
                    MekaarColors.contrastRatio(MekaarColors.warnTextOf(context), pillBg),
                    greaterThanOrEqualTo(3.0),
                  );

                  return ElevatedButton(
                    onPressed: () => MekaarSnackbar.warning(context, 'Peringatan kontras'),
                    child: const Text('Show Warning'),
                  );
                },
              ),
            ),
          ),
        );

        await tester.tap(find.text('Show Warning'));
        await tester.pump();

        expect(find.text('Peringatan kontras'), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          ),
          findsWidgets,
        );
      }
    });
  });
}
