import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pinned_message_bar.dart';
import 'package:mekaar_chat/data/models/group_invitation_model.dart';

void main() {
  group('GroupInvitation model', () {
    test('parse json dan deteksi kedaluwarsa 7 hari secara deterministik UTC', () {
      final created = DateTime.utc(2026, 12, 24, 10, 0);
      final expires = created.add(const Duration(days: 7));
      final inv = GroupInvitation.fromJson({
        'id': 'inv_1',
        'room_id': 'room_1',
        'group_name': 'Tim Mekaar',
        'inviter_id': 'owner_1',
        'inviter_name': 'Salma',
        'inviter_username': 'salma',
        'created_at': created.toIso8601String(),
        'expires_at': expires.toIso8601String(),
      });

      expect(inv.groupName, 'Tim Mekaar');
      expect(inv.inviterName, 'Salma');
      expect(inv.isExpiredAt(created.add(const Duration(days: 6))), isFalse);
      expect(inv.isExpiredAt(expires), isTrue);
    });
  });

  group('Interleaving undangan grup pending & banner pesan disematkan', () {
    test('pesan yang disematkan saat penerima masih pending tetap tersembunyi sesudah terima', () {
      final pinnedMsgCreatedAt = DateTime.utc(2026, 12, 24, 12, 0);
      final acceptedAt = DateTime.utc(2026, 12, 24, 13, 0);

      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'msg_pin_1',
          pinnedMessageCreatedAt: pinnedMsgCreatedAt,
          myHistoryClearedAt: acceptedAt,
        ),
        isFalse,
      );
    });
  });

  group('Penjaga struktural undangan grup & migrasi 187', () {
    test('createGroupRoom tidak lagi insert room_participants langsung dan tidak kirim SK ke participantIds mentah', () {
      final repo = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
      final startIdx = repo.indexOf('Future<String> createGroupRoom(');
      expect(startIdx, greaterThanOrEqualTo(0));
      final endIdx = repo.indexOf('/// Mendapatkan detail informasi & peserta grup.');
      final section = repo.substring(startIdx, endIdx);

      expect(section.contains(".from('room_participants')\n        .insert"), isFalse);
      expect(section.contains('memberUserIds: participantIds'), isFalse);
      expect(section.contains('memberUserIds: activeMemberIds'), isTrue);
    });

    test('migrasi 187 menegakkan group_invitation_mode, RLS, RPC, dan cron 7 hari', () {
      final sql = File(
        'supabase/migrations/187_group_invitations_approval_and_cron.sql',
      ).readAsStringSync();

      expect(sql, contains('group_invitation_mode'));
      expect(sql, contains('GRANT UPDATE (group_invitation_mode) ON public.profiles TO authenticated'));
      expect(sql, contains('CREATE TABLE IF NOT EXISTS public.group_invitations'));
      expect(sql, contains('invitee_id = auth.uid()'));
      expect(sql, contains("status = 'pending'"));
      expect(sql, contains('SECURITY DEFINER'));
      expect(sql, contains("mekaar.in_add_group_members_rpc"));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.create_group_room('));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.accept_group_invitation('));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.reject_group_invitation('));
      expect(sql, contains('expire_stale_group_invitations_job'));
    });
  });
}
