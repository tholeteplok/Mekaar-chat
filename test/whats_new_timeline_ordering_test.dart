import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/data/models/whats_new_feed_model.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/chat/providers/whats_new_feed_provider.dart';
import 'package:mekaar_chat/features/chat/utils/chat_list_whats_new_ordering.dart';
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
    tempDir = await Directory.systemTemp.createTemp('mekaar_wn_timeline_');
  });

  tearDown(() async {
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  WhatsNewRelease makeRelease({
    required String version,
    required DateTime publishedAt,
    List<WhatsNewCard>? cards,
  }) {
    return WhatsNewRelease(
      id: 'rel-$version',
      version: version,
      titleId: 'Rilis $version',
      titleEn: 'Release $version',
      publishedAt: publishedAt.toUtc(),
      githubUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v$version',
      isActive: true,
      cards: cards ?? const [],
    );
  }

  group('Urutan waktu daftar chat (mergeChatRoomsWithWhatsNew)', () {
    test('rilis baru naik ke atas non-pin, pesan lebih baru menimpanya', () {
      final rooms = [
        {
          'id': 'room-newest',
          'name': 'Budi',
          'timestamp': DateTime.utc(2026, 12, 14, 15, 0).toIso8601String(),
        },
        {
          'id': 'room-older',
          'name': 'Ani',
          'timestamp': DateTime.utc(2026, 12, 14, 10, 0).toIso8601String(),
        },
      ];
      final releaseNewerThanAll = makeRelease(
        version: '2.12.0',
        publishedAt: DateTime.utc(2026, 12, 14, 16, 0),
      );

      final topResult = mergeChatRoomsWithWhatsNew(
        orderedRooms: rooms,
        pinnedRoomIds: const {},
        whatsNewRelease: releaseNewerThanAll,
        includeWhatsNew: true,
      );
      expect(topResult[0], isA<WhatsNewContactEntry>());
      expect((topResult[1] as ChatRoomEntry).room['id'], 'room-newest');
      expect((topResult[2] as ChatRoomEntry).room['id'], 'room-older');

      // Pesan kontak lebih baru datang -> menimpa baris Apa yang Baru
      final releaseOlderThanBudi = makeRelease(
        version: '2.12.0',
        publishedAt: DateTime.utc(2026, 12, 14, 12, 0),
      );
      final overtakenResult = mergeChatRoomsWithWhatsNew(
        orderedRooms: rooms,
        pinnedRoomIds: const {},
        whatsNewRelease: releaseOlderThanBudi,
        includeWhatsNew: true,
      );
      expect((overtakenResult[0] as ChatRoomEntry).room['id'], 'room-newest');
      expect(overtakenResult[1], isA<WhatsNewContactEntry>());
      expect((overtakenResult[2] as ChatRoomEntry).room['id'], 'room-older');
    });

    test('obrolan tersemat (pinned) tetap di atas baris Apa yang Baru', () {
      final rooms = [
        {
          'id': 'room-pinned',
          'name': 'Pin',
          'timestamp': DateTime.utc(2026, 12, 10, 8, 0).toIso8601String(),
        },
        {
          'id': 'room-normal',
          'name': 'Normal',
          'timestamp': DateTime.utc(2026, 12, 14, 9, 0).toIso8601String(),
        },
      ];
      final release = makeRelease(
        version: '2.12.0',
        publishedAt: DateTime.utc(2026, 12, 14, 12, 0),
      );

      final merged = mergeChatRoomsWithWhatsNew(
        orderedRooms: rooms,
        pinnedRoomIds: const {'room-pinned'},
        whatsNewRelease: release,
        includeWhatsNew: true,
      );
      expect((merged[0] as ChatRoomEntry).room['id'], 'room-pinned');
      expect(merged[1], isA<WhatsNewContactEntry>());
      expect((merged[2] as ChatRoomEntry).room['id'], 'room-normal');
    });

    test('pencarian daftar chat mencocokkan nama aktif + alias lintas bahasa', () {
      expect(matchesWhatsNewSearchQuery(query: '', isEnglish: false), isTrue);
      expect(matchesWhatsNewSearchQuery(query: 'apa yang baru', isEnglish: false), isTrue);
      expect(matchesWhatsNewSearchQuery(query: 'baru', isEnglish: false), isTrue);
      expect(matchesWhatsNewSearchQuery(query: "what's new", isEnglish: false), isTrue);
      expect(matchesWhatsNewSearchQuery(query: 'whats new', isEnglish: false), isTrue);
      expect(matchesWhatsNewSearchQuery(query: 'apa yang', isEnglish: true), isTrue);
      expect(matchesWhatsNewSearchQuery(query: 'budi', isEnglish: false), isFalse);
      expect(matchesWhatsNewSearchQuery(query: 'budi', isEnglish: true), isFalse);
    });
  });

  group('Akumulasi riwayat lokal, badge & mode (Opsi 2)', () {
    test('akumulasi multi-rilis terlama->terbaru, markOpened hapus badge tanpa hapus baris', () async {
      final bytesA = utf8.encode('media-a');
      final shaA = crypto.sha256.convert(bytesA).toString();
      final bytesB = utf8.encode('media-b');
      final shaB = crypto.sha256.convert(bytesB).toString();

      var activeVersion = '2.11.0';
      final service = WhatsNewFeedService(
        httpClient: MockClient((req) async {
          if (req.url.path.contains('a.webp')) {
            return http.Response.bytes(bytesA, 200);
          }
          return http.Response.bytes(bytesB, 200);
        }),
        cacheDirProvider: () async => tempDir,
        catalogFetcher: (space) async {
          if (activeVersion == '2.11.0') {
            return {
              'release': {
                'id': 'rel-211',
                'version': '2.11.0',
                'title_id': 'Rilis Lama',
                'title_en': 'Old Release',
                'published_at': '2026-12-10T10:00:00Z',
                'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.11.0',
                'is_active': true,
              },
              'cards': [
                {
                  'id': 'c-old',
                  'release_id': 'rel-211',
                  'sort_order': 1,
                  'audience': 'all',
                  'media_type': 'image',
                  'media_url': 'https://media.rhytmu.space/releases/v2.11.0/a.webp',
                  'sha256': shaA,
                  'bytes': bytesA.length,
                  'caption_id': 'Lama\nIsi lama',
                  'caption_en': 'Old\nOld body',
                },
              ],
            };
          }
          return {
            'release': {
              'id': 'rel-212',
              'version': '2.12.0',
              'title_id': 'Rilis Baru',
              'title_en': 'New Release',
              'published_at': '2026-12-14T12:00:00Z',
              'github_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.12.0',
              'is_active': true,
            },
            'cards': [
              if (space == VaultSpace.master)
                {
                  'id': 'c-master',
                  'release_id': 'rel-212',
                  'sort_order': 1,
                  'audience': 'master_only',
                  'media_type': 'image',
                  'media_url': 'https://media.rhytmu.space/releases/v2.12.0/b.webp',
                  'sha256': shaB,
                  'bytes': bytesB.length,
                  'caption_id': 'Master\nKhusus Master',
                  'caption_en': 'Master\nMaster only',
                },
              {
                'id': 'c-all',
                'release_id': 'rel-212',
                'sort_order': 2,
                'audience': 'all',
                'media_type': 'image',
                'media_url': 'https://media.rhytmu.space/releases/v2.12.0/a.webp',
                'sha256': shaA,
                'bytes': bytesA.length,
                'caption_id': 'Umum\nUntuk semua',
                'caption_en': 'Public\nFor all',
              },
            ],
          };
        },
      );

      final notifier = WhatsNewFeedNotifier(
        service: service,
        initialSpace: VaultSpace.master,
        initialLocked: false,
      );
      await notifier.refresh();

      expect(notifier.state.historyReleases.map((r) => r.version).toList(), ['2.11.0']);
      expect(notifier.state.hasUnreadBadge, isTrue);

      // Rilis baru terbit -> akumulasi lokal 2.11.0 (atas) lalu 2.12.0 (bawah/terbaru)
      activeVersion = '2.12.0';
      await notifier.refresh();
      expect(
        notifier.state.historyReleases.map((r) => r.version).toList(),
        ['2.11.0', '2.12.0'],
      );
      expect(notifier.state.hasUnreadBadge, isTrue);

      // Tandai sudah dibuka -> badge hilang, baris & timeline tetap ada
      await notifier.markOpened();
      expect(notifier.state.hasUnreadBadge, isFalse);
      expect(notifier.state.hasVisibleFeed, isTrue);
      expect(notifier.state.historyReleases.length, 2);

      // Pindah ke Guest -> master_only tersaring di seluruh riwayat, badge tidak tampil
      notifier.handleLifecycleOrModeChange(
        space: VaultSpace.guest,
        isLocked: false,
      );
      final guestReleases = notifier.state.visibleReleasesFor(VaultSpace.guest);
      expect(guestReleases.length, 2);
      expect(
        guestReleases.expand((r) => r.cards).any((c) => c.audience == WhatsNewAudience.masterOnly),
        isFalse,
      );
      expect(notifier.state.hasUnreadBadge, isFalse);

      // Pindah ke Duress -> seluruh state kosong
      notifier.handleLifecycleOrModeChange(
        space: VaultSpace.duress,
        isLocked: false,
      );
      expect(notifier.state.hasVisibleFeed, isFalse);
      expect(notifier.state.visibleReleasesFor(VaultSpace.duress), isEmpty);
    });
  });
}
