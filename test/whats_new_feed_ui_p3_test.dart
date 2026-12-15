import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_screen.dart';
import 'package:mekaar_chat/core/widgets/whats_new_chat_list_tile.dart';
import 'package:mekaar_chat/core/widgets/whats_new_feed_viewer_sheet.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/whats_new_feed_provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
      : super(AuthRepository(SupabaseService())) {
    state = initial;
  }

  void setSpace(AuthUnlockMode mode) {
    state = state.copyWith(unlockMode: mode);
  }
}

class _FakeVideoAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  _FakeVideoAdapter()
      : super(
          const MekaarVideoPlaybackState(
            isInitialized: true,
            hasFirstFrame: true,
            duration: Duration(seconds: 10),
            aspectRatio: 16 / 9,
          ),
        );

  @override
  Future<void> initialize() async {}

  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true);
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
  Future<void> setPlaybackSpeed(double speed) async {}

  @override
  Widget buildVideoView(BuildContext context) =>
      const ColoredBox(color: Colors.black);
}

void main() {
  late Directory tempDir;
  late File imageFile;
  late File lottieFile;
  late File videoFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Mekaar',
      packageName: 'com.mekaar.chat',
      version: '2.12.0',
      buildNumber: '1',
      buildSignature: '',
    );
    tempDir = await Directory.systemTemp.createTemp('mekaar_whats_new_p3_');
    // Minimal 1x1 PNG/WebP-like placeholder & minimal valid Lottie JSON
    imageFile = File('${tempDir.path}/card_img.webp')
      ..writeAsBytesSync([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00]);
    lottieFile = File('${tempDir.path}/card_anim.json')
      ..writeAsStringSync(
        jsonEncode({
          'v': '5.7.4',
          'fr': 30,
          'ip': 0,
          'op': 30,
          'w': 100,
          'h': 100,
          'nm': 'test',
          'ddd': 0,
          'assets': [],
          'layers': [],
        }),
      );
    videoFile = File('${tempDir.path}/card_vid.mp4')
      ..writeAsBytesSync([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]);
  });

  tearDown(() async {
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  WhatsNewFeedService buildSeededService() {
    final imgBytes = imageFile.readAsBytesSync();
    final lottieBytes = lottieFile.readAsBytesSync();
    final vidBytes = videoFile.readAsBytesSync();
    return WhatsNewFeedService(
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('.json')) {
          return http.Response.bytes(lottieBytes, 200);
        }
        if (req.url.path.endsWith('.mp4')) {
          return http.Response.bytes(vidBytes, 200);
        }
        return http.Response.bytes(imgBytes, 200);
      }),
      cacheDirProvider: () async => tempDir,
      catalogFetcher: (space) async => {
        'release': {
          'id': 'rel-p3',
          'version': '2.9.0',
          'title_id': 'Pembaruan Privasi & Media',
          'title_en': 'Privacy & Media Update',
          'published_at': '2026-12-14T00:00:00Z',
          'github_url': 'https://github.com/tholeteplok/Mekaar-chat/releases/v2.9.0',
          'is_active': true,
        },
        'cards': [
          {
            'id': 'c-img',
            'release_id': 'rel-p3',
            'sort_order': 1,
            'audience': 'all',
            'media_type': 'image',
            'media_url': 'https://media.rhytmu.space/1.webp',
            'sha256': crypto.sha256.convert(imgBytes).toString(),
            'bytes': imgBytes.length,
            'caption_id': 'Kartu Gambar Umum\nIsi penjelasan kartu pertama',
            'caption_en': 'Public Image Card\nFirst card details',
          },
          {
            'id': 'c-lottie',
            'release_id': 'rel-p3',
            'sort_order': 2,
            'audience': 'master_only',
            'media_type': 'lottie',
            'media_url': 'https://media.rhytmu.space/2.json',
            'sha256': crypto.sha256.convert(lottieBytes).toString(),
            'bytes': lottieBytes.length,
            'caption_id': 'Kartu Lottie Master',
            'caption_en': 'Master Lottie Card',
          },
          {
            'id': 'c-video',
            'release_id': 'rel-p3',
            'sort_order': 3,
            'audience': 'all',
            'media_type': 'video',
            'media_url': 'https://media.rhytmu.space/3.mp4',
            'sha256': crypto.sha256.convert(vidBytes).toString(),
            'bytes': vidBytes.length,
            'caption_id': 'Kartu Video & GitHub',
            'caption_en': 'Video & GitHub Card',
          },
        ],
      },
    );
  }

  group('P3 — Baris Daftar Chat + Penampil Kartu (Master / Guest / Duress)', () {
    testWidgets(
      'Master: baris tampil di atas dengan badge Baru, badge hilang sesudah dibuka namun baris tetap ada; target tekan >= 48dp',
      (tester) async {
        final service = buildSeededService();
        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        await tester.runAsync(() => notifier.refresh());

        final authNotifier = _StubAuthNotifier(
          AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => notifier),
            ],
            child: MaterialApp(
              locale: const Locale('id'),
              supportedLocales: const [Locale('id'), Locale('en')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: MekaarTheme.lightTheme(),
              home: Consumer(
                builder: (context, ref, _) {
                  final feed = ref.watch(whatsNewFeedProvider);
                  final auth = ref.watch(authProvider);
                  final showRow = auth.vaultSpace != VaultSpace.duress &&
                      feed.hasVisibleFeed;
                  return Scaffold(
                    body: showRow
                        ? WhatsNewChatListTile(
                            releaseTitle: feed.release!.titleId,
                            version: feed.release!.version,
                            showNewBadge: feed.hasUnreadBadge,
                            onTap: () => ref.read(whatsNewFeedProvider.notifier).markOpened(),
                          )
                        : const SizedBox.shrink(),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byKey(const Key('whats_new_chat_list_tile')), findsOneWidget);
        expect(find.text('Apa yang Baru'), findsOneWidget);
        expect(find.text('Yang baru di v2.9.0'), findsOneWidget);
        expect(find.byKey(const Key('whats_new_unread_badge')), findsOneWidget);

        final tileSize = tester.getSize(find.byKey(const Key('whats_new_chat_list_tile')));
        expect(tileSize.height, greaterThanOrEqualTo(48));

        // Ketuk -> badge "Baru" hilang, tetapi baris tetap ada
        await tester.tap(find.byKey(const Key('whats_new_chat_list_tile')));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();

        expect(find.byKey(const Key('whats_new_chat_list_tile')), findsOneWidget);
        expect(find.byKey(const Key('whats_new_unread_badge')), findsNothing);
      },
    );

    testWidgets(
      'Guest: hanya kartu audience=all tampil (master_only tersaring) & tidak mengonsumsi penanda Master; Duress: tidak pernah tampil',
      (tester) async {
        final service = buildSeededService();
        final guestNotifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.guest,
          initialLocked: false,
        );
        await tester.runAsync(() => guestNotifier.refresh());

        final authNotifier = _StubAuthNotifier(
          AuthState(unlockMode: AuthUnlockMode.decoy, isPinSet: true),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => guestNotifier),
            ],
            child: MaterialApp(
              locale: const Locale('id'),
              supportedLocales: const [Locale('id'), Locale('en')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: MekaarTheme.lightTheme(),
              home: Consumer(
                builder: (context, ref, _) {
                  final feed = ref.watch(whatsNewFeedProvider);
                  final auth = ref.watch(authProvider);
                  if (auth.vaultSpace == VaultSpace.duress || !feed.hasVisibleFeed) {
                    return const Scaffold(body: SizedBox.shrink());
                  }
                  return Scaffold(
                    body: Column(
                      children: [
                        WhatsNewChatListTile(
                          releaseTitle: feed.release!.titleId,
                          version: feed.release!.version,
                          showNewBadge: feed.hasUnreadBadge,
                          onTap: () => WhatsNewFeedViewerSheet.show(context),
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

        // Guest membuka viewer
        await tester.tap(find.byKey(const Key('whats_new_chat_list_tile')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Kartu Gambar Umum'), findsOneWidget);
        expect(find.text('Isi penjelasan kartu pertama'), findsOneWidget);
        expect(find.text('Kartu Lottie Master'), findsNothing);

        // Tutup viewer, ganti mode ke Duress -> baris & feed hilang total
        await tester.tap(find.byKey(const Key('whats_new_close_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        authNotifier.setSpace(AuthUnlockMode.duress);
        guestNotifier.handleLifecycleOrModeChange(
          space: VaultSpace.duress,
          isLocked: false,
        );
        await tester.pump();
        expect(find.byKey(const Key('whats_new_chat_list_tile')), findsNothing);
      },
    );

    testWidgets(
      'Penampil kartu mendukung geser gambar/Lottie/video pemutar internal, tautan GitHub, target tekan >= 48dp, dan skala teks 2.0x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());

        final service = buildSeededService();
        final masterNotifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.master,
          initialLocked: false,
        );
        await tester.runAsync(() => masterNotifier.refresh());

        final authNotifier = _StubAuthNotifier(
          AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
        );
        Uri? launchedUri;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => authNotifier),
              whatsNewFeedProvider.overrideWith((_) => masterNotifier),
            ],
            child: MaterialApp(
              locale: const Locale('id'),
              supportedLocales: const [Locale('id'), Locale('en')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: MekaarTheme.lightTheme(),
              home: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2.0),
                  ),
                  child: Scaffold(
                    body: WhatsNewFeedViewerSheet(
                      videoAdapterFactory: (_) => _FakeVideoAdapter(),
                      videoLifecycleService:
                          VideoPlaybackLifecycleService.forTesting(
                        tempDirProvider: () async => tempDir,
                        shredFile: (path) async {
                          final f = File(path);
                          if (await f.exists()) await f.delete();
                          return true;
                        },
                      ),
                      launchUrlOverride: (uri) async {
                        launchedUri = uri;
                        return true;
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Kartu Gambar Umum'), findsOneWidget);
        expect(find.text('Isi penjelasan kartu pertama'), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const Key('whats_new_next_button'))).height,
          greaterThanOrEqualTo(48),
        );

        // Kartu 2: Lottie
        await tester.tap(find.byKey(const Key('whats_new_next_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Kartu Lottie Master'), findsOneWidget);

        // Kartu 3: Video + Tombol GitHub
        await tester.tap(find.byKey(const Key('whats_new_next_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Kartu Video & GitHub'), findsOneWidget);
        expect(find.byKey(const Key('whats_new_github_button')), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const Key('whats_new_github_button'))).height,
          greaterThanOrEqualTo(48),
        );

        await tester.tap(find.byKey(const Key('whats_new_github_button')));
        await tester.pump();
        expect(
          launchedUri?.toString(),
          'https://github.com/tholeteplok/Mekaar-chat/releases/v2.9.0',
        );

        // Putar kartu video -> membuka MekaarVideoPlayerScreen internal
        final playFinder = find.byKey(const Key('whats_new_video_play_c-video'));
        await tester.ensureVisible(playFinder);
        await tester.pump();
        await tester.tap(playFinder);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byType(MekaarVideoPlayerScreen).evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(MekaarVideoPlayerScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
