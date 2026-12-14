import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('P4 — Pensiun Jalur WHATSNEW Teks & Penanda Versi Feed', () {
    test('grep jalur lama WHATSNEW teks di lib/ == nol', () {
      const retiredSymbols = <String>[
        'PostUpdateWhatsNew',
        'MekaarUpdateBottomSheet.showWhatsNew',
        'showWhatsNew(',
        '_WhatsNewSheet',
        'checkAndConsumePostUpdateWhatsNew',
        'cacheReleaseNotesForVersion',
      ];
      final libDir = Directory('lib');
      final violations = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final trimmed = lines[i].trimLeft();
          if (trimmed.startsWith('//')) continue;
          for (final symbol in retiredSymbols) {
            if (lines[i].contains(symbol)) {
              violations.add('${entity.path}:${i + 1}: mengandung "$symbol"');
            }
          }
        }
      }
      expect(violations, isEmpty);
    });

    test(
      'once-show beralih ke feed: tampil 1x di Master, tidak terkonsumsi di Guest & Duress',
      () async {
        SharedPreferences.setMockInitialValues({});
        final service = WhatsNewFeedService();

        // 1. Guest & Duress tidak memicu auto-show dan tidak mengonsumsi penanda
        expect(
          await service.consumeAutoShowIfEligible(
            releaseVersion: '2.9.0',
            space: VaultSpace.guest,
          ),
          isFalse,
        );
        expect(
          await service.consumeAutoShowIfEligible(
            releaseVersion: '2.9.0',
            space: VaultSpace.duress,
          ),
          isFalse,
        );

        // 2. Master tetap mendapat 1x auto-show untuk v2.9.0
        expect(
          await service.consumeAutoShowIfEligible(
            releaseVersion: '2.9.0',
            space: VaultSpace.master,
          ),
          isTrue,
        );

        // 3. Pemanggilan kedua pada versi sama -> false
        expect(
          await service.consumeAutoShowIfEligible(
            releaseVersion: '2.9.0',
            space: VaultSpace.master,
          ),
          isFalse,
        );

        // 4. Versi baru 2.9.1 -> kembali tampil 1x di Master
        expect(
          await service.consumeAutoShowIfEligible(
            releaseVersion: '2.9.1',
            space: VaultSpace.master,
          ),
          isTrue,
        );
      },
    );
  });
}
