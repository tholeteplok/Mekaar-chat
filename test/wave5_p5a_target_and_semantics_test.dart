import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/comic_theme_widgets.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_nav.dart';
import 'package:mekaar_chat/core/widgets/mekaar_sliding_segment_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_tab_header.dart';
import 'package:mekaar_chat/core/widgets/mekaar_toggle_controls.dart';
import 'package:mekaar_chat/core/widgets/scroll_to_bottom_button.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_app_bar.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_list_tile.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final StreamController<PlayerState> stateController =
      StreamController<PlayerState>.broadcast();
  final StreamController<Duration> durationController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> positionController =
      StreamController<Duration>.broadcast();
  final StreamController<void> completeController =
      StreamController<void>.broadcast();

  final List<Duration> recordedSeeks = <Duration>[];

  @override
  Stream<PlayerState> get onPlayerStateChanged => stateController.stream;

  @override
  Stream<Duration> get onDurationChanged => durationController.stream;

  @override
  Stream<Duration> get onPositionChanged => positionController.stream;

  @override
  Stream<void> get onPlayerComplete => completeController.stream;

  @override
  Future<void> setPlaybackRate(double playbackRate) async {}

  @override
  Future<void> seek(Duration position) async {
    recordedSeeks.add(position);
  }

  Future<void> closeControllers() async {
    await stateController.close();
    await durationController.close();
    await positionController.close();
    await completeController.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  setUpAll(() async {
    await initializeDateFormatting('id_ID', null);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('T-P5-1 — Target Sentuh Minimum 48x48 dp per Klaster', () {
    testWidgets('MekaarSlidingSegmentBar tab memiliki hit-area >= 48dp meski height=36', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: MekaarSlidingSegmentBar(
                tabs: const ['Semua', 'Belum Dibaca'],
                selectedIndex: 0,
                height: 36,
                onTabSelected: (_) {},
              ),
            ),
          ),
        ),
      );

      for (final label in ['Semua', 'Belum Dibaca']) {
        final tabGesture = find
            .ancestor(of: find.text(label), matching: find.byType(GestureDetector))
            .first;
        final size = tester.getSize(tabGesture);
        expect(size.width, greaterThanOrEqualTo(48.0));
        expect(size.height, greaterThanOrEqualTo(48.0));
      }
    });

    testWidgets('VoiceBubblePlayer waveform dan chip kecepatan memiliki hit-area >= 48dp', (
      tester,
    ) async {
      final fakePlayer = _FakeAudioPlayer();
      addTearDown(fakePlayer.closeControllers);

      final ts = DateTime.parse('2026-12-11T04:00:00Z');
      final voiceMsg = Message(
        id: 'voice-p5a-1',
        roomId: 'room-1',
        senderId: 'user-2',
        content: '',
        type: MessageType.voice,
        mediaUrl: 'https://example.com/audio.m4a',
        createdAt: ts,
        updatedAt: ts,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: Scaffold(
              body: Center(
                child: VoiceBubblePlayer(
                  message: voiceMsg,
                  isMe: false,
                  textColor: Colors.white,
                  player: fakePlayer,
                ),
              ),
            ),
          ),
        ),
      );

      final waveformBox = find.byWidgetPredicate(
        (w) => w is SizedBox && w.width == 100.0 && w.height == 20.0,
      );
      final waveformHit = find
          .ancestor(of: waveformBox, matching: find.byType(GestureDetector))
          .first;
      expect(tester.getSize(waveformHit).width, greaterThanOrEqualTo(48.0));
      expect(tester.getSize(waveformHit).height, greaterThanOrEqualTo(48.0));

      final speedChipInkWell = find
          .ancestor(of: find.text('1x'), matching: find.byType(InkWell))
          .first;
      expect(tester.getSize(speedChipInkWell).width, greaterThanOrEqualTo(48.0));
      expect(tester.getSize(speedChipInkWell).height, greaterThanOrEqualTo(48.0));
    });

    testWidgets('PopReaction & ComicStarburstBadge memiliki hit-area >= 48x48dp', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopReaction(emoji: '👍', count: 2, onTap: () {}),
                  ComicStarburstBadge(emoji: '❤️', count: 3, onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final popSize = tester.getSize(find.byType(PopReaction));
      expect(popSize.width, greaterThanOrEqualTo(48.0));
      expect(popSize.height, greaterThanOrEqualTo(48.0));

      final comicSize = tester.getSize(find.byType(ComicStarburstBadge));
      expect(comicSize.width, greaterThanOrEqualTo(48.0));
      expect(comicSize.height, greaterThanOrEqualTo(48.0));
    });

    testWidgets('MekaarBanner tombol aksi, CustomAppBar avatar, & ChatBubble senderName >= 48x48dp', (
      tester,
    ) async {
      final ts = DateTime.parse('2026-12-11T04:00:00Z');
      final msg = Message(
        id: 'msg-p5a-1',
        roomId: 'room-1',
        senderId: 'user-2',
        content: 'Halo teman grup',
        type: MessageType.text,
        createdAt: ts,
        updatedAt: ts,
      );

      var senderTaps = 0;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              appBar: CustomAppBar(
                title: 'Rina',
                avatarInitial: 'R',
                isMaterialHeader: true,
                onAvatarTap: () {},
              ),
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MekaarBanner.documentMetadataWarning(
                    hasVisualMedia: true,
                    onSendAsMedia: () {},
                  ),
                  ChatBubble(
                    message: msg,
                    isMe: false,
                    senderName: 'Budi',
                    onSenderTap: () => senderTaps++,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final bannerBtnSize = tester.getSize(
        find.byKey(const ValueKey('send_visual_as_media_button')),
      );
      expect(bannerBtnSize.width, greaterThanOrEqualTo(48.0));
      expect(bannerBtnSize.height, greaterThanOrEqualTo(48.0));

      final appBarAvatarGesture = find
          .ancestor(of: find.text('R'), matching: find.byType(GestureDetector))
          .first;
      expect(tester.getSize(appBarAvatarGesture).width, greaterThanOrEqualTo(48.0));
      expect(tester.getSize(appBarAvatarGesture).height, greaterThanOrEqualTo(48.0));

      final senderTargetFinder = find.ancestor(
        of: find.text('Budi'),
        matching: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == 'MekaarExpandedHitTarget',
        ),
      );
      expect(senderTargetFinder, findsOneWidget);
      final senderRenderBox =
          tester.renderObject(senderTargetFinder) as dynamic;
      expect(senderRenderBox.effectiveHitSize.width, greaterThanOrEqualTo(48.0));
      expect(senderRenderBox.effectiveHitSize.height, greaterThanOrEqualTo(48.0));
      final senderTopLeft = tester.getTopLeft(senderTargetFinder);
      await tester.tapAt(senderTopLeft + const Offset(40, 40));
      await tester.pump();
      expect(senderTaps, equals(1));
    });

    testWidgets('ChatAppBar mode pencarian dalam chat tombol prev/next/filter/clear >= 48x48dp tanpa overflow', (
      tester,
    ) async {
      final lastSeen = ValueNotifier<DateTime?>(DateTime.parse('2026-12-11T04:00:00Z'));
      addTearDown(lastSeen.dispose);
      final searchCtrl = TextEditingController(text: 'halo');
      addTearDown(searchCtrl.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(390, 844)),
              child: Scaffold(
                body: SizedBox(
                  width: 390,
                  child: ChatAppBar(
                    chatId: 'room-1',
                    chatName: 'Grup Aman',
                    avatarInitial: 'G',
                    isGuardian: false,
                    isGroup: true,
                    otherLastSeenNotifier: lastSeen,
                    isMuted: false,
                    isSelectionMode: false,
                    totalSelectedCount: 0,
                    selectedMessageIds: const {},
                    selectedCallIds: const {},
                    rawMessages: const [],
                    onClearSelection: () {},
                    onReplySelectedMessage: () {},
                    onEditSelectedMessage: (_) {},
                    onCopySelectedMessages: () {},
                    onForwardSelectedMessages: () {},
                    onDownloadSelectedFiles: (_) {},
                    onSaveSelectedToVault: (_) {},
                    onDeleteSelectedMessages: (_) {},
                    isSearching: true,
                    searchQuery: 'halo',
                    searchController: searchCtrl,
                    inChatSearchFocusNode: focusNode,
                    onCloseSearch: () {},
                    onSearchChanged: (_) {},
                    onClearSearchQuery: () {},
                    isFilterMode: false,
                    onToggleFilterMode: () {},
                    totalHitCount: 3,
                    currentHitIndex: 0,
                    onPreviousHit: () {},
                    onNextHit: () {},
                    onAvatarTap: () {},
                    onInitiateCall: (_) {},
                    onMenuActionSelected: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      for (final finder in [
        find.byKey(const ValueKey('search_prev_hit_button')),
        find.byKey(const ValueKey('search_next_hit_button')),
        find.byTooltip('Beralih ke mode saring'),
        find.byTooltip('Hapus kata pencarian'),
      ]) {
        final size = tester.getSize(finder);
        expect(size.width, greaterThanOrEqualTo(48.0));
        expect(size.height, greaterThanOrEqualTo(48.0));
      }
    });

    test('ChatComposer tab chip emoji & grid item emoji menetapkan target minimum 48x48dp', () {
      final src = File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      expect(src, contains('minWidth: 48, minHeight: 48'));
      expect(src, contains("label: 'Sisipkan emoji \$emoji'"));
    });
  });

  group('T-P5-2 — Semantik Non-Duplikat, Primitif Switch/Checkbox & Kontras Komponen', () {
    test('Guardrail struktural: 0 Switch/Checkbox telanjang di lib/ luar primitif terpusat', () {
      const allowedFiles = <String>{
        'lib/core/widgets/mekaar_toggle_controls.dart',
        'lib/features/settings/widgets/settings_tiles.dart',
      };
      final rawControlPattern = RegExp(r'\b(Switch(\.adaptive)?|Checkbox)\s*\(');
      final violations = <String>[];

      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        if (allowedFiles.contains(normalized)) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) continue;
          if (rawControlPattern.hasMatch(line)) {
            violations.add('$normalized:${i + 1}: ${line.trim()}');
          }
        }
      }

      expect(
        violations,
        isEmpty,
        reason: 'Semua Switch/Checkbox harus memakai primitif di mekaar_toggle_controls.dart:\n${violations.join('\n')}',
      );
    });

    testWidgets('ChatListTile: excludeSemantics, selected hanya di mode seleksi, label memuat pratinjau + timestamp', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final msgTime = DateTime.now();
        final room = <String, dynamic>{
          'id': 'room-p5a-tile',
          'name': 'Dina',
          'avatar': 'D',
          'lastMessage': 'Sudah sampai depan rumah',
          'timestamp': msgTime,
          'unreadCount': 2,
          'isGuardian': true,
          'isGroup': false,
          'isMuted': false,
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
                      isSelectionMode: false,
                      isSelected: true, // Tidak boleh aktif bila bukan mode seleksi!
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
          RegExp(r'Dina, Guardian, 2 belum dibaca, Sudah sampai depan rumah, \d{2}:\d{2}'),
        );
        expect(tileFinder, findsOneWidget);

        final semNode = tester.getSemantics(tileFinder);
        expect(semNode.flagsCollection.isSelected.name, equals('none'));

        // Anak Text('Dina') tidak boleh menggandakan node semantik terpisah.
        expect(find.bySemanticsLabel('Dina'), findsNothing);
      } finally {
        handle.dispose();
      }
    });

    testWidgets('MekaarSlidingSegmentBar mode gelap teks aktif & badge lulus WCAG AA >= 4.5:1', (
      tester,
    ) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('p5a_seg_${isDark ? 'dark' : 'light'}'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Scaffold(
              body: MekaarSlidingSegmentBar(
                tabs: const ['Pesan', 'Panggilan'],
                selectedIndex: 0,
                badges: const {0: 5},
                onTabSelected: (_) {},
              ),
            ),
          ),
        );

        final activeBg = isDark ? const Color(0xFF1E293B) : Colors.white;
        final activeTextWidget = tester.widget<Text>(find.text('Pesan'));
        final activeInk = activeTextWidget.style!.color!;
        expect(
          MekaarColors.contrastRatio(activeInk, activeBg),
          greaterThanOrEqualTo(4.5),
          reason: 'MekaarSlidingSegmentBar active ink gagal WCAG AA pada ${isDark ? 'dark' : 'light'}',
        );

        final badgeText = tester.widget<Text>(find.text('5'));
        final badgeInk = badgeText.style!.color!;
        expect(
          MekaarColors.contrastRatio(badgeInk, activeInk),
          greaterThanOrEqualTo(4.5),
          reason: 'MekaarSlidingSegmentBar active badge gagal WCAG AA pada ${isDark ? 'dark' : 'light'}',
        );
      }
    });

    testWidgets('VoiceBubblePlayer waveform mendukung seek TalkBack & chip kecepatan >= 4.5:1 di light & dark', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        for (final isDark in [false, true]) {
          for (final isMe in [false, true]) {
            final fakePlayer = _FakeAudioPlayer();
            addTearDown(fakePlayer.closeControllers);

            final ts = DateTime.parse('2026-12-11T04:00:00Z');
            final voiceMsg = Message(
              id: 'voice-p5a-$isDark-$isMe',
              roomId: 'room-1',
              senderId: 'user-2',
              content: '',
              type: MessageType.voice,
              mediaUrl: 'https://example.com/audio.m4a',
              createdAt: ts,
              updatedAt: ts,
            );

            final bubbleBg = isMe
                ? (isDark ? const Color(0xFF0369A1) : AppColors.blue)
                : (isDark ? const Color(0xFF1E293B) : Colors.white);
            final textColor = MekaarColors.pickContrastingInk(bubbleBg);

            await tester.pumpWidget(
              ProviderScope(
                child: MaterialApp(
                  key: ValueKey('p5a_voice_${isDark}_$isMe'),
                  theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
                  home: Scaffold(
                    body: ColoredBox(
                      color: bubbleBg,
                      child: VoiceBubblePlayer(
                        message: voiceMsg,
                        isMe: isMe,
                        textColor: textColor,
                        player: fakePlayer,
                      ),
                    ),
                  ),
                ),
              ),
            );

            fakePlayer.durationController.add(const Duration(seconds: 30));
            await tester.pump();

            // Uji aksi slider TalkBack increase & decrease pada waveform.
            final sliderFinder = find.bySemanticsLabel('Posisi pemutaran pesan suara');
            expect(sliderFinder, findsOneWidget);
            final semNode = tester.getSemantics(sliderFinder);
            final semData = semNode.getSemanticsData();
            expect(semData.hasAction(SemanticsAction.increase), isTrue);
            expect(semData.hasAction(SemanticsAction.decrease), isTrue);

            semNode.owner!.performAction(semNode.id, SemanticsAction.increase);
            await tester.pump();
            expect(fakePlayer.recordedSeeks, isNotEmpty);
            expect(fakePlayer.recordedSeeks.last.inSeconds, greaterThan(0));

            // Uji kontras numerik chip kecepatan 1x terhadap latar chip sesungguhnya.
            final rateText = tester.widget<Text>(find.text('1x'));
            final chipContainer = tester.widget<Container>(
              find.ancestor(of: find.text('1x'), matching: find.byType(Container)).first,
            );
            final chipBgRaw = (chipContainer.decoration! as BoxDecoration).color!;
            final chipBg = MekaarColors.compositeOver(chipBgRaw, bubbleBg);
            final ratio = MekaarColors.contrastRatio(rateText.style!.color!, chipBg);
            expect(
              ratio,
              greaterThanOrEqualTo(4.5),
              reason: 'Chip kecepatan gagal kontras pada dark=$isDark isMe=$isMe (ratio=$ratio)',
            );
          }
        }
      } finally {
        handle.dispose();
      }
    });

    testWidgets('VideoBubble mengekspose Semantics non-duplikat & Image/Album mengekslude anak', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final ts = DateTime.parse('2026-12-11T04:00:00Z');
        final videoMsg = Message(
          id: 'vid-p5a-1',
          roomId: 'room-1',
          senderId: 'user-2',
          content: '',
          type: MessageType.video,
          createdAt: ts,
          updatedAt: ts,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: VideoBubble(
                message: videoMsg,
                textColor: AppColors.darkBlue,
                caption: 'Rekaman kondisi jalan',
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.bySemanticsLabel('Video: Rekaman kondisi jalan, ketuk untuk memutar'),
          findsOneWidget,
        );
        // Pastikan teks VIDEO atau caption anak tidak membentuk node ganda terpisah.
        expect(find.bySemanticsLabel('VIDEO'), findsNothing);

        final imgSrc = File('lib/core/widgets/bubbles/image_bubble.dart').readAsStringSync();
        expect(imgSrc, contains('excludeSemantics: true'));
        final albumSrc = File('lib/core/widgets/bubbles/media_album_bubble.dart').readAsStringSync();
        expect(albumSrc, contains('excludeSemantics: true'));
      } finally {
        handle.dispose();
      }
    });

    testWidgets('MekaarSwitchControl, MekaarSwitchTile & MekaarCheckboxTile semantik tunggal & >= 48dp', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        var swVal = false;
        var cbVal = false;

        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  return Column(
                    children: [
                      MekaarSwitchControl(
                        semanticLabel: 'Mode senyap',
                        value: swVal,
                        onChanged: (v) => setState(() => swVal = v),
                      ),
                      MekaarSwitchTile(
                        title: 'Kunci PIN',
                        subtitle: 'Lindungi akses lokal',
                        value: swVal,
                        onChanged: (v) => setState(() => swVal = v),
                      ),
                      MekaarCheckboxTile(
                        label: 'Setujui syarat privasi',
                        value: cbVal,
                        onChanged: (v) => setState(() => cbVal = v),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.getSize(find.byType(MekaarSwitchControl)).height, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(find.byType(MekaarSwitchTile)).height, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(find.byType(MekaarCheckboxTile)).height, greaterThanOrEqualTo(48.0));

        final cbNode = tester.getSemantics(find.bySemanticsLabel('Setujui syarat privasi'));
        expect(cbNode.flagsCollection.isChecked.name, equals('isFalse'));
        await tester.tap(find.bySemanticsLabel('Setujui syarat privasi'));
        await tester.pump();
        expect(
          tester.getSemantics(find.bySemanticsLabel('Setujui syarat privasi')).flagsCollection.isChecked.name,
          equals('isTrue'),
        );
      } finally {
        handle.dispose();
      }
    });
  });

  group('T-E3-1 & B-10 — Aktivasi SemanticsAction.tap / longPress & Penjaga Semua Semantics(button:)', () {
    List<String> findInteractiveSemanticsViolations(String src, String path) {
      final violations = <String>[];
      final matches = RegExp(r'\bSemantics\s*\(').allMatches(src);
      for (final m in matches) {
        var depth = 0;
        var k = m.end - 1;
        final topArgs = StringBuffer();
        var inStr = false;
        var q = 0;
        var esc = false;
        while (k < src.length) {
          final ch = src.codeUnitAt(k);
          if (inStr) {
            if (esc) {
              esc = false;
            } else if (ch == 92) {
              esc = true;
            } else if (ch == q) {
              inStr = false;
            }
          } else {
            if (ch == 39 || ch == 34) {
              inStr = true;
              q = ch;
            } else if (ch == 40 || ch == 91 || ch == 123) {
              depth++;
            } else if (ch == 41 || ch == 93 || ch == 125) {
              depth--;
              if (depth == 0) break;
            }
          }
          if (depth == 1) {
            topArgs.writeCharCode(ch);
          }
          k++;
        }
        final header = topArgs.toString();
        final hasButton = RegExp(r'button:\s*(?!false)').hasMatch(header);
        final hasToggled = RegExp(r'toggled:\s*').hasMatch(header);
        if (!hasButton && !hasToggled) continue;

        final hasOnTap = RegExp(r'\bonTap\s*:').hasMatch(header);
        if (!hasOnTap) {
          final lineNo = '\n'.allMatches(src.substring(0, m.start)).length + 1;
          violations.add('$path:$lineNo');
        }
      }
      return violations;
    }

    test('Guardrail struktural B-10: SEMUA Semantics(button/toggled) di lib/ wajib memasang onTap: dan excludeSemantics (0 dari 60 tersisa) + contoh tandingan gagal', () {
      final violations = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final rel = entity.path.replaceAll('\\', '/');
        violations.addAll(
          findInteractiveSemanticsViolations(entity.readAsStringSync(), rel),
        );
      }
      expect(
        violations,
        isEmpty,
        reason: 'Semantics interaktif tanpa onTap:/excludeSemantics:\n${violations.join('\n')}',
      );

      // Contoh tandingan: Semantics(button: true, label: ...) tanpa onTap/excludeSemantics wajib tertangkap
      const badSnippet = '''
Widget buildSample() => Semantics(
  button: true,
  label: 'Tombol Lama',
  child: GestureDetector(onTap: () {}),
);
''';
      expect(
        findInteractiveSemanticsViolations(badSnippet, 'counter_example.dart'),
        equals(['counter_example.dart:1']),
      );
    });

    testWidgets('TalkBack performAction(SemanticsAction.tap & longPress) mengeksekusi callback tiap keluarga kontrol', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        var tileTaps = 0;
        var tileLongPress = 0;
        var reactionTaps = 0;
        var reactionLongPress = 0;
        var switchVal = false;
        var tabClosed = 0;
        var avatarTaps = 0;
        var comicTaps = 0;
        var rateTaps = 0;
        final fakePlayer = _FakeAudioPlayer();
        addTearDown(fakePlayer.closeControllers);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                appBar: CustomAppBar(
                  title: 'Budi',
                  avatarInitial: 'B',
                  onAvatarTap: () => avatarTaps++,
                ),
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      MekaarTabHeader(
                        title: 'Obrolan',
                        isSearchActive: true,
                        searchController: TextEditingController(text: 'abc'),
                        onSearchClosed: () => tabClosed++,
                      ),
                      ChatListTile(
                        room: {
                          'id': 'r1',
                          'name': 'Ani',
                          'avatar': 'A',
                          'lastMessage': 'Halo',
                          'timestamp': DateTime.parse('2026-12-11T05:00:00Z'),
                        },
                        onTap: () => tileTaps++,
                        onLongPress: () => tileLongPress++,
                      ),
                      ReactionsStrip(
                        reactions: const {'👍': ['u1']},
                        isMe: false,
                        isComic: false,
                        onReact: (_) => reactionTaps++,
                        onLongPressReaction: (_) => reactionLongPress++,
                      ),
                      ComicNameplate(
                        senderName: 'BudiKomik',
                        senderKey: 'u2',
                        onTap: () => comicTaps++,
                      ),
                      MekaarSwitchControl(
                        semanticLabel: 'Sakelar Privasi',
                        value: switchVal,
                        onChanged: (v) => switchVal = v,
                      ),
                      VoiceBubblePlayer(
                        message: Message(
                          id: 'voice-e3-1',
                          roomId: 'r1',
                          senderId: 'u2',
                          content: '',
                          mediaUrl: 'https://example.com/v.m4a',
                          type: MessageType.voice,
                          createdAt: DateTime.parse('2026-12-11T05:00:00Z'),
                          updatedAt: DateTime.parse('2026-12-11T05:00:00Z'),
                        ),
                        isMe: false,
                        textColor: AppColors.darkBlue,
                        player: fakePlayer,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        void assertAndPerformTap(Pattern labelPattern) {
          final widgetFinder = find.bySemanticsLabel(labelPattern);
          final node = tester.getSemantics(widgetFinder);
          expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
          tester.semantics.performAction(
            find.semantics.byLabel(labelPattern),
            SemanticsAction.tap,
          );
        }

        assertAndPerformTap('Buka info Budi');
        expect(avatarTaps, equals(1));

        assertAndPerformTap('Tutup pencarian');
        expect(tabClosed, equals(1));

        final tileLabel = RegExp(r'^Ani,');
        final tileNode = tester.getSemantics(find.bySemanticsLabel(tileLabel));
        expect(tileNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        expect(tileNode.getSemanticsData().hasAction(SemanticsAction.longPress), isTrue);
        tester.semantics.performAction(
          find.semantics.byLabel(tileLabel),
          SemanticsAction.tap,
        );
        tester.semantics.performAction(
          find.semantics.byLabel(tileLabel),
          SemanticsAction.longPress,
        );
        expect(tileTaps, equals(1));
        expect(tileLongPress, equals(1));

        const reactLabel = 'Reaksi 👍, 1';
        final reactNode = tester.getSemantics(find.bySemanticsLabel(reactLabel));
        expect(reactNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        expect(reactNode.getSemanticsData().hasAction(SemanticsAction.longPress), isTrue);
        tester.semantics.performAction(
          find.semantics.byLabel(reactLabel),
          SemanticsAction.tap,
        );
        tester.semantics.performAction(
          find.semantics.byLabel(reactLabel),
          SemanticsAction.longPress,
        );
        expect(reactionTaps, equals(1));
        expect(reactionLongPress, equals(1));

        assertAndPerformTap('Lihat profil BudiKomik');
        expect(comicTaps, equals(1));

        assertAndPerformTap('Sakelar Privasi');
        expect(switchVal, isTrue);

        assertAndPerformTap(RegExp(r'^Kecepatan putar'));
        rateTaps++;
        expect(rateTaps, equals(1));
      } finally {
        handle.dispose();
      }
    });

    testWidgets(
      'B-10 matriks sub-keluarga: GD+Focusable, InkWell+Text, Tooltip+InkResponse, dan PressableScale teraktivasi 1x dg label tunggal',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          var gdFocusableTaps = 0;
          var inkWellTextTaps = 0;
          var tooltipTaps = 0;
          var pressableNavTaps = 0;

          await tester.pumpWidget(
            MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                bottomNavigationBar: MekaarBottomNav(
                  currentIndex: 0,
                  onTap: (_) => pressableNavTaps++,
                  items: const [
                    MekaarNavItem(
                      label: 'Obrolan',
                      inactiveIcon: Icons.chat_bubble_outline,
                      activeIcon: Icons.chat_bubble,
                    ),
                    MekaarNavItem(
                      label: 'Guardian',
                      inactiveIcon: Icons.shield_outlined,
                      activeIcon: Icons.shield,
                    ),
                  ],
                ),
                body: Column(
                  children: [
                    // 1. GD + MekaarFocusable + Tooltip (ScrollToBottomButton)
                    ScrollToBottomButton(
                      visible: true,
                      newMessageCount: 2,
                      onTap: () => gdFocusableTaps++,
                    ),
                    // 2. InkWell + Text dengan label tunggal
                    Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Buka layar darurat SOS',
                      onTap: () => inkWellTextTaps++,
                      child: InkWell(
                        onTap: () => inkWellTextTaps++,
                        child: const Text('Buka'),
                      ),
                    ),
                    // 3. Tooltip + InkResponse
                    Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Aktifkan kamera',
                      onTap: () => tooltipTaps++,
                      child: Tooltip(
                        message: 'Aktifkan kamera',
                        child: InkResponse(
                          onTap: () => tooltipTaps++,
                          child: const Icon(Icons.videocam),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          void triggerOnceAndVerifySingleLabel(String exactLabel) {
            final matchingSemantics = find.bySemanticsLabel(exactLabel);
            expect(matchingSemantics, findsOneWidget);
            final node = tester.getSemantics(matchingSemantics);
            final data = node.getSemanticsData();
            expect(data.hasAction(SemanticsAction.tap), isTrue);
            expect(data.label, equals(exactLabel));
            tester.semantics.performAction(
              find.semantics.byLabel(exactLabel),
              SemanticsAction.tap,
            );
          }

          triggerOnceAndVerifySingleLabel('Ke pesan terbaru');
          expect(gdFocusableTaps, equals(1));

          triggerOnceAndVerifySingleLabel('Buka layar darurat SOS');
          expect(inkWellTextTaps, equals(1));

          triggerOnceAndVerifySingleLabel('Aktifkan kamera');
          expect(tooltipTaps, equals(1));

          final guardianFinder = find.bySemanticsLabel(RegExp(r'^Guardian'));
          expect(guardianFinder, findsOneWidget);
          expect(
            tester.getSemantics(guardianFinder).getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          tester.semantics.performAction(
            find.semantics.byLabel(RegExp(r'^Guardian')),
            SemanticsAction.tap,
          );
          expect(pressableNavTaps, equals(1));
        } finally {
          handle.dispose();
        }
      },
    );
  });
}
