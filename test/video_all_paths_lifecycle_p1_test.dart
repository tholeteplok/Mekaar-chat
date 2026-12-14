import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/bubbles/file_bubble_card.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:mekaar_chat/features/chat/screens/group_details_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _P1PathVideoAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  bool disposed = false;

  _P1PathVideoAdapter()
      : super(
          const MekaarVideoPlaybackState(
            isInitialized: false,
            hasFirstFrame: false,
            duration: Duration(seconds: 20),
            aspectRatio: 16 / 9,
          ),
        );

  @override
  Future<void> initialize() async {
    value = value.copyWith(isInitialized: true, hasFirstFrame: true);
  }

  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true, hasFirstFrame: true);
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    value = value.copyWith(position: position);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    value = value.copyWith(playbackSpeed: speed);
  }

  @override
  Widget buildVideoView(BuildContext context) => const SizedBox.expand();

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandboxDir;
  late VideoPlaybackLifecycleService lifecycle;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    sandboxDir = await Directory.systemTemp.createTemp('mekaar_v1_paths_');
    lifecycle = VideoPlaybackLifecycleService.forTesting(
      tempDirProvider: () async => sandboxDir,
    );
  });

  tearDown(() async {
    if (await sandboxDir.exists()) {
      try {
        await sandboxDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      if (finder.evaluate().isNotEmpty) return;
    }
  }

  group('P1 (V-1) — Siklus Hidup Plaintext Semua Jalur Video', () {
    testWidgets(
      'FileBubbleCard (.mp4): tutup -> plaintext hilang; sapuan kunci -> cache hilang; appLocked saat putar -> berhenti + bersih',
      (tester) async {
        final now = DateTime.now().toUtc();
        final fileMetaJson = jsonEncode({
          'file_name': 'klip_uji.mp4',
          'file_size': 1024,
          'mime_type': 'video/mp4',
          'key': 'abc',
        });
        final msg = Message(
          id: 'file-vid-1',
          roomId: 'room-file-1',
          senderId: 'peer',
          type: MessageType.file,
          content: fileMetaJson,
          mediaUrl: 'https://example.com/klip.enc',
          createdAt: now,
          updatedAt: now,
        );

        late _P1PathVideoAdapter adapter;
        final playDir = Directory(
          '${sandboxDir.path}${Platform.pathSeparator}${VideoPlaybackLifecycleService.playbackSubdirName}',
        );
        final cacheDir = Directory(
          '${sandboxDir.path}${Platform.pathSeparator}${VideoPlaybackLifecycleService.cacheSubdirName}',
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: FileBubbleCard(
                    message: msg,
                    isMe: true,
                    textColor: Colors.white,
                    lifecycleService: lifecycle,
                    adapterFactory: (_) {
                      adapter = _P1PathVideoAdapter();
                      return adapter;
                    },
                    fileDownloaderOverride: () async {
                      final f = File('${sandboxDir.path}/dl_klip.mp4');
                      await f.writeAsBytes(utf8.encode('RAW_MP4_BYTES'));
                      return f;
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Ketuk FileBubbleCard video -> terbuka di MekaarVideoPlayerScreen
        await tester.tap(find.byType(FileBubbleCard));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('video_player_play_pause_btn')),
        );
        expect(find.byKey(const Key('video_player_play_pause_btn')), findsOneWidget);
        expect(playDir.listSync().length, 1);
        expect(cacheDir.listSync().length, 1);

        // Tutup pemutar -> plaintext ter-shred, cache terenkripsi tetap ada
        await tester.tap(find.byKey(const Key('video_player_back_btn')));
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          if (playDir.listSync().isEmpty &&
              find.byType(FileBubbleCard).evaluate().isNotEmpty) {
            break;
          }
        }
        expect(playDir.listSync(), isEmpty);
        expect(cacheDir.listSync().length, 1);

        // Buka lagi dari cache terenkripsi, lalu picu appLocked + sweepAllVideoCaches()
        await tester.tap(find.byType(FileBubbleCard));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('video_player_play_pause_btn')),
        );
        expect(playDir.listSync().length, 1);

        lifecycle.notifyInterruption(VideoInterruptionReason.appLocked);
        await tester.runAsync(() => lifecycle.sweepAllVideoCaches());
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          if (playDir.listSync().isEmpty && cacheDir.listSync().isEmpty) {
            break;
          }
        }

        expect(adapter.value.isPlaying, isFalse);
        expect(adapter.disposed, isTrue);
        expect(playDir.listSync(), isEmpty);
        expect(cacheDir.listSync(), isEmpty);
      },
    );

    testWidgets(
      'Grid/berkas grup (openGroupVideoWithLifecycle): tutup -> plaintext hilang; burnOnExit -> berhenti + cache room bersih',
      (tester) async {
        final now = DateTime.now().toUtc();
        final msg = Message(
          id: 'grp-vid-1',
          roomId: 'room-grp-1',
          senderId: 'peer',
          type: MessageType.video,
          content: '',
          createdAt: now,
          updatedAt: now,
        );

        late _P1PathVideoAdapter adapter;
        final playDir = Directory(
          '${sandboxDir.path}${Platform.pathSeparator}${VideoPlaybackLifecycleService.playbackSubdirName}',
        );
        final cacheDir = Directory(
          '${sandboxDir.path}${Platform.pathSeparator}${VideoPlaybackLifecycleService.cacheSubdirName}',
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        final f = File('${sandboxDir.path}/grp_src.mp4')
                          ..writeAsBytesSync(utf8.encode('GROUP_VIDEO'));
                        openGroupVideoWithLifecycle(
                          ctx,
                          msg: msg,
                          sourceFile: f,
                          lifecycleService: lifecycle,
                          adapterFactory: (_) {
                            adapter = _P1PathVideoAdapter();
                            return adapter;
                          },
                        );
                      },
                      child: const Text('Buka Grid Video'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Grid Video'));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('video_player_play_pause_btn')),
        );
        expect(find.byKey(const Key('video_player_play_pause_btn')), findsOneWidget);
        expect(playDir.listSync().length, 1);
        expect(cacheDir.listSync().length, 1);

        // Burn-on-exit saat grid grup sedang memutar video
        await tester.runAsync(() => lifecycle.sweepRoomCaches('room-grp-1'));
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          if (playDir.listSync().isEmpty &&
              cacheDir.listSync().isEmpty &&
              find.text('Buka Grid Video').evaluate().isNotEmpty) {
            break;
          }
        }

        expect(adapter.value.isPlaying, isFalse);
        expect(adapter.disposed, isTrue);
        expect(playDir.listSync(), isEmpty);
        expect(cacheDir.listSync(), isEmpty);
      },
    );

    test('Grep penjaga: setiap MekaarVideoPlayerScreen.open di lib/ membawa onClosed lifecycle atau pengecualian vault', () {
      final libDir = Directory('lib');
      final dartFiles = libDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();

      final violations = <String>[];
      var openCallCount = 0;

      for (final file in dartFiles) {
        final normalizedPath = file.path.replaceAll('\\', '/');
        final content = file.readAsStringSync();
        var start = 0;
        while (true) {
          final idx = content.indexOf('MekaarVideoPlayerScreen.open(', start);
          if (idx == -1) break;
          openCallCount++;

          // Ekstrak argumen panggilan sampai tanda ')' penutup seimbang
          var depth = 0;
          var end = idx + 'MekaarVideoPlayerScreen.open'.length;
          for (var i = end; i < content.length; i++) {
            final ch = content[i];
            if (ch == '(') {
              depth++;
            } else if (ch == ')') {
              depth--;
              if (depth == 0) {
                end = i + 1;
                break;
              }
            }
          }
          final callSnippet = content.substring(idx, end);
          final isVaultException = normalizedPath.endsWith('vault_screen.dart') &&
              callSnippet.contains('VideoPlaybackKind.vault') &&
              callSnippet.contains('onClosed:') &&
              callSnippet.contains('shredFile');
          final hasLifecycleOnClosed = callSnippet.contains('onClosed:') &&
              callSnippet.contains('onPlayerClosed(');

          if (!hasLifecycleOnClosed && !isVaultException) {
            violations.add('$normalizedPath @ offset $idx');
          }
          start = end;
        }
      }

      expect(openCallCount, greaterThanOrEqualTo(5));
      expect(violations, isEmpty, reason: 'Ditemukan MekaarVideoPlayerScreen.open tanpa onClosed lifecycle: $violations');
    });
  });
}
