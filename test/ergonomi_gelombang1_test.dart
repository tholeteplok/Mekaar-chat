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
}
