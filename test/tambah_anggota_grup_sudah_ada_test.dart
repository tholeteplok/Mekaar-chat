import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/features/chat/widgets/add_group_members_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _InMemoryAddGroupStore {
  final Set<String> activeMembers = {'owner-1', 'admin-1', 'admin-2', 'member-a'};
  final Set<String> formerMembers = {'member-former'};

  Future<List<String>> rpcAddGroupMembers(
    String callerId,
    List<String> targetIds,
  ) async {
    // Simulasi jeda singkat untuk menguji interleaving dua admin bersamaan
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final added = <String>[];
    for (final id in targetIds.toSet()) {
      if (id == callerId) continue;
      if (activeMembers.contains(id)) {
        continue; // idempoten
      }
      formerMembers.remove(id);
      activeMembers.add(id);
      added.add(id);
    }
    return added;
  }
}

void main() {
  group('tambah_anggota_grup_sudah_ada', () {
    test(
      'interleaving dua admin menambah orang yang sama bersamaan bersifat idempoten',
      () async {
        final store = _InMemoryAddGroupStore();
        final results = await Future.wait([
          store.rpcAddGroupMembers('admin-1', ['member-c']),
          store.rpcAddGroupMembers('admin-2', ['member-c']),
        ]);

        final totalAdded = results.expand((list) => list).toList();
        expect(totalAdded, ['member-c']);
        expect(results.where((list) => list.isEmpty).length, 1);
        expect(store.activeMembers, contains('member-c'));
      },
    );

    test(
      'interleaving anggota baru masuk saat anggota lama (bukan pengundang) sudah distribusi semua peer lama',
      () async {
        final store = InMemorySenderKeyStore();
        const groupId = 'group-e2ee-1';
        const oldMemberId = 'member-a';
        const otherOldPeer = 'member-b';
        const newMemberId = 'member-c';

        final keyPair = await Ed25519().newKeyPair();
        final pubKey = await keyPair.extractPublicKey();
        final ts = DateTime.parse('2026-12-22T10:00:00Z');
        await store.saveOurSenderKey(
          SenderKeyRecord(
            groupId: groupId,
            keyId: 1,
            chainKey: List<int>.filled(32, 0),
            signingKeyPair: keyPair,
            signingPublicKeyBytes: pubKey.bytes,
            counter: 0,
            createdAt: ts,
            updatedAt: ts,
          ),
        );
        await store.saveLastKnownMemberIds(
          groupId,
          [oldMemberId, otherOldPeer],
        );
        await store.markMembersDistributed(groupId, 1, [otherOldPeer]);

        // Sebelum member-c masuk: fast-path benar-benar 0 network
        var fetchCalls = 0;
        var distributeCalls = 0;
        final ranSlowBefore =
            await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: oldMemberId,
          store: store,
          fetchActiveMemberIds: () async {
            fetchCalls++;
            return [oldMemberId, otherOldPeer, newMemberId];
          },
          distributeToMembers: (peers) async {
            distributeCalls++;
            await store.markMembersDistributed(groupId, 1, peers);
          },
        );
        expect(ranSlowBefore, isFalse);
        expect(fetchCalls, 0);
        expect(distributeCalls, 0);

        // Setelah listener realtime / getGroupDetails memperbarui lastKnownMemberIds
        // dengan member-c (anggota baru), anggota lama bukan pengundang wajib keluar
        // dari fast-path dan mendistribusikan sender key ke member-c tanpa pending key.
        await store.saveLastKnownMemberIds(
          groupId,
          [oldMemberId, otherOldPeer, newMemberId],
        );
        final distributedTargets = <String>[];
        final ranSlowAfter =
            await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: oldMemberId,
          store: store,
          fetchActiveMemberIds: () async {
            fetchCalls++;
            return [oldMemberId, otherOldPeer, newMemberId];
          },
          distributeToMembers: (peers) async {
            distributeCalls++;
            distributedTargets.addAll(peers);
            await store.markMembersDistributed(groupId, 1, peers);
          },
        );
        expect(ranSlowAfter, isTrue);
        expect(fetchCalls, 1);
        expect(distributeCalls, 1);
        expect(distributedTargets, contains(newMemberId));
      },
    );

    test(
      'error mapping sheet membedakan 42501, P0002, dan gangguan jaringan (tidak ditelan diam)',
      () {
        expect(
          AddGroupMembersSheet.mapErrorMessage(
            const PostgrestException(message: 'Akses ditolak', code: '42501'),
          ),
          contains('tidak memiliki izin'),
        );
        expect(
          AddGroupMembersSheet.mapErrorMessage(
            const PostgrestException(message: 'Grup tidak ditemukan', code: 'P0002'),
          ),
          contains('tidak ditemukan'),
        );
        expect(
          AddGroupMembersSheet.mapErrorMessage(
            const SocketException('Failed host lookup'),
          ),
          contains('Koneksi bermasalah'),
        );
        expect(
          AddGroupMembersSheet.mapErrorMessage(
            TimeoutException('timeout'),
          ),
          contains('Koneksi bermasalah'),
        );
      },
    );

    test(
      'pemeriksaan struktural migrasi 179, probe SQL, dan penghapusan upsert langsung',
      () {
        final migFile = File('supabase/migrations/179_add_group_members_rpc.sql');
        expect(migFile.existsSync(), isTrue);
        final sql = migFile.readAsStringSync();
        expect(sql, contains('FUNCTION public.add_group_members'));
        expect(sql, contains('RETURNS UUID[]'));
        expect(sql, contains('SECURITY DEFINER'));
        expect(sql, contains('SET search_path = public, pg_temp'));
        expect(sql, contains('members_can_invite'));
        expect(sql, contains('public.user_blocks'));
        expect(sql, contains('history_cleared_at = NOW()'));
        expect(sql, contains('screenshot_protection_enabled'));
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.add_group_members(UUID, UUID[]) FROM PUBLIC, anon;',
          ),
        );
        expect(
          sql,
          contains(
            'GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;',
          ),
        );

        final probeFile = File('supabase/probes/probe_add_group_members_179.sql');
        expect(probeFile.existsSync(), isTrue);

        final mig180 = File(
          'supabase/migrations/180_allow_add_group_members_rejoin_in_guard.sql',
        );
        expect(mig180.existsSync(), isTrue);
        final sql180 = mig180.readAsStringSync();
        expect(sql180, contains("mekaar.in_add_group_members_rpc"));
        expect(sql180, contains("NEW.role = 'member'"));
        expect(sql180, contains('OLD.deleted_at IS NOT NULL'));
        expect(
          sql180,
          contains(
            'REVOKE ALL ON FUNCTION public.guard_room_participants_role_escalation() FROM PUBLIC, anon, authenticated;',
          ),
        );
        expect(
          sql180,
          contains(
            'GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;',
          ),
        );

        final repoCode =
            File('lib/data/repositories/chat_repository.dart').readAsStringSync();
        expect(repoCode, contains("rpc(\n      'add_group_members'"));
        expect(
          repoCode,
          isNot(contains(".from('room_participants').upsert(toInsert)")),
        );
      },
    );
  });
}
