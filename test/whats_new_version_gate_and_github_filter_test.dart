import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/utils/app_version_utils.dart';
import 'package:mekaar_chat/data/models/whats_new_feed_model.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/chat/providers/whats_new_feed_provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Mekaar',
      packageName: 'com.mekaar.chat',
      version: '2.12.0',
      buildNumber: '1',
      buildSignature: '',
    );
    tempDir = await Directory.systemTemp.createTemp('mekaar_wn_gate_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  String sha256Of(List<int> bytes) =>
      crypto.sha256.convert(bytes).toString().toLowerCase();

  Map<String, dynamic> buildPayload({
    required String version,
    required List<int> bytes,
    String cardId = 'card-1',
    String captionId = 'Fitur baru\nPenjelasan fitur baru.',
    String captionEn = 'New feature\nFeature details.',
    String publishedAtIso = '2026-12-15T10:00:00Z',
  }) {
    final hash = sha256Of(bytes);
    return {
      'release': {
        'id': 'rel-$version',
        'version': version,
        'title_id': 'Rilis $version',
        'title_en': 'Release $version',
        'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v$version',
        'published_at': publishedAtIso,
        'is_active': true,
      },
      'cards': [
        {
          'id': cardId,
          'release_id': 'rel-$version',
          'sort_order': 1,
          'audience': 'all',
          'media_type': 'image',
          'media_url': 'https://media.rhytmu.space/releases/v$version/$cardId.jpg',
          'sha256': hash,
          'bytes': bytes.length,
          'caption_id': captionId,
          'caption_en': captionEn,
        },
      ],
    };
  }

  group('Matriks Versi AppVersionUtils', () {
    test('rilis lebih lama, sama, v-prefix, build, segmen beda panjang, kosong & rusak', () {
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.11.0',
          installedVersion: '2.12.1',
        ),
        isTrue,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12.1',
          installedVersion: '2.12.1',
        ),
        isTrue,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12.2',
          installedVersion: '2.12.1',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: 'v2.12.1',
          installedVersion: '2.12.1',
        ),
        isTrue,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12.1+123',
          installedVersion: '2.12.1',
        ),
        isTrue,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12',
          installedVersion: '2.12.1',
        ),
        isTrue,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12.1',
          installedVersion: '2.12',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '',
          installedVersion: '2.12.1',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: 'abc',
          installedVersion: '2.12.1',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.x.1',
          installedVersion: '2.12.1',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.12.0',
          installedVersion: '2.9.0',
        ),
        isFalse,
      );
      expect(
        AppVersionUtils.isReleaseEligibleForInstalledVersion(
          releaseVersion: '2.9.0',
          installedVersion: '2.12.0',
        ),
        isTrue,
      );
    });
  });

  group('Tugas 1 — Gerbang Versi di Jalur Feed', () {
    test(
      'whats_new_kartu_rilis_belum_terpasang_tidak_tampil: rilis lebih baru tergerbang, tanpa unduhan & tanpa konsumsi penanda, lalu tampil sesudah update',
      () async {
        final bytes = Uint8List.fromList(utf8.encode('image-2-13-0'));
        var downloadCalls = 0;
        var currentInstalledVersion = '2.12.0';

        final mockHttp = MockClient((_) async {
          downloadCalls++;
          return http.Response.bytes(bytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => currentInstalledVersion,
          catalogFetcher: (_) async => buildPayload(
            version: '2.13.0',
            bytes: bytes,
          ),
        );

        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(notifier.state.release, isNull);
        expect(notifier.state.verifiedCards, isEmpty);
        expect(notifier.state.historyReleases, isEmpty);
        expect(notifier.state.hasUnreadBadge, isFalse);
        expect(notifier.state.shouldAutoOpenOnce, isFalse);
        expect(downloadCalls, 0);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(WhatsNewFeedService.prefLastOpenedVersionKey), isNull);
        expect(prefs.getString(WhatsNewFeedService.prefAutoShownVersionKey), isNull);

        // Simulasikan pengguna update ke 2.13.0 -> kartu tampil dengan badge & auto-show
        currentInstalledVersion = '2.13.0';
        await notifier.refresh();

        expect(notifier.state.release?.version, '2.13.0');
        expect(notifier.state.verifiedCards, hasLength(1));
        expect(notifier.state.hasUnreadBadge, isTrue);
        expect(notifier.state.shouldAutoOpenOnce, isTrue);
        expect(downloadCalls, 1);

        notifier.dispose();
      },
    );

    test(
      'riwayat cache lokal berisi rilis lebih baru + lama hanya menampilkan yang lama',
      () async {
        final oldBytes = Uint8List.fromList(utf8.encode('old-2-11-0'));
        final newBytes = Uint8List.fromList(utf8.encode('new-2-14-0'));
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          WhatsNewFeedService.prefCachedHistoryKey,
          jsonEncode([
            WhatsNewRelease(
              id: 'rel-2.11.0',
              version: '2.11.0',
              titleId: 'Rilis Lama',
              titleEn: 'Old Release',
              githubUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.11.0',
              publishedAt: DateTime.parse('2026-12-10T10:00:00Z'),
              isActive: true,
              cards: [
                WhatsNewCard(
                  id: 'c-old',
                  releaseId: 'rel-2.11.0',
                  sortOrder: 1,
                  audience: WhatsNewAudience.all,
                  mediaType: WhatsNewMediaType.image,
                  mediaUrl: 'https://media.rhytmu.space/releases/v2.11.0/c.jpg',
                  sha256: sha256Of(oldBytes),
                  bytes: oldBytes.length,
                  captionId: 'Fitur lama\nIsi lama',
                  captionEn: 'Old feature\nOld body',
                ),
              ],
            ).toJson(),
            WhatsNewRelease(
              id: 'rel-2.14.0',
              version: '2.14.0',
              titleId: 'Rilis Masa Depan',
              titleEn: 'Future Release',
              githubUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.14.0',
              publishedAt: DateTime.parse('2026-12-20T10:00:00Z'),
              isActive: true,
              cards: [
                WhatsNewCard(
                  id: 'c-new',
                  releaseId: 'rel-2.14.0',
                  sortOrder: 1,
                  audience: WhatsNewAudience.all,
                  mediaType: WhatsNewMediaType.image,
                  mediaUrl: 'https://media.rhytmu.space/releases/v2.14.0/c.jpg',
                  sha256: sha256Of(newBytes),
                  bytes: newBytes.length,
                  captionId: 'Fitur masa depan\nIsi masa depan',
                  captionEn: 'Future feature\nFuture body',
                ),
              ],
            ).toJson(),
          ]),
        );

        final mockHttp = MockClient((req) async {
          if (req.url.toString().contains('v2.11.0')) {
            return http.Response.bytes(oldBytes, 200);
          }
          return http.Response.bytes(newBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => '2.12.0',
        );

        final history = await service.loadVerifiedHistory(
          latestRelease: null,
          latestVerifiedCards: const [],
          space: VaultSpace.master,
        );

        expect(history.map((r) => r.version).toList(), ['2.11.0']);
      },
    );

    test(
      'interleaving: terkunci/duress tetap kosong dan master->guest dengan rilis tergerbang tetap kosong',
      () async {
        final bytes = Uint8List.fromList(utf8.encode('future-2-99-0'));
        final service = WhatsNewFeedService(
          httpClient: MockClient((_) async => http.Response.bytes(bytes, 200)),
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => '2.12.0',
          catalogFetcher: (_) async => buildPayload(
            version: '2.99.0',
            bytes: bytes,
          ),
        );

        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(notifier.state.release, isNull);

        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.guest,
          isLocked: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(notifier.state.release, isNull);
        expect(notifier.state.verifiedCards, isEmpty);

        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.duress,
          isLocked: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(notifier.state, WhatsNewFeedState.empty);

        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.master,
          isLocked: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(notifier.state, WhatsNewFeedState.empty);

        notifier.dispose();
      },
    );
  });
}
