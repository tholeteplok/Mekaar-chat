import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/emoji_pack_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/providers/emoji_pack_provider.dart';
import 'package:mekaar_chat/core/widgets/hold_to_confirm_button.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_nav.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:mekaar_chat/features/sos/screens/sos_active_screen.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChatThemeNotifier extends ChatThemeNotifier {
  _FakeChatThemeNotifier() : super() {
    state = const AsyncValue.data(ChatThemePreference());
  }
}

class _FakeEmojiCatalogController extends EmojiCatalogController {
  @override
  Future<List<EmojiPack>> build() async => const [];
}

class _FakeInstalledPacksController extends InstalledPacksController {
  @override
  InstalledPacksState build() => const InstalledPacksState(slugs: {});
}

class _FakeAudioRecorder extends Fake implements AudioRecorder {
  String? lastStartedPath;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    lastStartedPath = path;
    File(path).writeAsBytesSync(const [1, 2, 3, 4]);
  }

  @override
  Future<String?> stop() async => lastStartedPath;

  @override
  Future<void> dispose() async {}
}

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final _stateCtrl = StreamController<PlayerState>.broadcast();
  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _completeCtrl = StreamController<void>.broadcast();

  @override
  Stream<PlayerState> get onPlayerStateChanged => _stateCtrl.stream;
  @override
  Stream<Duration> get onPositionChanged => _posCtrl.stream;
  @override
  Stream<Duration> get onDurationChanged => _durCtrl.stream;
  @override
  Stream<void> get onPlayerComplete => _completeCtrl.stream;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    await _stateCtrl.close();
    await _posCtrl.close();
    await _durCtrl.close();
    await _completeCtrl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Ergonomi Gelombang 1 — Tugas 1 (Pratinjau suara)', () {
    testWidgets('ergonomi_pratinjau_suara_skala2', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 568));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('mekaar_ergo_voice_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final controller = TextEditingController();
      final recorder = _FakeAudioRecorder();
      final player = _FakeAudioPlayer();
      addTearDown(controller.dispose);
      addTearDown(player.dispose);

      var sentVoiceCount = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
            emojiCatalogProvider.overrideWith(_FakeEmojiCatalogController.new),
            installedPacksProvider.overrideWith(
              _FakeInstalledPacksController.new,
            ),
          ],
          child: MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 568),
                textScaler: TextScaler.linear(2.0),
              ),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ChatComposer(
                    controller: controller,
                    replyMessage: null,
                    onSend: () {},
                    onCancelReply: () {},
                    audioRecorder: recorder,
                    voicePreviewPlayer: player,
                    tempDirProvider: () async => tempDir,
                    audioCompressor: (file) async => file,
                    shredFile: (path) async => true,
                    onSendMedia: (
                      file,
                      type, {
                      caption,
                      isViewOnce,
                      albumId,
                    }) async {
                      if (type == MessageType.voice) sentVoiceCount++;
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.bySemanticsLabel('Rekam suara'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('voice_stop_preview_btn')));
      await tester.pump();

      final previewBar = find.byKey(const ValueKey('voice_preview_bar'));
      expect(previewBar, findsOneWidget);
      expect(tester.takeException(), isNull);

      final sendBtn = find.bySemanticsLabel('Kirim pesan suara');
      expect(sendBtn, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('voice_preview_send_btn')));
      await tester.pump();
      expect(sentVoiceCount, 1);
    });
  });

  group('Ergonomi Gelombang 1 — Tugas 2 (Sheet dispatch senyap)', () {
    testWidgets('ergonomi_sheet_senyap_gulir_skala2', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 568));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final sentTemplates = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 568),
              textScaler: TextScaler.linear(2.0),
            ),
            child: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () {
                    SOSActiveScreen.showSilentEmergencyDispatchSheet(
                      ctx,
                      onSelectTemplate: sentTemplates.add,
                    );
                  },
                  child: const Text('Buka Sheet'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Sheet'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final lastTemplate = find.text(
        'Saya dalam bahaya akut, ikuti pergerakan GPS saya',
      );
      await tester.scrollUntilVisible(
        lastTemplate,
        150,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(lastTemplate, findsOneWidget);

      await tester.tap(lastTemplate);
      await tester.pumpAndSettle();

      expect(sentTemplates, ['Saya dalam bahaya akut, ikuti pergerakan GPS saya']);
      expect(tester.takeException(), isNull);
    });
  });

  group('Ergonomi Gelombang 1 — Tugas 3 (HoldToConfirm Reduce Motion)', () {
    testWidgets('ergonomi_hold_reduce_motion_fill', (tester) async {
      var triggered = false;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: HoldToConfirmButton(
                  label: 'Konfirmasi SOS',
                  icon: Icons.warning_amber_rounded,
                  holdingIcon: Icons.shield,
                  duration: const Duration(seconds: 3),
                  onTrigger: () => triggered = true,
                ),
              ),
            ),
          ),
        ),
      );

      final buttonFinder = find.byType(HoldToConfirmButton);
      final fullWidth = tester.getSize(buttonFinder).width;

      final gesture = await tester.startGesture(tester.getCenter(buttonFinder));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 1500));

      final fillFinder = find.byKey(const ValueKey('hold_to_confirm_fill_layer'));
      expect(fillFinder, findsOneWidget);
      final fillBox = tester.widget<FractionallySizedBox>(fillFinder);
      final fillWidth = tester.getSize(fillFinder).width;
      expect(fillBox.widthFactor, greaterThan(0.0));
      expect(fillBox.widthFactor, lessThan(1.0));
      expect(fillWidth, greaterThan(0.0));
      expect(fillWidth, lessThan(fullWidth));
      expect(triggered, isFalse);

      await gesture.up();
      await tester.pumpAndSettle();
    });
  });

  group('Ergonomi Gelombang 1 — Tugas 4 (Inset atas banner terukur)', () {
    testWidgets('ergonomi_banner_kunci_tidak_menutup_pesan', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 568));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bannerKey = GlobalKey();
      const baseTop = kToolbarHeight + 6.0;
      double measuredBannerHeight = 0.0;
      bool showBanner = false;

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 568),
              textScaler: TextScaler.linear(2.0),
            ),
            child: StatefulBuilder(
              builder: (context, setState) {
                void measure() {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    final h = showBanner
                        ? ((bannerKey.currentContext?.findRenderObject()
                                    as RenderBox?)
                                ?.size
                                .height ??
                            0.0)
                        : 0.0;
                    if ((h - measuredBannerHeight).abs() > 0.5) {
                      setState(() => measuredBannerHeight = h);
                    }
                  });
                }

                measure();
                final topAreaHeight = baseTop + measuredBannerHeight;
                return Scaffold(
                  body: Stack(
                    children: [
                      ListView(
                        padding: EdgeInsets.only(top: topAreaHeight),
                        children: const [
                          Text(
                            'Pesan teratas',
                            key: ValueKey('first_chat_message'),
                          ),
                        ],
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(height: baseTop),
                            if (showBanner)
                              Container(
                                key: bannerKey,
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                color: Colors.amber,
                                child: const Text(
                                  'Kunci identitas kontak ini berubah. Ketuk untuk verifikasi ulang sebelum melanjutkan.',
                                ),
                              ),
                          ],
                        ),
                      ),
                      Positioned(
                        bottom: 16,
                        right: 16,
                        child: ElevatedButton(
                          onPressed: () => setState(() => showBanner = true),
                          child: const Text('Tampilkan Banner'),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // Tanpa banner: inset == baseTop
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('first_chat_message'))).dy,
        closeTo(baseTop, 0.5),
      );

      // Tampilkan banner kunci multi-baris pada skala 2.0x
      await tester.tap(find.text('Tampilkan Banner'));
      await tester.pump();
      await tester.pump();

      final bannerBottom = tester.getBottomLeft(find.byKey(bannerKey)).dy;
      final firstMsgTop =
          tester.getTopLeft(find.byKey(const ValueKey('first_chat_message'))).dy;
      expect(bannerBottom, greaterThan(baseTop + 64.0)); // Bukti multi-baris > 64dp
      expect(firstMsgTop, greaterThanOrEqualTo(bannerBottom - 0.5));
      expect(tester.takeException(), isNull);
    });
  });

  group('Ergonomi Gelombang 1 — Tugas 5 (Navbar 1:1)', () {
    testWidgets('ergonomi_navbar_1banding1_sempit', (tester) async {
      const navItems = [
        MekaarNavItem(
          label: 'Obrolan',
          inactiveIcon: Icons.chat_bubble_outline,
          activeIcon: Icons.chat_bubble,
        ),
        MekaarNavItem(
          label: 'Kontak',
          inactiveIcon: Icons.people_outline,
          activeIcon: Icons.people,
        ),
        MekaarNavItem(
          label: 'Peta',
          inactiveIcon: Icons.map_outlined,
          activeIcon: Icons.map,
        ),
        MekaarNavItem(
          label: 'Pengaturan',
          inactiveIcon: Icons.settings_outlined,
          activeIcon: Icons.settings,
        ),
      ];

      for (final screenWidth in const [320.0, 296.0, 280.0, 240.0]) {
        await tester.binding.setSurfaceSize(Size(screenWidth, 568));
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('nav_$screenWidth'),
            home: MediaQuery(
              data: MediaQueryData(size: Size(screenWidth, 568)),
              child: Scaffold(
                bottomNavigationBar: MekaarBottomNav(
                  items: navItems,
                  currentIndex: 0,
                  onTap: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final barSize = tester.getSize(
          find.byKey(const ValueKey('mekaar_bottom_nav_bar')),
        );
        final tabWidth = barSize.width / navItems.length;
        expect(tabWidth, greaterThanOrEqualTo(48.0 - 0.5));
        expect(tabWidth, closeTo(barSize.height, 0.5));

        if (screenWidth >= 312.0) {
          expect(barSize.width, closeTo(288.0, 0.5));
          expect(barSize.height, closeTo(72.0, 0.5));
        } else if (tabWidth >= 48.0) {
          expect(barSize.width, lessThanOrEqualTo(screenWidth - 24.0 + 0.5));
        }
      }
      await tester.binding.setSurfaceSize(null);
    });
  });
}
