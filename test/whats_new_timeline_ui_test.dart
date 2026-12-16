import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/core/widgets/whats_new_chat_list_tile.dart';
import 'package:mekaar_chat/core/widgets/whats_new_inline_video_player.dart';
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

  void setSpace(AuthUnlockMode mode) {
    state = state.copyWith(unlockMode: mode);
  }
}

class _FakeInlineAdapter implements WhatsNewInlinePlaybackAdapter {
  _FakeInlineAdapter({this.durationOverride = const Duration(seconds: 12)});

  final Duration durationOverride;
  final ValueNotifier<Duration> _position = ValueNotifier<Duration>(Duration.zero);
  bool _initialized = false;
  bool _disposed = false;
  bool isPlaying = false;
  double volume = 1.0;
  bool looping = false;

  void emitPosition(Duration pos) {
    if (_disposed) return;
    _position.value = pos;
  }

  @override
  bool get isInitialized => _initialized;

  @override
  Duration get duration => durationOverride;

  @override
  Size get size => const Size(1440, 960);

  @override
  ValueListenable<Duration> get positionListenable => _position;

  @override
  Future<void> initialize() async {
    _initialized = true;
  }

  @override
  Future<void> setVolume(double v) async {
    volume = v;
  }

  @override
  Future<void> setLooping(bool l) async {
    looping = l;
  }

  @override
  Future<void> play() async {
    isPlaying = true;
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    isPlaying = false;
    _position.dispose();
  }

  @override
  Widget buildView(BuildContext context) =>
      const ColoredBox(color: Colors.black);
}

void main() {
  late Directory tempDir;
  late File imageFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Mekaar',
      packageName: 'com.mekaar.chat',
      version: '2.12.0',
      buildNumber: '1',
      buildSignature: '',
    );
    tempDir = await Directory.systemTemp.createTemp('mekaar_wn_ui_');
    imageFile = File('${tempDir.path}/card_img.webp')
      ..writeAsBytesSync([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00]);
  });

  tearDown(() async {
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  WhatsNewFeedService buildMultiReleaseService() {
    final imgBytes = imageFile.readAsBytesSync();
    final sha = crypto.sha256.convert(imgBytes).toString();
    var version = '2.11.0';
    return WhatsNewFeedService(
      httpClient: MockClient((_) async => http.Response.bytes(imgBytes, 200)),
      cacheDirProvider: () async => tempDir,
      catalogFetcher: (space) async {
        if (version == '2.11.0') {
          version = '2.12.0';
          return {
            'release': {
              'id': 'rel-211',
              'version': '2.11.0',
              'title_id': 'Rilis Sebelumnya',
              'title_en': 'Previous Release',
              'published_at': '2026-12-10T10:00:00Z',
              'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.11.0',
              'is_active': true,
            },
            'cards': [
              {
                'id': 'card-old',
                'release_id': 'rel-211',
                'sort_order': 1,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/releases/v2.11.0/1.webp',
                'sha256': sha,
                'bytes': imgBytes.length,
                'caption_id': 'Kartu Lama\nPenjelasan fitur rilis lama',
                'caption_en': 'Old Card\nOld release details',
              },
            ],
          };
        }
        return {
          'release': {
            'id': 'rel-212',
            'version': '2.12.0',
            'title_id': 'Pembaruan Terbaru',
            'title_en': 'Latest Update',
            'published_at': '2026-12-14T12:00:00Z',
            'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.12.0',
            'is_active': true,
          },
          'cards': [
            if (space == VaultSpace.master)
              {
                'id': 'card-master',
                'release_id': 'rel-212',
                'sort_order': 1,
                'audience': 'master_only',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/releases/v2.12.0/1.webp',
                'sha256': sha,
                'bytes': imgBytes.length,
                'caption_id': 'Catatan Master\nHanya untuk Master',
                'caption_en': 'Master Note\nMaster only note',
              },
            {
              'id': 'card-new',
              'release_id': 'rel-212',
              'sort_order': 2,
              'audience': 'all',
              'media_type': 'video',
              'media_url': 'https://media.rhytmu.space/releases/v2.12.0/2.mp4',
              'sha256': sha,
              'bytes': imgBytes.length,
              'caption_id': 'Pemutar Video Internal\nVideo obrolan diputar di dalam aplikasi',
              'caption_en': 'Internal Video Player\nChat videos play inside Mekaar',
            },
          ],
        };
      },
    );
  }

  Widget wrapWithApp({
    required Widget child,
    required Locale locale,
    _StubAuthNotifier? authNotifier,
    WhatsNewFeedNotifier? feedNotifier,
    double textScale = 1.0,
  }) {
    final app = MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('id'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: MekaarTheme.lightTheme(),
      routes: {
        AppRoutes.whatsNewDetail: (_) => const WhatsNewContactDetailScreen(),
      },
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: child,
      ),
    );
    if (authNotifier == null || feedNotifier == null) return app;
    return ProviderScope(
      overrides: [
        authProvider.overrideWith((_) => authNotifier),
        whatsNewFeedProvider.overrideWith((_) => feedNotifier),
      ],
      child: app,
    );
  }

  testWidgets('WhatsNewChatListTile mengikuti bahasa aplikasi, pratinjau versi, dan badge', (tester) async {
    await tester.pumpWidget(
      wrapWithApp(
        locale: const Locale('id'),
        child: Scaffold(
          body: WhatsNewChatListTile(
            version: '2.12.0',
            showNewBadge: true,
            publishedAt: DateTime.utc(2026, 12, 14, 12, 0),
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.text('Apa yang Baru'), findsOneWidget);
    expect(find.text('Yang baru di v2.12.0'), findsOneWidget);
    expect(find.byKey(const Key('whats_new_unread_badge')), findsOneWidget);
    expect(tester.getSize(find.byKey(const Key('whats_new_chat_list_tile'))).height, greaterThanOrEqualTo(64));

    await tester.pumpWidget(
      wrapWithApp(
        locale: const Locale('en'),
        child: Scaffold(
          body: WhatsNewChatListTile(
            version: '2.12.0',
            showNewBadge: false,
            publishedAt: DateTime.utc(2026, 12, 14, 12, 0),
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.text("What's New"), findsOneWidget);
    expect(find.text("What's new in v2.12.0"), findsOneWidget);
    expect(find.byKey(const Key('whats_new_unread_badge')), findsNothing);
  });

  testWidgets('Timeline tanpa komposer, label jujur, rilis lama terjangkau, target >=48dp, skala 2.0', (tester) async {
    final service = buildMultiReleaseService();
    final authNotifier = _StubAuthNotifier(
      AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
    );
    final feedNotifier = WhatsNewFeedNotifier(
      service: service,
      initialSpace: VaultSpace.master,
      initialLocked: false,
    );
    // Muat 2.11.0 lalu akumulasi 2.12.0
    await tester.runAsync(() async {
      await feedNotifier.refresh();
      await feedNotifier.refresh();
    });

    await tester.pumpWidget(
      wrapWithApp(
        locale: const Locale('id'),
        authNotifier: authNotifier,
        feedNotifier: feedNotifier,
        textScale: 2.0,
        child: const WhatsNewTimelineScreen(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing);
    expect(find.text('Hanya Mekaar yang bisa mengirim pesan'), findsOneWidget);
    expect(find.byKey(const Key('whats_new_release_block_2.12.0')), findsOneWidget);
    expect(find.byKey(const Key('whats_new_github_2.12.0')), findsNothing);
    expect(find.byType(WhatsNewInlineVideoPlayer), findsOneWidget);
    expect(find.byKey(const Key('whats_new_timeline_video_card-new')), findsOneWidget);

    final appBar = tester.widget<CustomAppBar>(find.byType(CustomAppBar));
    expect(appBar.avatarAssetPath, 'assets/logo/app_icon.webp');
    expect(appBar.avatarInitial, isNull);

    // Gulir ke atas (reverse ListView) untuk mencapai rilis lama 2.11.0
    await tester.scrollUntilVisible(
      find.byKey(const Key('whats_new_release_block_2.11.0')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('whats_new_release_block_2.11.0')), findsOneWidget);

    // Target sentuh header info resmi >= 48dp
    final headerSize = tester.getSize(find.byKey(const Key('whats_new_timeline_header')));
    expect(headerSize.width, greaterThanOrEqualTo(48));
    expect(headerSize.height, greaterThanOrEqualTo(48));

    // Ketuk header -> buka detail kontak resmi tanpa tombol panggilan/pesan
    await tester.tap(find.byKey(const Key('whats_new_timeline_header')));
    await tester.pumpAndSettle();
    expect(find.byType(WhatsNewContactDetailScreen), findsOneWidget);
    expect(find.byKey(const Key('whats_new_detail_github_button')), findsOneWidget);
    expect(find.text('Panggilan'), findsNothing);
    expect(find.text('Video'), findsNothing);
  });

  testWidgets('Interleaving: timeline terbuka lalu duress -> tertutup tanpa sisa master_only', (tester) async {
    final service = buildMultiReleaseService();
    final authNotifier = _StubAuthNotifier(
      AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
    );
    final feedNotifier = WhatsNewFeedNotifier(
      service: service,
      initialSpace: VaultSpace.master,
      initialLocked: false,
    );
    await tester.runAsync(() async {
      await feedNotifier.refresh();
      await feedNotifier.refresh();
    });

    await tester.pumpWidget(
      wrapWithApp(
        locale: const Locale('id'),
        authNotifier: authNotifier,
        feedNotifier: feedNotifier,
        child: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const WhatsNewTimelineScreen(),
                  ),
                );
              },
              child: const Text('Buka'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Buka'));
    await tester.pumpAndSettle();
    expect(find.byType(WhatsNewTimelineScreen), findsOneWidget);
    expect(find.text('Catatan Master'), findsOneWidget);

    // Pindah ke Guest -> master_only tersaring
    authNotifier.setSpace(AuthUnlockMode.decoy);
    feedNotifier.handleLifecycleOrModeChange(
      space: VaultSpace.guest,
      isLocked: false,
    );
    await tester.pumpAndSettle();
    expect(find.text('Catatan Master'), findsNothing);
    expect(find.text('Pemutar Video Internal'), findsOneWidget);
  });

  group('Mini player gerbang visibilitas, lifecycle, koordinator tunggal & ikon Solar', () {
    testWidgets('gulir keluar jeda, kunci/background jeda, ikon jeda Solar, kurangi-animasi tidak autoplay', (tester) async {
      final adapters = <_FakeInlineAdapter>[];
      final coordinator = WhatsNewInlineVideoCoordinator.isolated();
      final scrollController = ScrollController();

      Future<void> pumpPlayer({
        required bool playbackAllowed,
        required bool disableAnimations,
        Object? modeScopeKey,
      }) async {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('id'),
            supportedLocales: const [Locale('id'), Locale('en')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            home: MediaQuery(
              data: MediaQueryData(
                size: const Size(400, 800),
                disableAnimations: disableAnimations,
              ),
              child: Scaffold(
                body: ListView(
                  controller: scrollController,
                  children: [
                    SizedBox(
                      height: 240,
                      child: WhatsNewInlineVideoPlayer(
                        file: imageFile,
                        playbackAllowed: playbackAllowed,
                        modeScopeKey: modeScopeKey,
                        coordinator: coordinator,
                        adapterFactory: (_) {
                          final a = _FakeInlineAdapter();
                          adapters.add(a);
                          return a;
                        },
                        onOpenFullscreen: () {},
                      ),
                    ),
                    const SizedBox(height: 1200),
                  ],
                ),
              ),
            ),
          ),
        );
      }

      // 1. Reduce motion -> tidak autoplay
      await pumpPlayer(
        playbackAllowed: true,
        disableAnimations: true,
        modeScopeKey: 'master',
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(adapters.last.isPlaying, isFalse);

      // 2. Normal -> autoplay aktif & memakai ikon jeda Solar (MekaarIcons.pauseBold)
      await pumpPlayer(
        playbackAllowed: true,
        disableAnimations: false,
        modeScopeKey: 'master',
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(adapters.single.isPlaying, isTrue);
      expect(adapters.single.volume, 0.0);
      expect(adapters.single.looping, isTrue);
      expect(find.byIcon(MekaarIcons.pauseBold), findsOneWidget);

      // 3. Gulir keluar layar (>50% di luar viewport) -> otomatis jeda
      scrollController.jumpTo(180);
      await tester.pump();
      await tester.pump();
      expect(adapters.single.isPlaying, isFalse);

      // Gulir kembali masuk -> lanjut berputar
      scrollController.jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(adapters.single.isPlaying, isTrue);

      // 4. Aplikasi dilatarbelakangkan -> otomatis jeda
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(adapters.single.isPlaying, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(adapters.single.isPlaying, isTrue);

      // 5. Kunci aplikasi (playbackAllowed = false) -> otomatis jeda
      await pumpPlayer(
        playbackAllowed: false,
        disableAnimations: false,
        modeScopeKey: 'master',
      );
      await tester.pump();
      expect(adapters.single.isPlaying, isFalse);

      scrollController.dispose();
    });

    testWidgets('dua kartu video di viewport -> hanya satu pemutar aktif pada satu waktu', (tester) async {
      final adapters = <_FakeInlineAdapter>[];
      final coordinator = WhatsNewInlineVideoCoordinator.isolated();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                SizedBox(
                  height: 200,
                  child: WhatsNewInlineVideoPlayer(
                    file: imageFile,
                    coordinator: coordinator,
                    adapterFactory: (_) {
                      final a = _FakeInlineAdapter();
                      adapters.add(a);
                      return a;
                    },
                    onOpenFullscreen: () {},
                  ),
                ),
                SizedBox(
                  height: 200,
                  child: WhatsNewInlineVideoPlayer(
                    file: imageFile,
                    coordinator: coordinator,
                    adapterFactory: (_) {
                      final a = _FakeInlineAdapter();
                      adapters.add(a);
                      return a;
                    },
                    onOpenFullscreen: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(adapters.length, 2);
      final activeCount = adapters.where((a) => a.isPlaying).length;
      expect(activeCount, 1);
    });

    testWidgets(
      'countdown badge mini player What\'s New berhitung mundur (temuan lapangan 15 Des 2026)',
      (tester) async {
        late _FakeInlineAdapter adapter;
        final coordinator = WhatsNewInlineVideoCoordinator.isolated();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 200,
                child: WhatsNewInlineVideoPlayer(
                  file: imageFile,
                  coordinator: coordinator,
                  adapterFactory: (_) {
                    adapter = _FakeInlineAdapter();
                    return adapter;
                  },
                  onOpenFullscreen: () {},
                ),
              ),
            ),
          ),
        );

        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(find.text('00:12'), findsOneWidget);

        adapter.emitPosition(const Duration(seconds: 5));
        await tester.pump();
        expect(find.text('00:07'), findsOneWidget);

        adapter.emitPosition(const Duration(milliseconds: 11200));
        await tester.pump();
        expect(find.text('00:01'), findsOneWidget);

        adapter.emitPosition(const Duration(seconds: 13));
        await tester.pump();
        expect(find.text('00:00'), findsOneWidget);

        adapter.emitPosition(Duration.zero);
        await tester.pump();
        expect(find.text('00:12'), findsOneWidget);

        // Jeda di 5 detik + notify berulang tetap membekukan badge di 00:07
        adapter.emitPosition(const Duration(seconds: 5));
        await tester.pump();
        expect(find.text('00:07'), findsOneWidget);
        await tester.tap(find.byIcon(MekaarIcons.pauseBold));
        await tester.pump();
        expect(adapter.isPlaying, isFalse);
        adapter.emitPosition(const Duration(seconds: 9));
        await tester.pump();
        expect(find.text('00:07'), findsOneWidget);

        // Durasi nol -> tetap teks 'Video'
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 200,
                child: WhatsNewInlineVideoPlayer(
                  key: const ValueKey('zero-duration-player'),
                  file: imageFile,
                  coordinator: coordinator,
                  adapterFactory: (_) => _FakeInlineAdapter(
                    durationOverride: Duration.zero,
                  ),
                  onOpenFullscreen: () {},
                ),
              ),
            ),
          ),
        );
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(find.text('Video'), findsOneWidget);
      },
    );

    testWidgets(
      'Interleaving: ganti berkas dan dispose pemutar saat posisi berubah tanpa error',
      (tester) async {
        final adapters = <_FakeInlineAdapter>[];
        final coordinator = WhatsNewInlineVideoCoordinator.isolated();
        final fileB = File('${tempDir.path}/video_b.mp4')..writeAsBytesSync([1, 2, 3]);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 200,
                child: WhatsNewInlineVideoPlayer(
                  file: imageFile,
                  coordinator: coordinator,
                  adapterFactory: (_) {
                    final a = _FakeInlineAdapter();
                    adapters.add(a);
                    return a;
                  },
                  onOpenFullscreen: () {},
                ),
              ),
            ),
          ),
        );
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();

        // Ganti berkas saat adapter lama menerima posisi baru
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 200,
                child: WhatsNewInlineVideoPlayer(
                  file: fileB,
                  coordinator: coordinator,
                  adapterFactory: (_) {
                    final a = _FakeInlineAdapter();
                    adapters.add(a);
                    return a;
                  },
                  onOpenFullscreen: () {},
                ),
              ),
            ),
          ),
        );
        adapters.first.emitPosition(const Duration(seconds: 4));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();

        // Dispose seluruh widget lalu emit posisi pada adapter terakhir
        await tester.pumpWidget(const SizedBox.shrink());
        adapters.last.emitPosition(const Duration(seconds: 7));
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tombol jeda mini player terjangkau TalkBack (temuan 15 Des 2026)',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          late _FakeInlineAdapter adapter;
          final coordinator = WhatsNewInlineVideoCoordinator.isolated();

          await tester.pumpWidget(
            MaterialApp(
              locale: const Locale('id'),
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('id'), Locale('en')],
              home: Scaffold(
                body: SizedBox(
                  height: 200,
                  child: WhatsNewInlineVideoPlayer(
                    file: imageFile,
                    coordinator: coordinator,
                    adapterFactory: (_) {
                      adapter = _FakeInlineAdapter();
                      return adapter;
                    },
                    onOpenFullscreen: () {},
                  ),
                ),
              ),
            ),
          );

          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();

          expect(find.bySemanticsLabel('Putar video layar penuh'), findsOneWidget);
          final pauseFinder = find.bySemanticsLabel('Jeda pratinjau');
          expect(pauseFinder, findsOneWidget);
          expect(adapter.isPlaying, isTrue);

          // Aktifkan aksi jeda melalui pohon semantik (TalkBack)
          final pauseNode = tester.getSemantics(pauseFinder);
          tester.binding.pipelineOwner.semanticsOwner!.performAction(
            pauseNode.id,
            SemanticsAction.tap,
          );
          await tester.pumpAndSettle();

          expect(adapter.isPlaying, isFalse);
          expect(find.bySemanticsLabel('Putar pratinjau'), findsOneWidget);
          expect(find.bySemanticsLabel('Jeda pratinjau'), findsNothing);
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets(
      'Interleaving: jeda via TalkBack saat autoplay baru mulai -> keadaan akhir konsisten satu',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          late _FakeInlineAdapter adapter;
          final coordinator = WhatsNewInlineVideoCoordinator.isolated();

          await tester.pumpWidget(
            MaterialApp(
              locale: const Locale('id'),
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: const [Locale('id'), Locale('en')],
              home: Scaffold(
                body: SizedBox(
                  height: 200,
                  child: WhatsNewInlineVideoPlayer(
                    file: imageFile,
                    coordinator: coordinator,
                    adapterFactory: (_) {
                      adapter = _FakeInlineAdapter();
                      return adapter;
                    },
                    onOpenFullscreen: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump();

          final pauseFinder = find.bySemanticsLabel('Jeda pratinjau');
          if (pauseFinder.evaluate().isNotEmpty) {
            final pauseNode = tester.getSemantics(pauseFinder);
            tester.binding.pipelineOwner.semanticsOwner!.performAction(
              pauseNode.id,
              SemanticsAction.tap,
            );
            await tester.pumpAndSettle();
            expect(adapter.isPlaying, isFalse);
            expect(find.bySemanticsLabel('Putar pratinjau'), findsOneWidget);
          }
        } finally {
          handle.dispose();
        }
      },
    );
  });
}
