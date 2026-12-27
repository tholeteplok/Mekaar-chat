import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/utils/whats_new_card_filter.dart';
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
      version: '2.13.0',
      buildNumber: '1',
      buildSignature: '',
    );
    tempDir = await Directory.systemTemp.createTemp('mekaar_fase5_wn_');
  });

  tearDown(() async {
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  String sha256Of(List<int> bytes) =>
      crypto.sha256.convert(bytes).toString().toLowerCase();

  Map<String, dynamic> buildThreeCardPayload({
    required String version,
    required List<int> img1Bytes,
    required List<int> img2Bytes,
    required List<int> vid3Bytes,
  }) {
    final manifest = jsonDecode(
      File('docs/whats_new/v2.13.0/manifest_fase5.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final cards = (manifest['cards'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final mediaByOrder = <int, ({List<int> bytes, String ext})>{
      1: (bytes: img1Bytes, ext: 'webp'),
      2: (bytes: img2Bytes, ext: 'webp'),
      3: (bytes: vid3Bytes, ext: 'mp4'),
    };
    return <String, dynamic>{
      'release': <String, dynamic>{
        'id': 'rel-$version',
        'version': version,
        'title_id': manifest['title_id'],
        'title_en': manifest['title_en'],
        'github_url': 'https://github.com/tholeteplok/Mekaar-chat/releases/tag/v$version',
        'published_at': '2026-12-16T08:00:00Z',
        'is_active': true,
      },
      'cards': cards.map((c) {
        final order = c['sort_order'] as int;
        final media = mediaByOrder[order]!;
        final hash = sha256Of(media.bytes);
        return <String, dynamic>{
          'id': 'card-$order',
          'release_id': 'rel-$version',
          'sort_order': order,
          'audience': c['audience'],
          'media_type': c['media_type'],
          'media_url':
              'https://media.rhytmu.space/releases/v$version/${order}_${hash.substring(0, 12)}.${media.ext}',
          'sha256': hash,
          'bytes': media.bytes.length,
          'caption_id': c['caption_id'],
          'caption_en': c['caption_en'],
        };
      }).toList(),
    };
  }

  group('Fase 5 — Manifest & Feed Rilis v2.13.0', () {
    test('manifest_rilis_penyamaan_tepat_tiga_kartu_audience_all', () {
      final file = File('docs/whats_new/v2.13.0/manifest_fase5.json');
      expect(file.existsSync(), isTrue);

      final manifest = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(manifest['version'], '2.13.0');
      expect(manifest['title_id'], 'Dua PIN untuk dua tampilan');
      expect(manifest['title_en'], 'Two PINs for two views');
      expect(
        manifest['github_url'],
        'https://github.com/tholeteplok/Mekaar-chat/releases/tag/v2.13.0',
      );

      final cards = (manifest['cards'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(cards, hasLength(3));
      expect(cards.map((c) => c['sort_order']).toList(), [1, 2, 3]);
      expect(cards.every((c) => c['audience'] == 'all'), isTrue);
      expect(cards.map((c) => c['media_type']).toList(), ['image', 'image', 'video']);
      expect(
        cards.map((c) => c['file']).toList(),
        [
          'kartu_poster1_dua_pin_draf.webp',
          'kartu_poster2_sos_draf.webp',
          'kartu_animasi_dua_pin.mp4',
        ],
      );

      for (final c in cards) {
        final cid = c['caption_id'] as String;
        final cen = c['caption_en'] as String;
        expect(isWhatsNewGithubNotesCard(captionId: cid, captionEn: cen), isFalse);
      }

      // Verifikasi teks persis dwibahasa (baris 1 judul tebal, newline tunggal)
      expect(
        cards[0]['caption_id'],
        'Dua PIN, tampilan setara\nSetiap akun kini membuat dua PIN sejak registrasi. PIN utama membuka semua kontak; PIN kedua membuka tampilan tanpa kontak yang disembunyikan — berikan PIN kedua bila diminta membuka aplikasi di depan orang lain. Menu dan pengaturan sama di kedua tampilan, panggilan kontak yang terlihat berdering seperti biasa, dan menghapus obrolan yang terlihat benar-benar menghapusnya.',
      );
      expect(
        cards[0]['caption_en'],
        'Two PINs, equal views\nEvery account now creates two PINs at registration. The main PIN opens all contacts; the second PIN opens a view without hidden contacts — give the second PIN if you are asked to open the app in front of someone else. Menus and settings are the same in both views, calls from visible contacts ring as usual, and deleting a visible chat really deletes it.',
      );
      expect(
        cards[1]['caption_id'],
        'SOS terlihat, aplikasi selalu terkunci\nPIN darurat dihapus; tombol SOS kini terlihat di kedua tampilan dan di layar PIN, tanpa panggilan tolong senyap lewat PIN khusus. Aplikasi selalu mengunci otomatis paling lama 15 menit dan tidak bisa dimatikan. Saklar Notifikasi saat aplikasi terkunci di Pengaturan: bawaan Aktif menampilkan pesan dan panggilan generik tanpa nama atau isi, Nonaktif menyenyapkannya sama sekali. Peringatan SOS tetap berbunyi generik.',
      );
      expect(
        cards[1]['caption_en'],
        'Visible SOS, always locked\nThe emergency PIN is removed; the SOS button is now visible in both views and on the PIN screen, with no silent help call through a special PIN. The app always locks automatically after 15 minutes at most and this cannot be turned off. The Notifications while locked switch in Settings: on by default it shows generic messages and calls with no name or content, off silences them entirely. SOS alerts still sound generically.',
      );
      expect(
        cards[2]['caption_id'],
        'Dua PIN, dua tampilan berbeda\nPIN kedua bukan PIN cadangan. Lihat cara PIN utama dan PIN kedua membuka tampilan yang berbeda di aplikasi yang sama.',
      );
      expect(
        cards[2]['caption_en'],
        'Two PINs, two different views\nThe second PIN is not a backup PIN. See how the main PIN and the second PIN open different views in the same app.',
      );
    });

    test('kartu_edukasi_auto_tampil_sekali_kedua_sesi', () async {
      final b1 = Uint8List.fromList(utf8.encode('poster-1-webp'));
      final b2 = Uint8List.fromList(utf8.encode('poster-2-webp'));
      final b3 = Uint8List.fromList(utf8.encode('video-3-mp4'));
      final payload = buildThreeCardPayload(
        version: '2.13.0',
        img1Bytes: b1,
        img2Bytes: b2,
        vid3Bytes: b3,
      );

      final mockHttp = MockClient((req) async {
        final url = req.url.toString();
        if (url.endsWith('.mp4')) return http.Response.bytes(b3, 200);
        if (url.contains('/2_')) return http.Response.bytes(b2, 200);
        return http.Response.bytes(b1, 200);
      });

      final service = WhatsNewFeedService(
        httpClient: mockHttp,
        cacheDirProvider: () async => tempDir,
        appVersionProvider: () async => '2.13.0',
        catalogFetcher: (_) async => payload,
      );

      // Interleaving 1: update lalu buka sesi Guest dulu -> auto-tampil sekali,
      // kemudian pindah ke sesi Master -> tidak auto-tampil lagi.
      final notifier = WhatsNewFeedNotifier(
        service: service,
        initialSpace: VaultSpace.guest,
        initialLocked: false,
      );
      await notifier.refresh();
      expect(await notifier.consumeAutoShowIfEligible(), isTrue);
      expect(await notifier.isAutoShowEligible(), isFalse);

      notifier.handleLifecycleOrModeChange(
        space: VaultSpace.master,
        isLocked: false,
      );
      await notifier.refresh();
      expect(await notifier.consumeAutoShowIfEligible(), isFalse);
      notifier.dispose();

      // Interleaving 2: reset prefs, buka Master dulu -> auto-tampil sekali,
      // kemudian pindah ke Guest -> tidak auto-tampil lagi.
      SharedPreferences.setMockInitialValues({});
      final notifier2 = WhatsNewFeedNotifier(
        service: service,
        initialSpace: VaultSpace.master,
        initialLocked: false,
      );
      await notifier2.refresh();
      expect(await notifier2.consumeAutoShowIfEligible(), isTrue);
      notifier2.handleLifecycleOrModeChange(
        space: VaultSpace.guest,
        isLocked: false,
      );
      await notifier2.refresh();
      expect(await notifier2.consumeAutoShowIfEligible(), isFalse);
      notifier2.dispose();
    });

    test('timeline_feed_sama_master_guest', () async {
      final b1 = Uint8List.fromList(utf8.encode('poster-1-webp'));
      final b2 = Uint8List.fromList(utf8.encode('poster-2-webp'));
      final b3 = Uint8List.fromList(utf8.encode('video-3-mp4'));
      final payload = buildThreeCardPayload(
        version: '2.13.0',
        img1Bytes: b1,
        img2Bytes: b2,
        vid3Bytes: b3,
      );

      final mockHttp = MockClient((req) async {
        final url = req.url.toString();
        if (url.endsWith('.mp4')) return http.Response.bytes(b3, 200);
        if (url.contains('/2_')) return http.Response.bytes(b2, 200);
        return http.Response.bytes(b1, 200);
      });

      final service = WhatsNewFeedService(
        httpClient: mockHttp,
        cacheDirProvider: () async => tempDir,
        appVersionProvider: () async => '2.13.0',
        catalogFetcher: (_) async => payload,
      );

      final masterNotifier = WhatsNewFeedNotifier(
        service: service,
        initialSpace: VaultSpace.master,
        initialLocked: false,
      );
      await masterNotifier.refresh();
      final masterIds =
          masterNotifier.state.verifiedCards.map((c) => c.id).toList();
      expect(masterIds, ['card-1', 'card-2', 'card-3']);

      masterNotifier.handleLifecycleOrModeChange(
        space: VaultSpace.guest,
        isLocked: false,
      );
      await masterNotifier.refresh();
      final guestIds =
          masterNotifier.state.verifiedCards.map((c) => c.id).toList();
      expect(guestIds, equals(masterIds));
      masterNotifier.dispose();
    });

    test('kartu_rilis_baru_tidak_tampil_di_versi_lama', () async {
      final b1 = Uint8List.fromList(utf8.encode('poster-1-webp'));
      final b2 = Uint8List.fromList(utf8.encode('poster-2-webp'));
      final b3 = Uint8List.fromList(utf8.encode('video-3-mp4'));
      final payload = buildThreeCardPayload(
        version: '2.13.0',
        img1Bytes: b1,
        img2Bytes: b2,
        vid3Bytes: b3,
      );

      var installed = '2.12.0';
      var downloadCalls = 0;
      final mockHttp = MockClient((req) async {
        downloadCalls++;
        final url = req.url.toString();
        if (url.endsWith('.mp4')) return http.Response.bytes(b3, 200);
        if (url.contains('/2_')) return http.Response.bytes(b2, 200);
        return http.Response.bytes(b1, 200);
      });

      final service = WhatsNewFeedService(
        httpClient: mockHttp,
        cacheDirProvider: () async => tempDir,
        appVersionProvider: () async => installed,
        catalogFetcher: (_) async => payload,
      );

      final notifier = WhatsNewFeedNotifier(
        service: service,
        initialSpace: VaultSpace.master,
        initialLocked: false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(notifier.state.release, isNull);
      expect(notifier.state.verifiedCards, isEmpty);
      expect(notifier.state.hasUnreadBadge, isFalse);
      expect(notifier.state.shouldAutoOpenOnce, isFalse);
      expect(downloadCalls, 0);

      installed = '2.13.0';
      await notifier.refresh();
      expect(notifier.state.release?.version, '2.13.0');
      expect(notifier.state.verifiedCards, hasLength(3));
      expect(downloadCalls, 3);
      notifier.dispose();
    });

    test('Pagar redaksi WHATSNEW.md, manifest, dan Tentang Mekaar', () {
      final whatsNew = File('WHATSNEW.md').readAsStringSync();
      final lines = whatsNew
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      expect(lines.length, inInclusiveRange(1, 6));
      for (final line in lines) {
        expect(
          RegExp(r'^- (Fitur baru|Perbaikan|Tampilan|Kecepatan): .+ — .+$')
              .hasMatch(line),
          isTrue,
          reason: 'Format baris WHATSNEW harus sesuai AGENTS.md: $line',
        );
      }

      final manifest = File(
        'docs/whats_new/v2.13.0/manifest_fase5.json',
      ).readAsStringSync();
      for (final forbidden in const [
        'master_only',
        'tersaring dari feed',
        'perlindungan layar',
      ]) {
        expect(whatsNew.toLowerCase().contains(forbidden), isFalse);
        expect(manifest.toLowerCase().contains(forbidden), isFalse);
      }

      final about = File(
        'lib/features/settings/screens/about_mekaar_screen.dart',
      ).readAsStringSync();
      expect(about.toLowerCase().contains('duress'), isFalse);
      expect(about.contains('Model Dua PIN'), isTrue);
      expect(
        about.contains('maks 30 menit') ||
            about.contains('maksimal') ||
            about.contains('paling lama 30 menit'),
        isTrue,
      );
      expect(
        about.contains('Notifikasi Privat') ||
            about.contains('Notifikasi saat aplikasi terkunci'),
        isTrue,
      );
    });
  });
}
