import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/video_file_detector.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_screen.dart';

class FakeVideoPlaybackAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  bool disposed = false;
  int playCalls = 0;
  int pauseCalls = 0;
  final List<Duration> seekHistory = <Duration>[];
  final List<double> speedHistory = <double>[];

  FakeVideoPlaybackAdapter({
    Duration duration = const Duration(seconds: 45),
    double aspectRatio = 16 / 9,
  }) : super(
         MekaarVideoPlaybackState(
           isInitialized: false,
           hasFirstFrame: false,
           isPlaying: false,
           position: Duration.zero,
           duration: duration,
           aspectRatio: aspectRatio,
         ),
       );

  @override
  Future<void> initialize() async {
    value = value.copyWith(isInitialized: true, hasFirstFrame: true);
  }

  @override
  Future<void> play() async {
    playCalls++;
    value = value.copyWith(isPlaying: true, hasFirstFrame: true);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    seekHistory.add(position);
    value = value.copyWith(position: position);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    speedHistory.add(speed);
    value = value.copyWith(playbackSpeed: speed);
  }

  @override
  Widget buildVideoView(BuildContext context) {
    return Container(
      key: const Key('fake_video_surface'),
      color: Colors.black87,
    );
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

void main() {
  group('P1 — Pemutar Video Internal Mekaar', () {
    test('VideoFileDetector membedakan berkas video dan dokumen umum', () {
      expect(VideoFileDetector.isVideo(mimeType: 'video/mp4'), isTrue);
      expect(VideoFileDetector.isVideo(fileName: 'rekaman.MOV'), isTrue);
      expect(VideoFileDetector.isVideo(path: '/tmp/clip.mkv'), isTrue);
      expect(VideoFileDetector.isVideo(mimeType: 'application/pdf', fileName: 'surat.pdf'), isFalse);
      expect(VideoFileDetector.isVideo(fileName: 'catatan.docx'), isFalse);
    });

    testWidgets(
      'Kontrol kustom: putar/jeda >=56dp di kanan, target >=48dp, seek, kecepatan, durasi pendek/panjang, tanpa ekspor',
      (tester) async {
        late FakeVideoPlaybackAdapter adapter;
        final dummyFile = File('dummy_short.mp4');

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: MekaarVideoPlayerScreen(
                file: dummyFile,
                kind: VideoPlaybackKind.regular,
                title: 'Klip Uji',
                adapterFactory: (_) {
                  adapter = FakeVideoPlaybackAdapter(
                    duration: const Duration(hours: 1, minutes: 23, seconds: 45),
                    aspectRatio: 16 / 9,
                  );
                  return adapter;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Durasi panjang terformat hh:mm:ss
        expect(find.text('00:00 / 1:23:45'), findsOneWidget);

        // Tidak ada tombol ekspor/bagikan/unduh
        expect(find.textContaining('Bagikan'), findsNothing);
        expect(find.textContaining('Ekspor'), findsNothing);
        expect(find.textContaining('Unduh'), findsNothing);
        expect(find.byTooltip('Bagikan'), findsNothing);

        // Target sentuh minimal >=48dp dan kontrol utama Putar/Jeda >=56dp
        final playSize = tester.getSize(find.byKey(const Key('video_player_play_pause_btn')));
        final speedSize = tester.getSize(find.byKey(const Key('video_player_speed_btn')));
        final fsSize = tester.getSize(find.byKey(const Key('video_player_fullscreen_btn')));
        final backSize = tester.getSize(find.byKey(const Key('video_player_back_btn')));
        expect(playSize.width, greaterThanOrEqualTo(56));
        expect(playSize.height, greaterThanOrEqualTo(56));
        expect(speedSize.width, greaterThanOrEqualTo(48));
        expect(speedSize.height, greaterThanOrEqualTo(48));
        expect(fsSize.width, greaterThanOrEqualTo(48));
        expect(fsSize.height, greaterThanOrEqualTo(48));
        expect(backSize.width, greaterThanOrEqualTo(48));
        expect(backSize.height, greaterThanOrEqualTo(48));

        // Ergonomi jempol kanan: Putar/Jeda di sebelah kanan kecepatan & layar penuh
        final playCenter = tester.getCenter(find.byKey(const Key('video_player_play_pause_btn')));
        final fsCenter = tester.getCenter(find.byKey(const Key('video_player_fullscreen_btn')));
        final durationCenter = tester.getCenter(find.byKey(const Key('video_player_duration_text')));
        expect(playCenter.dx, greaterThan(fsCenter.dx));
        expect(fsCenter.dx, greaterThan(durationCenter.dx));

        // Toggle Putar -> Jeda -> Putar
        expect(adapter.value.isPlaying, isTrue);
        await tester.tap(find.byKey(const Key('video_player_play_pause_btn')));
        await tester.pump();
        expect(adapter.value.isPlaying, isFalse);
        await tester.tap(find.byKey(const Key('video_player_play_pause_btn')));
        await tester.pump();
        expect(adapter.value.isPlaying, isTrue);

        // Siklus kecepatan 1x -> 1.25x -> 1.5x -> 2x -> 0.5x
        await tester.tap(find.byKey(const Key('video_player_speed_btn')));
        await tester.pump();
        expect(adapter.value.playbackSpeed, 1.25);
        await tester.tap(find.byKey(const Key('video_player_speed_btn')));
        await tester.pump();
        expect(adapter.value.playbackSpeed, 1.5);
        await tester.tap(find.byKey(const Key('video_player_speed_btn')));
        await tester.pump();
        expect(adapter.value.playbackSpeed, 2.0);
        await tester.tap(find.byKey(const Key('video_player_speed_btn')));
        await tester.pump();
        expect(adapter.value.playbackSpeed, 0.5);

        // Seek ke tengah video
        final slider = find.byKey(const Key('video_player_seek_slider'));
        await tester.drag(slider, const Offset(100, 0));
        await tester.pump();
        expect(adapter.seekHistory, isNotEmpty);

        // Toggle fullscreen
        await tester.tap(find.byKey(const Key('video_player_fullscreen_btn')));
        await tester.pump();
        expect(find.bySemanticsLabel('Keluar layar penuh'), findsOneWidget);
      },
    );

    testWidgets(
      'Video pendek potret (9:16) & skala teks 2.0x pada lebar 360dp tidak overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(360, 640),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: MekaarVideoPlayerScreen(
                  file: File('portrait_short.mp4'),
                  kind: VideoPlaybackKind.regular,
                  caption: 'Video pendek potret dengan teks skala besar',
                  adapterFactory: (_) => FakeVideoPlaybackAdapter(
                    duration: const Duration(seconds: 12),
                    aspectRatio: 9 / 16,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('00:00 / 00:12'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    test('Grep struktural: 0 jalur video chat/grup/vault memanggil openFileWithChooser', () {
      final videoBubble = File('lib/core/widgets/bubbles/video_bubble.dart').readAsStringSync();
      expect(videoBubble.contains('openFileWithChooser'), isFalse);
      expect(videoBubble.contains('MekaarVideoPlayerScreen.open'), isTrue);

      final vaultScreen = File('lib/features/chat/screens/vault_screen.dart').readAsStringSync();
      final videoCaseMatch = RegExp(
        r'case VaultFileType\.video:([\s\S]*?)case VaultFileType\.document:',
      ).firstMatch(vaultScreen);
      expect(videoCaseMatch, isNotNull);
      expect(videoCaseMatch!.group(1), contains('_openVideoViewer(item)'));
      expect(videoCaseMatch.group(1), isNot(contains('_openExternalFile')));

      final groupDetails = File('lib/features/chat/screens/group_details_screen.dart').readAsStringSync();
      final mediaGridMatch = RegExp(
        r'if \(isVideo\) \{([\s\S]*?)\} else \{',
      ).firstMatch(groupDetails);
      expect(mediaGridMatch, isNotNull);
      expect(
        mediaGridMatch!.group(1),
        contains('_openGroupVideoWithLifecycle'),
      );
      expect(groupDetails, contains('MekaarVideoPlayerScreen.open'));
      expect(mediaGridMatch.group(1), isNot(contains('openFileWithChooser')));

      final fileBubble = File('lib/core/widgets/bubbles/file_bubble_card.dart').readAsStringSync();
      expect(fileBubble.contains('VideoFileDetector.isVideo'), isTrue);
      expect(fileBubble.contains('MekaarVideoPlayerScreen.open'), isTrue);
    });
  });
}
