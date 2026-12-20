import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

void main() {
  group('Protokol v2 Fase 3B — Model, DB v10, Filter Kontrol, Anti-Downgrade',
      () {
    test('Message serialisasi & copyWith mendukung encryptionVersion & isControlEvent',
        () {
      final ts = DateTime.parse('2026-12-21T00:00:00Z');
      final msg = Message.fromJson({
        'id': 'm-v2-1',
        'room_id': 'r-1',
        'sender_id': 'u-1',
        'content': '{"v":2}',
        'msg_type': 'text',
        'is_encrypted': true,
        'encryption_version': 2,
        'is_control_event': true,
        'created_at': ts.toIso8601String(),
        'updated_at': ts.toIso8601String(),
      });

      expect(msg.encryptionVersion, 2);
      expect(msg.isControlEvent, isTrue);

      final json = msg.toJson();
      expect(json['encryption_version'], 2);
      expect(json['is_control_event'], isTrue);

      final copy = msg.copyWith(encryptionVersion: 3, isControlEvent: false);
      expect(copy.encryptionVersion, 3);
      expect(copy.isControlEvent, isFalse);
    });

    test('LocalMessageDatabase v10 mendefinisikan kolom v2 & indeks reply_to_id',
        () {
      final src = File('lib/data/services/local_message_database.dart')
          .readAsStringSync();
      expect(src, contains('_dbVersion = 10;'));
      expect(src, contains('if (oldVersion < 10)'));
      expect(src, contains('encryption_version INTEGER NOT NULL DEFAULT 0'));
      expect(src, contains('is_control_event INTEGER NOT NULL DEFAULT 0'));
      expect(src, contains('idx_local_messages_reply_to_id'));
      expect(src, contains('getRepliesForMessage'));
    });

    test('MessageNotificationListener memfilter is_control_event', () {
      final src = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      expect(src, contains("newRow['is_control_event'] as bool? ?? false"));
      expect(src, contains('isControlEvent || (msgType == \'system\' && isEncrypted)'));
    });

    test('ProtocolV2DowngradeBlockedException membawa konteks room & peer', () {
      const err = ProtocolV2DowngradeBlockedException(
        roomId: 'room-1',
        peerUserId: 'peer-2',
        message: 'Downgrade diblokir',
      );
      expect(err.toString(), contains('room-1'));
      expect(err.toString(), contains('Downgrade diblokir'));
      expect(err.peerUserId, 'peer-2');
    });
  });
}
