import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
    tempDir = await Directory.systemTemp.createTemp('mekaar_whats_new_p2_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  String sha256Of(List<int> bytes) =>
      crypto.sha256.convert(bytes).toString().toLowerCase();

  group('P2 — Unduh, Cache Lokal, & Verifikasi SHA-256 + Bytes', () {
    test(
      'hash dan bytes cocok -> tersimpan di cache lokal & unduh hanya sekali',
      () async {
        final payloadBytes = Uint8List.fromList(utf8.encode('valid-webp-bytes'));
        final validHash = sha256Of(payloadBytes);
        var downloadCalls = 0;

        final mockHttp = MockClient((request) async {
          downloadCalls++;
          return http.Response.bytes(payloadBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
        );

        final card = WhatsNewCard(
          id: 'card-1',
          releaseId: 'rel-1',
          sortOrder: 1,
          audience: WhatsNewAudience.all,
          mediaType: WhatsNewMediaType.image,
          mediaUrl: 'https://media.rhytmu.space/card1.webp',
          sha256: validHash,
          bytes: payloadBytes.length,
          captionId: 'Kartu 1',
          captionEn: 'Card 1',
        );

        final firstPath = await service.downloadAndVerifyMedia(card);
        expect(firstPath, isNotNull);
        expect(File(firstPath!).existsSync(), isTrue);
        expect(downloadCalls, 1);

        // Panggilan kedua memakai cache lokal tanpa mengunduh ulang
        final secondPath = await service.downloadAndVerifyMedia(card);
        expect(secondPath, firstPath);
        expect(downloadCalls, 1);
      },
    );

    test(
      'hash tidak cocok atau bytes tidak cocok -> .part dibuang, kartu dilewati, kartu valid tetap tampil',
      () async {
        final goodBytes = Uint8List.fromList(utf8.encode('good-lottie-json'));
        final badHashBytes = Uint8List.fromList(utf8.encode('tampered-bytes'));
        final wrongLenBytes = Uint8List.fromList(utf8.encode('short'));

        final goodHash = sha256Of(goodBytes);
        final expectedBadHash = sha256Of(utf8.encode('original-expected'));
        final wrongLenHash = sha256Of(wrongLenBytes);

        final mockHttp = MockClient((request) async {
          if (request.url.path.endsWith('badhash.webp')) {
            return http.Response.bytes(badHashBytes, 200);
          }
          if (request.url.path.endsWith('badlen.mp4')) {
            return http.Response.bytes(wrongLenBytes, 200);
          }
          return http.Response.bytes(goodBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
        );

        final release = WhatsNewRelease(
          id: 'rel-1',
          version: '2.9.0',
          titleId: 'Rilis Baru',
          titleEn: 'New Release',
          publishedAt: DateTime.utc(2026, 12, 14),
          githubUrl: 'https://github.com/tholeteplok/Mekaar-chat/releases',
          isActive: true,
          cards: [
            WhatsNewCard(
              id: 'c-bad-hash',
              releaseId: 'rel-1',
              sortOrder: 1,
              audience: WhatsNewAudience.all,
              mediaType: WhatsNewMediaType.image,
              mediaUrl: 'https://media.rhytmu.space/badhash.webp',
              sha256: expectedBadHash,
              bytes: badHashBytes.length,
              captionId: 'Rusak Hash',
              captionEn: 'Bad Hash',
            ),
            WhatsNewCard(
              id: 'c-bad-len',
              releaseId: 'rel-1',
              sortOrder: 2,
              audience: WhatsNewAudience.all,
              mediaType: WhatsNewMediaType.video,
              mediaUrl: 'https://media.rhytmu.space/badlen.mp4',
              sha256: wrongLenHash,
              bytes: wrongLenBytes.length + 10,
              captionId: 'Rusak Panjang',
              captionEn: 'Bad Length',
            ),
            WhatsNewCard(
              id: 'c-good',
              releaseId: 'rel-1',
              sortOrder: 3,
              audience: WhatsNewAudience.all,
              mediaType: WhatsNewMediaType.lottie,
              mediaUrl: 'https://media.rhytmu.space/good.json',
              sha256: goodHash,
              bytes: goodBytes.length,
              captionId: 'Valid',
              captionEn: 'Valid',
            ),
          ],
        );

        final verified = await service.resolveVerifiedCards(
          release,
          space: VaultSpace.master,
        );

        expect(verified.length, 1);
        expect(verified.single.id, 'c-good');
        final partFiles = tempDir
            .listSync()
            .where((e) => e.path.endsWith('.part'))
            .toList();
        expect(partFiles, isEmpty);
      },
    );

    test(
      'offline tidak memblokir dan memakai fallback cache katalog + media terverifikasi',
      () async {
        final mediaBytes = Uint8List.fromList(utf8.encode('cached-image'));
        final mediaHash = sha256Of(mediaBytes);
        var isOnline = true;

        final mockHttp = MockClient((request) async {
          if (!isOnline) throw const SocketException('Offline');
          return http.Response.bytes(mediaBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          catalogFetcher: (space) async {
            if (!isOnline) throw const SocketException('Offline');
            return {
              'release': {
                'id': 'rel-off',
                'version': '2.9.0',
                'title_id': 'Feed Offline',
                'title_en': 'Offline Feed',
                'published_at': '2026-12-14T00:00:00Z',
                'github_url': 'https://github.com/tholeteplok/Mekaar-chat',
                'is_active': true,
              },
              'cards': [
                {
                  'id': 'c1',
                  'release_id': 'rel-off',
                  'sort_order': 1,
                  'audience': 'all',
                  'media_type': 'image',
                  'media_url': 'https://media.rhytmu.space/off.webp',
                  'sha256': mediaHash,
                  'bytes': mediaBytes.length,
                  'caption_id': 'Umum',
                  'caption_en': 'All',
                },
              ],
            };
          },
        );

        // Online pertama: isi cache
        final onlineCatalog = await service.fetchCatalog(
          space: VaultSpace.master,
        );
        expect(onlineCatalog.release, isNotNull);
        final verifiedOnline = await service.resolveVerifiedCards(
          onlineCatalog.release!,
          space: VaultSpace.master,
        );
        expect(verifiedOnline.length, 1);

        // Offline: tidak melempar exception & tetap mengembalikan katalog + media tercache
        isOnline = false;
        final offlineCatalog = await service.fetchCatalog(
          space: VaultSpace.master,
        );
        expect(offlineCatalog.isOfflineFallback, isTrue);
        expect(offlineCatalog.release?.version, '2.9.0');

        final verifiedOffline = await service.resolveVerifiedCards(
          offlineCatalog.release!,
          space: VaultSpace.master,
        );
        expect(verifiedOffline.length, 1);
      },
    );

    test(
      'interleaving: kunci aplikasi di tengah unduh membatalkan unduhan & membersihkan .part; ganti ke guest/duress menyaring/mengosongkan feed tanpa konsumsi penanda Master',
      () async {
        final mediaBytes = Uint8List.fromList(utf8.encode('slow-media'));
        final mediaHash = sha256Of(mediaBytes);
        final downloadStarted = Completer<void>();
        final allowDownloadFinish = Completer<void>();

        final mockHttp = MockClient((request) async {
          if (!downloadStarted.isCompleted) downloadStarted.complete();
          await allowDownloadFinish.future;
          return http.Response.bytes(mediaBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          catalogFetcher: (space) async => {
            'release': {
              'id': 'rel-int',
              'version': '2.9.1',
              'title_id': 'Rilis Interleaving',
              'title_en': 'Interleaving Release',
              'published_at': '2026-12-14T00:00:00Z',
              'github_url': 'https://github.com/tholeteplok/Mekaar-chat',
              'is_active': true,
            },
            'cards': [
              {
                'id': 'c-all',
                'release_id': 'rel-int',
                'sort_order': 1,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/all.webp',
                'sha256': mediaHash,
                'bytes': mediaBytes.length,
                'caption_id': 'Umum',
                'caption_en': 'All',
              },
              {
                'id': 'c-master',
                'release_id': 'rel-int',
                'sort_order': 2,
                'audience': 'master_only',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/master.webp',
                'sha256': mediaHash,
                'bytes': mediaBytes.length,
                'caption_id': 'Khusus Master',
                'caption_en': 'Master Only',
              },
            ],
          },
        );

        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );

        await downloadStarted.future;

        // 1. Kunci aplikasi di tengah unduh
        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.master,
          isLocked: true,
        );
        allowDownloadFinish.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(notifier.state.release, isNull);
        expect(notifier.state.verifiedCards, isEmpty);
        expect(
          tempDir.listSync().where((e) => e.path.endsWith('.part')),
          isEmpty,
        );

        // 2. Buka kunci lagi di Master -> unduh penuh (2 kartu: all + master_only)
        final instantHttp = MockClient(
          (_) async => http.Response.bytes(mediaBytes, 200),
        );
        final instantService = WhatsNewFeedService(
          httpClient: instantHttp,
          cacheDirProvider: () async => tempDir,
          catalogFetcher: (space) async => {
            'release': {
              'id': 'rel-int',
              'version': '2.9.1',
              'title_id': 'Rilis Interleaving',
              'title_en': 'Interleaving Release',
              'published_at': '2026-12-14T00:00:00Z',
              'github_url': 'https://github.com/tholeteplok/Mekaar-chat',
              'is_active': true,
            },
            'cards': [
              {
                'id': 'c-all',
                'release_id': 'rel-int',
                'sort_order': 1,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/all.webp',
                'sha256': mediaHash,
                'bytes': mediaBytes.length,
                'caption_id': 'Umum',
                'caption_en': 'All',
              },
              {
                'id': 'c-master',
                'release_id': 'rel-int',
                'sort_order': 2,
                'audience': 'master_only',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/master.webp',
                'sha256': mediaHash,
                'bytes': mediaBytes.length,
                'caption_id': 'Khusus Master',
                'caption_en': 'Master Only',
              },
            ],
          },
        );
        final liveNotifier = WhatsNewFeedNotifier(
          service: instantService,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        await liveNotifier.refresh();
        expect(liveNotifier.state.verifiedCards.length, 2);

        // 3. Ganti ke Guest di tengah tampil -> kartu master_only langsung hilang
        liveNotifier.handleLifecycleOrModeChange(
          space: VaultSpace.guest,
          isLocked: false,
        );
        expect(liveNotifier.state.verifiedCards.length, 1);
        expect(liveNotifier.state.verifiedCards.single.id, 'c-all');
        expect(liveNotifier.state.shouldAutoOpenOnce, isFalse);

        // Guest membuka tidak mengonsumsi penanda Master
        await liveNotifier.markOpened();
        expect(
          await instantService.hasUnreadForRelease(
            releaseVersion: '2.9.1',
            space: VaultSpace.master,
          ),
          isTrue,
        );

        // 4. Ganti ke Duress -> seluruh feed langsung kosong
        liveNotifier.handleLifecycleOrModeChange(
          space: VaultSpace.duress,
          isLocked: false,
        );
        expect(liveNotifier.state.release, isNull);
        expect(liveNotifier.state.verifiedCards, isEmpty);
      },
    );

    test(
      'menolak URL r2.dev, root rhytmu.space, dan host asing sebelum membuka koneksi HTTP',
      () async {
        final payloadBytes = Uint8List.fromList(utf8.encode('valid-bytes'));
        final validHash = sha256Of(payloadBytes);
        var httpCalls = 0;

        final mockHttp = MockClient((_) async {
          httpCalls++;
          return http.Response.bytes(payloadBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
        );

        for (final rejectedUrl in [
          'https://pub-abc123.r2.dev/card.webp',
          'https://rhytmu.space/card.webp',
          'http://media.rhytmu.space/card.webp',
          'https://evil.example/card.webp',
        ]) {
          final result = await service.downloadAndVerifyMedia(
            WhatsNewCard(
              id: 'c-bad-host',
              releaseId: 'rel-1',
              sortOrder: 1,
              audience: WhatsNewAudience.all,
              mediaType: WhatsNewMediaType.image,
              mediaUrl: rejectedUrl,
              sha256: validHash,
              bytes: payloadBytes.length,
              captionId: 'Ditolak',
              captionEn: 'Rejected',
            ),
          );
          expect(result, isNull, reason: 'Seharusnya ditolak: $rejectedUrl');
        }
        expect(httpCalls, 0);
      },
    );

    test(
      'menegakkan batas maksimal 5 kartu per rilis (kartu ke-6 tidak tampil)',
      () async {
        final mediaBytes = Uint8List.fromList(utf8.encode('card-payload'));
        final mediaHash = sha256Of(mediaBytes);

        final mockHttp = MockClient(
          (_) async => http.Response.bytes(mediaBytes, 200),
        );
        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          catalogFetcher: (_) async => {
            'release': {
              'id': 'rel-6',
              'version': '2.9.2',
              'title_id': 'Enam Kartu',
              'title_en': 'Six Cards',
              'published_at': '2026-12-14T00:00:00Z',
              'github_url': 'https://github.com/tholeteplok/Mekaar-chat',
              'is_active': true,
            },
            'cards': List.generate(
              6,
              (i) => {
                'id': 'card-${i + 1}',
                'release_id': 'rel-6',
                'sort_order': i + 1,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/c${i + 1}.webp',
                'sha256': mediaHash,
                'bytes': mediaBytes.length,
                'caption_id': 'Kartu ${i + 1}',
                'caption_en': 'Card ${i + 1}',
              },
            ),
          },
        );

        final catalog = await service.fetchCatalog(space: VaultSpace.master);
        expect(catalog.release, isNotNull);
        expect(catalog.release!.cards.length, 5);
        expect(
          catalog.release!.cards.map((c) => c.id).toList(),
          ['card-1', 'card-2', 'card-3', 'card-4', 'card-5'],
        );

        final verified = await service.resolveVerifiedCards(
          catalog.release!,
          space: VaultSpace.master,
        );
        expect(verified.length, 5);
        expect(verified.any((c) => c.id == 'card-6'), isFalse);
      },
    );

    test(
      'unduhan melebihi bytes katalog dibatalkan saat streaming sebelum verifikasi hash dan .part dibersihkan',
      () async {
        final expectedBytes = Uint8List.fromList(utf8.encode('12345')); // 5 bytes
        final expectedHash = sha256Of(expectedBytes);
        final oversizedBody = Uint8List.fromList(utf8.encode('1234567890')); // 10 bytes

        final mockHttp = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              oversizedBody.sublist(0, 4),
              oversizedBody.sublist(4),
            ]),
            200,
          );
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
        );

        final result = await service.downloadAndVerifyMedia(
          WhatsNewCard(
            id: 'c-oversized',
            releaseId: 'rel-1',
            sortOrder: 1,
            audience: WhatsNewAudience.all,
            mediaType: WhatsNewMediaType.image,
            mediaUrl: 'https://media.rhytmu.space/oversized.webp',
            sha256: expectedHash,
            bytes: expectedBytes.length,
            captionId: 'Kebesaran',
            captionEn: 'Oversized',
          ),
        );

        expect(result, isNull);
        expect(
          tempDir.listSync().where((e) => e.path.endsWith('.part')),
          isEmpty,
        );
        expect(
          tempDir.listSync().where((e) => e.path.endsWith('.webp')),
          isEmpty,
        );
      },
    );

    test(
      'penanda auto-tampil hanya dikonsumsi setelah penampil terbuka; gagal buka -> dicoba lagi sesi berikutnya',
      () async {
        final service = WhatsNewFeedService(
          cacheDirProvider: () async => tempDir,
        );

        // 1. Penampil gagal dibuka (mengembalikan false / crash sebelum tampil)
        final firstAttempt = await service.runAutoShowOnce(
          releaseVersion: '2.9.3',
          space: VaultSpace.master,
          openViewer: () async => false,
        );
        expect(firstAttempt, isFalse);
        expect(
          await service.isAutoShowEligible(
            releaseVersion: '2.9.3',
            space: VaultSpace.master,
          ),
          isTrue,
        );

        // 2. Sesi berikutnya penampil berhasil terbuka -> penanda baru terkonsumsi
        final secondAttempt = await service.runAutoShowOnce(
          releaseVersion: '2.9.3',
          space: VaultSpace.master,
          openViewer: () async => true,
        );
        expect(secondAttempt, isTrue);
        expect(
          await service.isAutoShowEligible(
            releaseVersion: '2.9.3',
            space: VaultSpace.master,
          ),
          isFalse,
        );
      },
    );
  });
}
