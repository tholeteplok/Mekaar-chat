import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

void main() {
  late Directory tempDir;
  late File imageFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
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

    // Pindah ke Duress -> timeline tertutup otomatis
    authNotifier.setSpace(AuthUnlockMode.duress);
    feedNotifier.handleLifecycleOrModeChange(
      space: VaultSpace.duress,
      isLocked: false,
    );
    await tester.pumpAndSettle();
    expect(find.byType(WhatsNewTimelineScreen), findsNothing);
  });
}
