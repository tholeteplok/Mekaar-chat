import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/whats_new_feed_viewer_sheet.dart';
import 'package:mekaar_chat/core/utils/app_version_utils.dart';
import 'package:mekaar_chat/core/utils/whats_new_card_filter.dart';
import 'package:mekaar_chat/data/models/whats_new_feed_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/whats_new_feed_provider.dart';
import 'package:mekaar_chat/features/chat/screens/whats_new_contact_detail_screen.dart';
import 'package:mekaar_chat/features/chat/screens/whats_new_timeline_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
      : super(AuthRepository(SupabaseService())) {
    state = initial;
  }
}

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

        for (var i = 0; i < 20 && notifier.state.historyReleases.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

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
        for (var i = 0; i < 20 && notifier.state.historyReleases.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(notifier.state.release, isNull);

        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.guest,
          isLocked: false,
        );
        for (var i = 0; i < 20 && notifier.state.historyReleases.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(notifier.state.release, isNull);
        expect(notifier.state.verifiedCards, isEmpty);

        notifier.handleLifecycleOrModeChange(
          space: VaultSpace.master,
          isLocked: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(notifier.state, WhatsNewFeedState.empty);

        notifier.dispose();
      },
    );

    test(
      'whats_new_rilis_tergerbang_jatuh_ke_riwayat_layak: katalog lebih baru & katalog hanya GitHub jatuh ke riwayat layak',
      () async {
        // Varian A: katalog 2.13.0 tergerbang, riwayat cache memuat 2.11.0 layak (sudah pernah dibuka)
        final oldBytes = Uint8List.fromList(utf8.encode('old-2-11-0-fallback'));
        final newBytes = Uint8List.fromList(utf8.encode('new-2-13-0-gated'));
        var currentInstalledVersion = '2.12.0';
        final requestedUrls = <String>[];

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          WhatsNewFeedService.prefLastOpenedVersionKey,
          '2.11.0',
        );
        await prefs.setString(
          WhatsNewFeedService.prefCachedHistoryKey,
          jsonEncode([
            WhatsNewRelease(
              id: 'rel-2.11.0',
              version: '2.11.0',
              titleId: 'Rilis Lama Layak',
              titleEn: 'Eligible Old Release',
              githubUrl:
                  'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.11.0',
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
                  captionId: 'Fitur lama layak\nIsi lama.',
                  captionEn: 'Eligible old feature\nOld body.',
                ),
              ],
            ).toJson(),
          ]),
        );

        final serviceA = WhatsNewFeedService(
          httpClient: MockClient((req) async {
            requestedUrls.add(req.url.toString());
            if (req.url.toString().contains('v2.11.0')) {
              return http.Response.bytes(oldBytes, 200);
            }
            return http.Response.bytes(newBytes, 200);
          }),
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => currentInstalledVersion,
          catalogFetcher: (_) async => buildPayload(
            version: '2.13.0',
            bytes: newBytes,
            publishedAtIso: '2026-12-20T10:00:00Z',
          ),
        );

        final notifierA = WhatsNewFeedNotifier(
          service: serviceA,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        for (var i = 0; i < 20 && notifierA.state.release == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(notifierA.state.release?.version, '2.11.0');
        expect(
          notifierA.state.release?.publishedAt.toUtc(),
          DateTime.parse('2026-12-10T10:00:00Z'),
        );
        expect(notifierA.state.verifiedCards.map((c) => c.id).toList(), ['c-old']);
        expect(
          notifierA.state.historyReleases.map((r) => r.version).toList(),
          ['2.11.0'],
        );
        expect(notifierA.state.hasUnreadBadge, isFalse);
        expect(notifierA.state.shouldAutoOpenOnce, isFalse);
        expect(requestedUrls.any((u) => u.contains('v2.13.0')), isFalse);
        expect(
          prefs.getString(WhatsNewFeedService.prefLastOpenedVersionKey),
          '2.11.0',
        );
        expect(
          prefs.getString(WhatsNewFeedService.prefAutoShownVersionKey),
          isNull,
        );

        // Simulasikan update ke 2.13.0 -> rilis 2.13.0 tampil dengan badge & auto-tampil
        currentInstalledVersion = '2.13.0';
        await notifierA.refresh();

        expect(notifierA.state.release?.version, '2.13.0');
        expect(notifierA.state.hasUnreadBadge, isTrue);
        expect(notifierA.state.shouldAutoOpenOnce, isTrue);
        expect(
          notifierA.state.historyReleases.map((r) => r.version).toList(),
          ['2.11.0', '2.13.0'],
        );
        notifierA.dispose();

        // Varian B: katalog 2.12.0 hanya berisi kartu GitHub -> jatuh ke riwayat layak 2.11.0 belum dibuka
        await prefs.remove(WhatsNewFeedService.prefLastOpenedVersionKey);
        await prefs.setString(
          WhatsNewFeedService.prefCachedHistoryKey,
          jsonEncode([
            WhatsNewRelease(
              id: 'rel-2.11.0',
              version: '2.11.0',
              titleId: 'Rilis Lama Layak',
              titleEn: 'Eligible Old Release',
              githubUrl:
                  'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.11.0',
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
                  captionId: 'Fitur lama layak\nIsi lama.',
                  captionEn: 'Eligible old feature\nOld body.',
                ),
              ],
            ).toJson(),
          ]),
        );

        final ghOnlyBytes = Uint8List.fromList(utf8.encode('gh-only-2-12-0'));
        final requestedUrlsB = <String>[];
        final serviceB = WhatsNewFeedService(
          httpClient: MockClient((req) async {
            requestedUrlsB.add(req.url.toString());
            if (req.url.toString().contains('v2.11.0')) {
              return http.Response.bytes(oldBytes, 200);
            }
            return http.Response.bytes(ghOnlyBytes, 200);
          }),
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => '2.12.0',
          catalogFetcher: (_) async => buildPayload(
            version: '2.12.0',
            bytes: ghOnlyBytes,
            cardId: 'gh-only',
            captionId: 'Catatan lengkap di GitHub\nHanya kartu GitHub.',
            captionEn: 'Full release notes on GitHub\nOnly GitHub card.',
          ),
        );

        final notifierB = WhatsNewFeedNotifier(
          service: serviceB,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        for (var i = 0; i < 20 && notifierB.state.release == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(notifierB.state.release?.version, '2.11.0');
        expect(notifierB.state.verifiedCards.map((c) => c.id).toList(), ['c-old']);
        expect(notifierB.state.hasUnreadBadge, isTrue);
        expect(notifierB.state.shouldAutoOpenOnce, isTrue);
        expect(requestedUrlsB.any((u) => u.contains('v2.12.0')), isFalse);
        notifierB.dispose();
      },
    );
  });

  group('Tugas 2 — Matriks & Filter Kartu GitHub', () {
    test('matriks pengenal kartu GitHub pada baris judul ID/EN vs isi/fitur biasa', () {
      expect(
        isWhatsNewGithubNotesCard(
          captionId: 'Catatan lengkap di GitHub\nRincian teknis rilis.',
          captionEn: 'Full release notes\nTechnical details.',
        ),
        isTrue,
      );
      expect(
        isWhatsNewGithubNotesCard(
          captionId: 'Catatan lengkap\nRincian teknis.',
          captionEn: '  Full notes on GITHUB  \nDetails here.',
        ),
        isTrue,
      );
      expect(
        isWhatsNewGithubNotesCard(
          captionId: 'Fitur baru keamanan\nRincian kode tersedia di GitHub.',
          captionEn: 'New security feature\nSource code on GitHub.',
        ),
        isFalse,
      );
      expect(
        isWhatsNewGithubNotesCard(
          captionId: 'Indikator koneksi lemah\nMuncul saat sinyal menurun.',
          captionEn: 'Weak connection indicator\nAppears on poor network.',
        ),
        isFalse,
      );
    });

    testWidgets(
      'whats_new_kartu_catatan_github_tidak_tampil_di_timeline: hanya kartu fitur di timeline, tombol GitHub detail tetap ada',
      (tester) async {
        final featureBytes = Uint8List.fromList([
          0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
        ]);
        final githubBytes = Uint8List.fromList(utf8.encode('github-card-img'));
        var downloadCalls = 0;

        final mockHttp = MockClient((req) async {
          downloadCalls++;
          if (req.url.toString().contains('github_card')) {
            return http.Response.bytes(githubBytes, 200);
          }
          return http.Response.bytes(featureBytes, 200);
        });

        final service = WhatsNewFeedService(
          httpClient: mockHttp,
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => '2.12.0',
          catalogFetcher: (_) async => {
            'release': {
              'id': 'rel-2.12.0',
              'version': '2.12.0',
              'title_id': 'Pembaruan Obrolan',
              'title_en': 'Chat Enhancements',
              'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.12.0',
              'published_at': '2026-12-14T10:00:00Z',
              'is_active': true,
            },
            'cards': [
              {
                'id': 'c-feat',
                'release_id': 'rel-2.12.0',
                'sort_order': 1,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/releases/v2.12.0/feature.webp',
                'sha256': sha256Of(featureBytes),
                'bytes': featureBytes.length,
                'caption_id': 'Video tetap di dalam Mekaar\nVideo obrolan kini diputar di aplikasi.',
                'caption_en': 'Videos stay inside Mekaar\nChat videos play in-app.',
              },
              {
                'id': 'c-gh',
                'release_id': 'rel-2.12.0',
                'sort_order': 2,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/releases/v2.12.0/github_card.jpg',
                'sha256': sha256Of(githubBytes),
                'bytes': githubBytes.length,
                'caption_id': 'Catatan lengkap di GitHub\nRincian teknis tiap rilis tetap terbuka di GitHub.',
                'caption_en': 'Full release notes on GitHub\nTechnical details remain open on GitHub.',
              },
            ],
          },
        );

        final authNotifier = _StubAuthNotifier(
          AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
        );
        final feedNotifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: true,
        );
        feedNotifier.handleLifecycleOrModeChange(
          space: VaultSpace.master,
          isLocked: false,
        );
        await tester.runAsync(() => feedNotifier.refresh());

        // Kartu GitHub tersaring sebelum unduhan media
        expect(downloadCalls, 1);
        expect(feedNotifier.state.verifiedCards, hasLength(1));
        expect(feedNotifier.state.verifiedCards.first.id, 'c-feat');

        Widget buildScreen(Widget home) {
          return MaterialApp(
            locale: const Locale('id'),
            supportedLocales: const [Locale('id'), Locale('en')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: MekaarTheme.darkTheme(),
            home: home,
          );
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => feedNotifier),
            ],
            child: buildScreen(const WhatsNewTimelineScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Video tetap di dalam Mekaar'), findsOneWidget);
        expect(find.textContaining('Catatan lengkap di GitHub'), findsNothing);

        // Halaman detail info kontak tetap mempertahankan tombol catatan rilis GitHub
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => feedNotifier),
            ],
            child: buildScreen(const WhatsNewContactDetailScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const Key('whats_new_detail_github_button')), findsOneWidget);

        // Penampil (viewer) juga tidak menampilkan kartu GitHub
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => feedNotifier),
            ],
            child: buildScreen(
              const Scaffold(body: WhatsNewFeedViewerSheet()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Video tetap di dalam Mekaar'), findsOneWidget);
        expect(find.textContaining('Catatan lengkap di GitHub'), findsNothing);
      },
    );

    test(
      'rilis hanya kartu GitHub menghasilkan nol kartu tampil dan riwayat cache lama tersaring',
      () async {
        final featBytes = Uint8List.fromList(utf8.encode('feat-2-11-0'));
        final ghBytes = Uint8List.fromList(utf8.encode('gh-only-2-12-0'));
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
                  id: 'c-feat-old',
                  releaseId: 'rel-2.11.0',
                  sortOrder: 1,
                  audience: WhatsNewAudience.all,
                  mediaType: WhatsNewMediaType.image,
                  mediaUrl: 'https://media.rhytmu.space/releases/v2.11.0/feat.jpg',
                  sha256: sha256Of(featBytes),
                  bytes: featBytes.length,
                  captionId: 'Fitur lama\nIsi fitur lama.',
                  captionEn: 'Old feature\nOld body.',
                ),
                WhatsNewCard(
                  id: 'c-gh-old',
                  releaseId: 'rel-2.11.0',
                  sortOrder: 2,
                  audience: WhatsNewAudience.all,
                  mediaType: WhatsNewMediaType.image,
                  mediaUrl: 'https://media.rhytmu.space/releases/v2.11.0/gh.jpg',
                  sha256: sha256Of(ghBytes),
                  bytes: ghBytes.length,
                  captionId: 'Catatan lengkap di GitHub\nKetuk di sini.',
                  captionEn: 'Full notes on GitHub\nTap here.',
                ),
              ],
            ).toJson(),
          ]),
        );

        final service = WhatsNewFeedService(
          httpClient: MockClient((req) async {
            if (req.url.toString().contains('feat.jpg')) {
              return http.Response.bytes(featBytes, 200);
            }
            return http.Response.bytes(ghBytes, 200);
          }),
          cacheDirProvider: () async => tempDir,
          appVersionProvider: () async => '2.12.0',
          catalogFetcher: (_) async => buildPayload(
            version: '2.12.0',
            bytes: ghBytes,
            cardId: 'gh-only',
            captionId: 'Catatan lengkap di GitHub\nHanya kartu GitHub.',
            captionEn: 'Full release notes on GitHub\nOnly GitHub card.',
          ),
        );

        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        for (var i = 0; i < 20 && notifier.state.historyReleases.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(notifier.state.historyReleases.map((r) => r.version).toList(), ['2.11.0']);
        expect(notifier.state.historyReleases.first.cards.map((c) => c.id).toList(), ['c-feat-old']);
        expect(notifier.state.release?.version, '2.11.0');
        expect(notifier.state.verifiedCards.map((c) => c.id).toList(), ['c-feat-old']);

        notifier.dispose();
      },
    );

    test(
      'CLI publish_whats_new.dart --dry-run menolak manifest berkartu GitHub sebelum unggahan',
      () async {
        final dummyImg = File('${tempDir.path}/dummy.jpg')
          ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);
        final manifestFile = File('${tempDir.path}/manifest_github.json')
          ..writeAsStringSync(
            jsonEncode({
              'version': '2.12.2',
              'title_id': 'Uji Tolak GitHub',
              'title_en': 'Test Reject GitHub',
              'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.12.2',
              'is_active': true,
              'cards': [
                {
                  'sort_order': 1,
                  'audience': 'all',
                  'media_type': 'image',
                  'file': dummyImg.path,
                  'caption_id': 'Catatan lengkap di GitHub\nKetuk info untuk detail.',
                  'caption_en': 'Full release notes on GitHub\nTap info for details.',
                },
              ],
            }),
          );

        final res = await Process.run(
          'dart',
          [
            'tool/publish_whats_new.dart',
            '--dry-run',
            '--manifest',
            manifestFile.path,
          ],
          runInShell: Platform.isWindows,
        );

        expect(res.exitCode, isNot(0));
        expect(res.stderr.toString().toLowerCase(), contains('github'));
        expect(res.stderr.toString().toLowerCase(), contains('aturan'));
      },
    );
  });
}
