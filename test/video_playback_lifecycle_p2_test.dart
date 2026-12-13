import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/bubbles/video_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/view_once_store.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControlledVideoAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  final bool emitFirstFrameOnInit;
  bool disposed = false;
  final List<Duration> seeks = <Duration>[];

  _ControlledVideoAdapter({this.emitFirstFrameOnInit = false})
      : super(
          const MekaarVideoPlaybackState(
            isInitialized: false,
            hasFirstFrame: false,
            duration: Duration(seconds: 30),
            aspectRatio: 16 / 9,
          ),
        );

  @override
  Future<void> initialize() async {
    value = value.copyWith(
      isInitialized: true,
      hasFirstFrame: emitFirstFrameOnInit,
    );
  }

  void triggerFirstFrame() {
    value = value.copyWith(
      isInitialized: true,
      hasFirstFrame: true,
      isPlaying: true,
    );
  }

  @override
  Future<void> play() async {
    if (emitFirstFrameOnInit) {
      value = value.copyWith(isPlaying: true, hasFirstFrame: true);
    }
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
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
    sandboxDir = await Directory.systemTemp.createTemp('mekaar_video_p2_');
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

  group('P2 — Siklus Hidup Berkas Video & Regresi View-Once', () {
    test('Regular: cache terenkripsi di sandbox, plaintext shred saat tutup, sapu saat lock/logout', () async {
      final rawSecretBytes = utf8.encode('PLAINTEXT_VIDEO_HEADER_MAGIC_123456');
      final srcFile = File('${sandboxDir.path}/raw_download.mp4');
      await srcFile.writeAsBytes(rawSecretBytes);

      final playable = await lifecycle.preparePlayableFile(
        mediaId: 'msg-reg-1',
        sourceFile: srcFile,
        kind: VideoPlaybackKind.regular,
        roomId: 'room-1',
      );

      // Plaintext sumber sudah dibersihkan; file putar ada di dalam sandbox mekaar_video_playback
      expect(await srcFile.exists(), isFalse);
      expect(playable.path, contains(VideoPlaybackLifecycleService.playbackSubdirName));
      expect(await playable.exists(), isTrue);

      // Cache terenkripsi ada di mekaar_video_cache dan TIDAK memuat plaintext mentah
      final cacheDir = await lifecycle.getCacheDir();
      final cacheFiles = cacheDir.listSync().whereType<File>().toList();
      expect(cacheFiles.length, 1);
      final encText = String.fromCharCodes(await cacheFiles.first.readAsBytes());
      expect(encText, isNot(contains('PLAINTEXT_VIDEO_HEADER_MAGIC')));

      // Tutup pemutar -> plaintext di-shred, cache terenkripsi tetap ada
      await lifecycle.onPlayerClosed(
        playbackFile: playable,
        kind: VideoPlaybackKind.regular,
      );
      expect(await playable.exists(), isFalse);
      expect(await cacheFiles.first.exists(), isTrue);

      // Buka ulang dari cache terenkripsi -> berhasil menghasilkan plaintext sementara
      final rehydrated = await lifecycle.tryDecryptCachedRegular(
        mediaId: 'msg-reg-1',
        roomId: 'room-1',
      );
      expect(rehydrated, isNotNull);
      expect(await rehydrated!.readAsBytes(), equals(rawSecretBytes));

      // Auto-lock / logout menyapu seluruh cache terenkripsi & plaintext serta zeroize kunci
      await lifecycle.sweepAllVideoCaches();
      expect(await rehydrated.exists(), isFalse);
      expect(cacheDir.listSync(), isEmpty);
      expect(
        await lifecycle.tryDecryptCachedRegular(mediaId: 'msg-reg-1'),
        isNull,
      );
    });

    test('View-Once & Vault: tidak pernah masuk cache, selalu shred saat ditutup', () async {
      for (final kind in [VideoPlaybackKind.viewOnce, VideoPlaybackKind.vault]) {
        final src = File('${sandboxDir.path}/src_${kind.name}.mp4');
        await src.writeAsBytes(utf8.encode('SENSITIVE_${kind.name}'));

        final playable = await lifecycle.preparePlayableFile(
          mediaId: 'msg-${kind.name}',
          sourceFile: src,
          kind: kind,
        );
        expect(await playable.exists(), isTrue);
        expect((await lifecycle.getCacheDir()).listSync(), isEmpty);

        await lifecycle.onPlayerClosed(playbackFile: playable, kind: kind);
        expect(await playable.exists(), isFalse);
      }
    });

    test('Crash recovery & Burn-on-Exit menyapu berkas yatim di sandbox', () async {
      final srcA = File('${sandboxDir.path}/src_a.mp4')
        ..writeAsBytesSync([1, 2, 3]);
      final playA = await lifecycle.preparePlayableFile(
        mediaId: 'msg-burn-1',
        sourceFile: srcA,
        kind: VideoPlaybackKind.regular,
        roomId: 'room-burn',
      );
      expect(await playA.exists(), isTrue);

      final sweptRoom = await lifecycle.sweepRoomCaches('room-burn');
      expect(sweptRoom, greaterThanOrEqualTo(2));
      expect(await playA.exists(), isFalse);

      // Simulasi aplikasi dibunuh tengah dekripsi (file tertinggal di playback dir)
      final playDir = await lifecycle.getPlaybackDir();
      final orphan = File('${playDir.path}/orphan_crash.mp4')
        ..writeAsBytesSync([9, 8, 7]);
      final sweptOrphan = await lifecycle.sweepOrphanedPlaybackFiles();
      expect(sweptOrphan, 1);
      expect(await orphan.exists(), isFalse);
    });

    testWidgets('view-once video tidak hilang sebelum ditonton', (tester) async {
      const msgId = 'vo-video-regression-1';
      var openedCallbackCount = 0;
      var shouldFailDownload = true;
      late _ControlledVideoAdapter adapter;

      final msg = Message(
        id: msgId,
        roomId: 'room-vo',
        senderId: 'peer-1',
        type: MessageType.video,
        content: 'media',
        mediaUrl: 'https://example.com/vo.enc',
        isViewOnce: true,
        isEncrypted: false,
        createdAt: DateTime.now().toUtc(),
        updatedAt: DateTime.now().toUtc(),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: VideoBubble(
                message: msg,
                textColor: Colors.white,
                lifecycleService: lifecycle,
                onViewOnceOpened: () => openedCallbackCount++,
                adapterFactory: (_) {
                  adapter = _ControlledVideoAdapter(emitFirstFrameOnInit: false);
                  return adapter;
                },
                mediaDownloaderOverride: () async {
                  if (shouldFailDownload) return null;
                  final f = File('${sandboxDir.path}/downloaded_vo.mp4');
                  await f.writeAsBytes([10, 20, 30, 40]);
                  return f;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // (a) Unduh gagal -> tidak boleh dianggap sudah dibuka
      await tester.tap(find.byType(VideoBubble));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(await ViewOnceStore.isViewed(msgId), isFalse);
      expect(openedCallbackCount, 0);

      // (b) Unduh sukses & pemutar terbuka tetapi frame pertama BELUM tampil
      shouldFailDownload = false;
      await tester.tap(find.byType(VideoBubble));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byKey(const Key('video_player_play_pause_btn')).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(const Key('video_player_play_pause_btn')), findsOneWidget);
      expect(await ViewOnceStore.isViewed(msgId), isFalse);
      expect(openedCallbackCount, 0);

      // (c) Frame pertama tampil -> terkonsumsi tepat 1x; seek tetap bebas selama terbuka
      adapter.triggerFirstFrame();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(await ViewOnceStore.isViewed(msgId), isTrue);
      expect(openedCallbackCount, 1);

      await tester.drag(
        find.byKey(const Key('video_player_seek_slider')),
        const Offset(80, 0),
      );
      await tester.pump();
      expect(adapter.seeks, isNotEmpty);

      // (d) Tutup pemutar -> file plaintext di-shred & UI berubah ke "Video sekali lihat sudah dibuka"
      await tester.tap(find.byKey(const Key('video_player_back_btn')));
      final playDirSync = Directory(
        '${sandboxDir.path}${Platform.pathSeparator}${VideoPlaybackLifecycleService.playbackSubdirName}',
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        if (playDirSync.listSync().isEmpty &&
            find.text('Video sekali lihat sudah dibuka').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(playDirSync.listSync(), isEmpty);
      expect(find.text('Video sekali lihat sudah dibuka'), findsOneWidget);
    });

    test('Blind spot tertutup: chat_app_bar memblokir unduh/ekspor pesan view-once', () {
      final appBarSource =
          File('lib/features/chat/widgets/chat_app_bar.dart').readAsStringSync();
      final match = RegExp(
        r'final downloadableFileMessages = rawMessages([\s\S]*?)\.toList\(\);',
      ).firstMatch(appBarSource);
      expect(match, isNotNull);
      expect(match!.group(1), contains('!m.isViewOnce'));
    });
  });
}
