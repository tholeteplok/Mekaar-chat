import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempRoot = await Directory.systemTemp.createTemp('mekaar_p3_orphan_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('P3 (V-3) — Sapu Cache Terenkripsi Yatim Saat Startup', () {
    test(
      'startup sweep menyapu plaintext yatim dan .aegis yatim dari sesi mati',
      () async {
        final service = VideoPlaybackLifecycleService.forTesting(
          tempDirProvider: () async => tempRoot,
        );

        final playDir = await service.getPlaybackDir();
        final cacheDir = await service.getCacheDir();
        await playDir.create(recursive: true);
        await cacheDir.create(recursive: true);

        final orphanPlaintext = File('${playDir.path}/orphan_play.mp4')
          ..writeAsBytesSync([1, 2, 3, 4]);
        final orphanAegis = File('${cacheDir.path}/dead_session_video.aegis')
          ..writeAsBytesSync([5, 6, 7, 8]);

        final swept = await service.sweepOrphanedPlaybackFiles();
        expect(swept, 2);
        expect(await orphanPlaintext.exists(), isFalse);
        expect(await orphanAegis.exists(), isFalse);
      },
    );

    test(
      'sweep mempertahankan cache .aegis sesi aktif dan tetap bisa didekripsi, sambil menyapu .aegis yatim',
      () async {
        final service = VideoPlaybackLifecycleService.forTesting(
          tempDirProvider: () async => tempRoot,
        );

        final expectedBytes = List<int>.generate(256, (i) => i % 251);
        final sourceVideo = File('${tempRoot.path}/source.mp4')
          ..writeAsBytesSync(expectedBytes);

        final activeFile = await service.preparePlayableFile(
          mediaId: 'active-vid-1',
          roomId: 'room-1',
          sourceFile: sourceVideo,
          kind: VideoPlaybackKind.regular,
        );
        await service.onPlayerClosed(
          playbackFile: activeFile,
          kind: VideoPlaybackKind.regular,
        );
        expect(await activeFile.exists(), isFalse);

        final cacheDir = await service.getCacheDir();
        final activeCache = File('${cacheDir.path}/active-vid-1.aegis');
        expect(await activeCache.exists(), isTrue);

        // Tambahkan satu .aegis yatim yang tidak terdaftar di sesi aktif
        final orphanAegis = File('${cacheDir.path}/stray_orphan.aegis')
          ..writeAsBytesSync([9, 8, 7, 6]);

        final swept = await service.sweepOrphanedPlaybackFiles();
        expect(swept, 1);
        expect(await orphanAegis.exists(), isFalse);
        expect(await activeCache.exists(), isTrue);

        // Cache sesi aktif tetap bisa didekripsi kembali
        final decrypted = await service.tryDecryptCachedRegular(
          mediaId: 'active-vid-1',
          roomId: 'room-1',
        );
        expect(decrypted, isNotNull);
        expect(await decrypted!.readAsBytes(), expectedBytes);
        await service.onPlayerClosed(
          playbackFile: decrypted,
          kind: VideoPlaybackKind.regular,
        );
      },
    );
  });
}
