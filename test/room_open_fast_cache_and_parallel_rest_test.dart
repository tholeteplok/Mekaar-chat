import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Room open fast cache & parallel REST', () {
    test('room_kosong_sejenak_buka_via_notifikasi_2026_12_24', () async {
      final db = LocalMessageDatabase.instance;
      final clearAt = DateTime.parse('2026-12-24T00:30:00Z');
      final preJoinMsgAt = DateTime.parse('2026-12-24T00:20:00Z');
      final postJoinMsgAt = DateTime.parse('2026-12-24T00:45:00Z');

      await db.saveRoomHistoryClearedMeta('room-notif-20261224', clearAt);
      final meta = await db.getRoomHistoryClearedMeta('room-notif-20261224');

      expect(meta.isKnown, isTrue);
      expect(meta.historyClearedAt, clearAt);
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(
          preJoinMsgAt,
          meta.historyClearedAt,
        ),
        isFalse,
      );
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(
          postJoinMsgAt,
          meta.historyClearedAt,
        ),
        isTrue,
      );
    });

    test('unknown_room_stays_fail_closed_until_server_metadata', () async {
      final db = LocalMessageDatabase.instance;
      final meta = await db.getRoomHistoryClearedMeta('room-brand-new-unknown');

      expect(meta.isKnown, isFalse);
      expect(meta.historyClearedAt, isNull);
    });

    test('known_null_metadata_survives_network_failure', () async {
      final db = LocalMessageDatabase.instance;
      await db.saveRoomHistoryClearedMeta('room-known-null', null);
      final meta = await db.getRoomHistoryClearedMeta('room-known-null');

      expect(meta.isKnown, isTrue);
      expect(meta.historyClearedAt, isNull);
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(
          DateTime.parse('2026-12-24T00:00:00Z'),
          meta.historyClearedAt,
        ),
        isTrue,
      );
    });

    test('structural_parallel_rest_with_metadata_gate_and_v2_wait', () {
      final repoSrc = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();

      expect(
        repoSrc,
        contains('final Map<String, DateTime?> _lastKnownHistoryClearedAt = {};'),
      );
      expect(
        repoSrc,
        isNot(contains('_lastKnownHistoryClearedAt.remove(roomId)')),
      );
      expect(repoSrc, contains('getRoomHistoryClearedMeta(roomId)'));
      expect(repoSrc, contains('final metaFuture = loadMetadataAndApplyFilters();'));
      expect(repoSrc, contains('hasKnownPersistedMeta ? fetchRawLatestRows() : null;'));
      expect(repoSrc, contains('final metaOk = await metaFuture;'));

      final metaStart = repoSrc.indexOf('final metaFuture = loadMetadataAndApplyFilters();');
      final restStart = repoSrc.indexOf('hasKnownPersistedMeta ? fetchRawLatestRows() : null;');
      final awaitMeta = repoSrc.indexOf('final metaOk = await metaFuture;');
      expect(restStart, greaterThan(metaStart));
      expect(awaitMeta, greaterThan(restStart));

      expect(
        repoSrc,
        contains(
          'await ProtocolV2Service.instance.waitForInFlightBootstrap(',
        ),
      );
    });
  });
}
