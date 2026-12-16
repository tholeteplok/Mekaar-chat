import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';

void main() {
  group('Temuan Identitas Guardian & Kartu Video What\'s New', () {
    test('guardian_identitas_sama_dengan_kontak', () {
      Map<String, dynamic> baseRow({
        String profileKey = 'profiles',
        Map<String, dynamic>? profile,
        String? topLevelName,
        String? topLevelAvatarUrl,
      }) {
        return <String, dynamic>{
          'id': 'rel-1',
          'owner_id': 'owner-1',
          'guardian_id': 'guard-1',
          'permissions': const {'gps': true, 'mic': false, 'video': false},
          'storage_option': 'stream_only',
          'status': 'active',
          'created_at': '2026-12-16T10:00:00Z',
          'updated_at': '2026-12-16T10:00:00Z',
          if (profile != null) profileKey: profile,
          if (topLevelName != null) 'name': topLevelName,
          if (topLevelAvatarUrl != null) 'avatar_url': topLevelAvatarUrl,
        };
      }

      for (final profileKey in const ['profiles', 'guardian_profile']) {
        // (a) display_name menang atas full_name dan username; avatarUrl terbawa
        final a = Guardian.fromJson(
          baseRow(
            profileKey: profileKey,
            profile: const {
              'display_name': '  Salma  ',
              'full_name': 'Salma Lengkap',
              'username': 'mekaar',
              'avatar_url': 'https://cdn.example.com/salma.jpg',
            },
          ),
        );
        expect(a.name, 'Salma');
        expect(a.avatarUrl, 'https://cdn.example.com/salma.jpg');

        // (b) display_name kosong/spasi jatuh ke full_name
        final b = Guardian.fromJson(
          baseRow(
            profileKey: profileKey,
            profile: const {
              'display_name': '   ',
              'full_name': 'Salma Lengkap',
              'username': 'mekaar',
              'avatar_url': '   ',
            },
          ),
        );
        expect(b.name, 'Salma Lengkap');
        expect(b.avatarUrl, isNull);

        // (c) full_name kosong jatuh ke username
        final c = Guardian.fromJson(
          baseRow(
            profileKey: profileKey,
            profile: const {
              'display_name': '',
              'full_name': '   ',
              'username': 'mekaar',
            },
          ),
        );
        expect(c.name, 'mekaar');

        // (d) semua kosong jatuh ke 'User'
        final d = Guardian.fromJson(
          baseRow(
            profileKey: profileKey,
            profile: const {
              'display_name': '',
              'full_name': '',
              'username': '  ',
            },
          ),
        );
        expect(d.name, 'User');
      }

      // (e) tanpa profil -> nama 'User' dan avatarUrl null
      final e = Guardian.fromJson(baseRow());
      expect(e.name, 'User');
      expect(e.avatarUrl, isNull);

      // Tanpa profil dengan avatar_url tingkat atas tetap terbaca
      final topLevel = Guardian.fromJson(
        baseRow(
          topLevelName: 'Salma',
          topLevelAvatarUrl: 'https://cdn.example.com/top.jpg',
        ),
      );
      expect(topLevel.name, 'Salma');
      expect(topLevel.avatarUrl, 'https://cdn.example.com/top.jpg');

      // copyWith mempertahankan dan dapat memperbarui avatarUrl
      expect(
        e.copyWith(avatarUrl: 'https://cdn.example.com/new.jpg').avatarUrl,
        'https://cdn.example.com/new.jpg',
      );

      // Asersi struktural: select repository & penerusan imageUrl di list & swap
      final repoSrc = File(
        'lib/data/repositories/guardian_repository.dart',
      ).readAsStringSync();
      expect(repoSrc, contains('display_name, avatar_url'));

      final listSrc = File(
        'lib/features/guardian/screens/guardian_list_screen.dart',
      ).readAsStringSync();
      expect(listSrc, contains('imageUrl: guardian.avatarUrl'));

      final swapSrc = File(
        'lib/features/guardian/screens/swap_guardian_screen.dart',
      ).readAsStringSync();
      expect(swapSrc, contains('imageUrl: widget.guardian.avatarUrl'));
    });

    test('kartu_whats_new_video_tampil_utuh', () {
      final timelineSrc = File(
        'lib/features/chat/screens/whats_new_timeline_screen.dart',
      ).readAsStringSync();
      expect(timelineSrc, contains('aspectRatio: 3 / 2'));
      expect(timelineSrc, isNot(contains('aspectRatio: 4 / 3')));

      final sheetSrc = File(
        'lib/core/widgets/whats_new_feed_viewer_sheet.dart',
      ).readAsStringSync();
      expect(sheetSrc, contains('aspectRatio: 3 / 2'));
      expect(sheetSrc, isNot(contains('aspectRatio: 4 / 3')));

      final playerSrc = File(
        'lib/core/widgets/whats_new_inline_video_player.dart',
      ).readAsStringSync();
      expect(playerSrc, contains('BoxFit.contain'));
      expect(playerSrc, isNot(contains('BoxFit.cover')));
    });
  });
}
