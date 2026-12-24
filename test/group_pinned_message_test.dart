import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pinned_message_bar.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';

Message _msg({
  String id = 'm1',
  String content = 'Aturan grup',
  MessageType type = MessageType.text,
  bool isDeleted = false,
  bool isSilentDeleted = false,
  bool isControlEvent = false,
  bool isViewOnce = false,
  bool isSending = false,
  String? replyToId,
  DateTime? createdAt,
}) {
  final ts = createdAt ?? DateTime.utc(2026, 12, 24, 10, 0);
  return Message(
    id: id,
    roomId: 'g1',
    senderId: 'owner_1',
    content: content,
    type: type,
    isDeleted: isDeleted,
    isSilentDeleted: isSilentDeleted,
    isControlEvent: isControlEvent,
    isViewOnce: isViewOnce,
    isSending: isSending,
    replyToId: replyToId,
    createdAt: ts,
    updatedAt: ts,
  );
}

void main() {
  group('shouldShowPinnedMessageBanner (Opsi A — E2EE Murni)', () {
    test('tersembunyi bila pinnedMessageId kosong', () {
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: null,
          pinnedMessageCreatedAt: DateTime.utc(2026, 12, 24, 10, 0),
          myHistoryClearedAt: null,
        ),
        isFalse,
      );
    });

    test('tampil untuk anggota lama tanpa history_cleared_at', () {
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'm1',
          pinnedMessageCreatedAt: DateTime.utc(2026, 12, 24, 10, 0),
          myHistoryClearedAt: null,
        ),
        isTrue,
      );
    });

    test('tersembunyi untuk anggota baru bila pesan dibuat <= history_cleared_at (termasuk re-pin)', () {
      final msgCreated = DateTime.utc(2026, 12, 24, 10, 0);
      final joinedAt = DateTime.utc(2026, 12, 24, 11, 0);
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'm_old',
          pinnedMessageCreatedAt: msgCreated,
          myHistoryClearedAt: joinedAt,
        ),
        isFalse,
      );
    });

    test('tampil untuk anggota baru bila pesan dibuat sesudah ia bergabung', () {
      final joinedAt = DateTime.utc(2026, 12, 24, 11, 0);
      final newMsgCreated = DateTime.utc(2026, 12, 24, 12, 5);
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'm_new',
          pinnedMessageCreatedAt: newMsgCreated,
          myHistoryClearedAt: joinedAt,
        ),
        isTrue,
      );
    });
  });

  group('isMessageEligibleForPin', () {
    test('mengizinkan pesan teks, gambar, dan berkas normal', () {
      expect(isMessageEligibleForPin(_msg(content: 'Halo tim')), isTrue);
      expect(
        isMessageEligibleForPin(_msg(type: MessageType.image, content: 'foto')),
        isTrue,
      );
      expect(
        isMessageEligibleForPin(_msg(type: MessageType.file, content: 'pdf')),
        isTrue,
      );
    });

    test('menolak pesan terhapus, sistem, kontrol, view-once, sending, sentinel, dan resend request', () {
      expect(isMessageEligibleForPin(_msg(isDeleted: true)), isFalse);
      expect(isMessageEligibleForPin(_msg(isSilentDeleted: true)), isFalse);
      expect(isMessageEligibleForPin(_msg(type: MessageType.system)), isFalse);
      expect(isMessageEligibleForPin(_msg(isControlEvent: true)), isFalse);
      expect(isMessageEligibleForPin(_msg(isViewOnce: true)), isFalse);
      expect(isMessageEligibleForPin(_msg(isSending: true)), isFalse);
      expect(
        isMessageEligibleForPin(
          _msg(content: GroupE2eeService.pendingKeySentinel),
        ),
        isFalse,
      );
      expect(
        isMessageEligibleForPin(
          _msg(content: GroupE2eeService.unrecoverableCounterSentinel),
        ),
        isFalse,
      );
      expect(
        isMessageEligibleForPin(
          _msg(content: GroupE2eeService.undecryptableSentinel),
        ),
        isFalse,
      );
      expect(
        isMessageEligibleForPin(
          _msg(
            content: GroupE2eeService.groupResendRequestText,
            replyToId: 'orig_1',
          ),
        ),
        isFalse,
      );
    });
  });

  group('formatPinnedMessagePreview', () {
    test('tidak pernah membocorkan sentinel atau ciphertext mentah', () {
      expect(
        formatPinnedMessagePreview(
          _msg(content: GroupE2eeService.pendingKeySentinel),
        ),
        'Pesan disematkan',
      );
      expect(
        formatPinnedMessagePreview(
          _msg(content: '[E2EE:abcdef123456]'),
        ),
        'Pesan disematkan',
      );
    });

    test('memformat tipe media secara ringkas', () {
      expect(
        formatPinnedMessagePreview(_msg(type: MessageType.voice)),
        'Pesan suara',
      );
      expect(
        formatPinnedMessagePreview(_msg(type: MessageType.file)),
        'Berkas',
      );
      expect(
        formatPinnedMessagePreview(_msg(type: MessageType.location)),
        'Lokasi',
      );
      expect(formatPinnedMessagePreview(null), 'Ketuk untuk melihat pesan disematkan');
    });
  });

  group('MekaarPinnedMessageBar widget', () {
    testWidgets('owner/admin melihat tombol lepas sematan dan bisa tap body/unpin', (tester) async {
      var tapped = 0;
      var unpinned = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MekaarPinnedMessageBar(
              previewText: 'Jadwal rapat pukul 19.00',
              senderName: 'Salma',
              canUnpin: true,
              onTap: () => tapped++,
              onUnpin: () => unpinned++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Pesan Disematkan • Salma'), findsOneWidget);
      expect(find.text('Jadwal rapat pukul 19.00'), findsOneWidget);
      expect(find.byKey(const ValueKey('pinned_message_unpin_button')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('pinned_message_bar_body')));
      await tester.pumpAndSettle();
      expect(tapped, 1);

      await tester.tap(find.byKey(const ValueKey('pinned_message_unpin_button')));
      await tester.pumpAndSettle();
      expect(unpinned, 1);
    });

    testWidgets('member biasa tidak melihat tombol lepas sematan', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MekaarPinnedMessageBar(
              previewText: 'Jadwal rapat pukul 19.00',
              canUnpin: false,
              onTap: () {},
              onUnpin: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('pinned_message_unpin_button')), findsNothing);
    });
  });

  test('Struktur migrasi 185 menegakkan SECURITY DEFINER, owner/admin, dan trigger auto-clear', () {
    final sql = File(
      'supabase/migrations/185_group_pinned_message_rpc.sql',
    ).readAsStringSync();
    expect(sql, contains('SECURITY DEFINER'));
    expect(sql, contains("v_role NOT IN ('owner', 'admin')"));
    expect(sql, contains("ERRCODE = '42501'"));
    expect(sql, contains("v_msg_type = 'system'"));
    expect(sql, contains('is_view_once'));
    expect(sql, contains('clear_pinned_message_on_delete'));
  });
}
