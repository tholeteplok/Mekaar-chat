import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';

void main() {
  test('Round-trip JSON 5 varian event append-only & tolak versi != 2', () {
    final samples = [
      V2AppendOnlyEnvelope.text(body: 'Halo', replyToId: 'm0'),
      V2AppendOnlyEnvelope.media(
        attachment: {'object_name': 'blobs/u.bin', 'cipher_format': 'mkst-v2'},
        caption: 'Foto',
      ),
      V2AppendOnlyEnvelope.reaction(
        targetMessageId: 'm1',
        emoji: '👍',
        remove: false,
      ),
      V2AppendOnlyEnvelope.edit(
        targetMessageId: 'm1',
        newBody: 'Halo revisi',
        editedAtMs: 1766244000000,
      ),
      V2AppendOnlyEnvelope.liveLocationUpdate(
        sessionId: 'loc-1',
        lat: -6.2,
        lng: 106.8,
        accuracyM: 12.5,
        expiresAtMs: 1766247600000,
      ),
    ];

    expect(samples[0].isControlEvent, isFalse);
    expect(samples[1].isControlEvent, isFalse);
    expect(samples[2].isControlEvent, isTrue);
    expect(samples[3].isControlEvent, isTrue);
    expect(samples[4].isControlEvent, isTrue);

    for (final s in samples) {
      final decoded = V2AppendOnlyEnvelope.decodeJson(s.encodeJson());
      expect(decoded.version, 2);
      expect(decoded.type, s.type);
      expect(decoded.payload, s.payload);
    }

    expect(
      () => V2AppendOnlyEnvelope.decodeJson(
        '{"v":1,"payload":{"type":"text","body":"lama"}}',
      ),
      throwsFormatException,
    );
  });

  test('Reducer edit & reaction idempoten dan tahan out-of-order', () {
    final ts = DateTime.parse('2026-12-21T00:00:00Z');
    var msg = Message(
      id: 'm1',
      roomId: 'r1',
      senderId: 'alice',
      content: 'awal',
      type: MessageType.text,
      isEncrypted: true,
      encryptionVersion: 2,
      createdAt: ts,
      updatedAt: ts,
    );

    final editNew = V2AppendOnlyEnvelope.edit(
      targetMessageId: 'm1',
      newBody: 'revisi 2',
      editedAtMs: 2000,
    );
    final editOld = V2AppendOnlyEnvelope.edit(
      targetMessageId: 'm1',
      newBody: 'revisi 1',
      editedAtMs: 1000,
    );

    msg = applyAppendOnlyControlEventToMessage(
      target: msg,
      event: editNew,
      actorUserId: 'alice',
    );
    expect(msg.content, 'revisi 2');
    // Edit lebih lama tidak boleh menimpa edit baru.
    msg = applyAppendOnlyControlEventToMessage(
      target: msg,
      event: editOld,
      actorUserId: 'alice',
    );
    expect(msg.content, 'revisi 2');

    final reactAdd = V2AppendOnlyEnvelope.reaction(
      targetMessageId: 'm1',
      emoji: '👍',
      remove: false,
    );
    msg = applyAppendOnlyControlEventToMessage(
      target: msg,
      event: reactAdd,
      actorUserId: 'bob',
    );
    msg = applyAppendOnlyControlEventToMessage(
      target: msg,
      event: reactAdd,
      actorUserId: 'bob',
    );
    expect(msg.reactions['👍'], ['bob']);

    final reactRemove = V2AppendOnlyEnvelope.reaction(
      targetMessageId: 'm1',
      emoji: '👍',
      remove: true,
    );
    msg = applyAppendOnlyControlEventToMessage(
      target: msg,
      event: reactRemove,
      actorUserId: 'bob',
    );
    expect(msg.reactions.containsKey('👍'), isFalse);
  });

  test('Reducer live location memangkas sesi kedaluwarsa', () {
    final fresh = V2AppendOnlyEnvelope.liveLocationUpdate(
      sessionId: 'loc-fresh',
      lat: -6.2,
      lng: 106.8,
      accuracyM: 8.0,
      expiresAtMs: 5000,
    );
    final map = applyLiveLocationEvent(
      current: {
        'loc-old': const V2LiveLocationPoint(
          sessionId: 'loc-old',
          lat: 0,
          lng: 0,
          accuracyM: 10,
          expiresAtMs: 1000,
        ),
      },
      event: fresh,
      nowMs: 2000,
    );
    expect(map.containsKey('loc-old'), isFalse);
    expect(map['loc-fresh']?.lat, -6.2);
  });
}
