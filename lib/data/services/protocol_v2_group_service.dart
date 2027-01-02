import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../src/rust/api/protocol_v2_api.dart' as rust_v2;
import 'protocol_v2_decryption_coordinator.dart';
import 'protocol_v2_service.dart';
import 'supabase_service.dart';

/// Hasil sinkronisasi keanggotaan grup v2 + potensi rotasi `group_epoch`.
class GroupV2SyncResult {
  final bool rotated;
  final String? newSkdmJson;
  final int? bumpedGroupEpoch;
  final List<String> removedMembers;
  final List<String> addedMembers;

  const GroupV2SyncResult({
    required this.rotated,
    this.newSkdmJson,
    this.bumpedGroupEpoch,
    required this.removedMembers,
    required this.addedMembers,
  });
}

/// Kontrak native Rust untuk operasi Sender Keys grup v2.
abstract class ProtocolV2GroupNativeBridge {
  Future<String> ensureSenderKeyJson({
    required BigInt handleId,
    required String groupId,
    required int nowMs,
  });
  Future<bool> registerSkdmJson({
    required BigInt handleId,
    required String skdmJson,
    required int nowMs,
  });
  Future<String> encryptGroupJson({
    required BigInt handleId,
    required String groupId,
    required List<int> plaintext,
    required int nowMs,
  });
  Future<List<int>> decryptGroupJson({
    required BigInt handleId,
    required String messageId,
    required String envelopeJson,
    required int nowMs,
  });
  Future<rust_v2.V2GroupSyncDto> syncMembers({
    required BigInt handleId,
    required String groupId,
    required List<String> currentMembers,
    required int nowMs,
  });
  Future<void> markSkdmDistributed({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> memberIds,
  });
  Future<List<String>> pendingSkdmRecipients({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> currentMembers,
  });
  Future<void> clearGroup({
    required BigInt handleId,
    required String groupId,
  });
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  });
}

class FrbProtocolV2GroupBridge implements ProtocolV2GroupNativeBridge {
  @override
  Future<String> ensureSenderKeyJson({
    required BigInt handleId,
    required String groupId,
    required int nowMs,
  }) =>
      rust_v2.v2GroupEnsureSenderKeyJson(
        handleId: handleId,
        groupId: groupId,
        nowMs: nowMs,
      );

  @override
  Future<bool> registerSkdmJson({
    required BigInt handleId,
    required String skdmJson,
    required int nowMs,
  }) =>
      rust_v2.v2GroupRegisterSkdmJson(
        handleId: handleId,
        skdmJson: skdmJson,
        nowMs: nowMs,
      );

  @override
  Future<String> encryptGroupJson({
    required BigInt handleId,
    required String groupId,
    required List<int> plaintext,
    required int nowMs,
  }) =>
      rust_v2.v2GroupEncryptJson(
        handleId: handleId,
        groupId: groupId,
        plaintext: plaintext,
        nowMs: nowMs,
      );

  @override
  Future<List<int>> decryptGroupJson({
    required BigInt handleId,
    required String messageId,
    required String envelopeJson,
    required int nowMs,
  }) =>
      rust_v2.v2GroupDecryptJson(
        handleId: handleId,
        messageId: messageId,
        envelopeJson: envelopeJson,
        nowMs: nowMs,
      );

  @override
  Future<rust_v2.V2GroupSyncDto> syncMembers({
    required BigInt handleId,
    required String groupId,
    required List<String> currentMembers,
    required int nowMs,
  }) =>
      rust_v2.v2GroupSyncMembers(
        handleId: handleId,
        groupId: groupId,
        currentMembers: currentMembers,
        nowMs: nowMs,
      );

  @override
  Future<void> markSkdmDistributed({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> memberIds,
  }) =>
      rust_v2.v2GroupMarkSkdmDistributed(
        handleId: handleId,
        groupId: groupId,
        keyId: keyId,
        memberIds: memberIds,
      );

  @override
  Future<List<String>> pendingSkdmRecipients({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> currentMembers,
  }) =>
      rust_v2.v2GroupPendingSkdmRecipients(
        handleId: handleId,
        groupId: groupId,
        keyId: keyId,
        currentMembers: currentMembers,
      );

  @override
  Future<void> clearGroup({
    required BigInt handleId,
    required String groupId,
  }) =>
      rust_v2.v2GroupClear(handleId: handleId, groupId: groupId);

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) =>
      rust_v2.v2AckMessagePersisted(
        handleId: handleId,
        messageId: messageId,
      );
}

/// Kontrak transport Supabase untuk operasi grup v2 (`bump_group_epoch`).
abstract class ProtocolV2GroupRemoteTransport {
  Future<int?> bumpGroupEpoch(String roomId);
}

class SupabaseProtocolV2GroupTransport
    implements ProtocolV2GroupRemoteTransport {
  SupabaseClient get _client => SupabaseService().client;

  @override
  Future<int?> bumpGroupEpoch(String roomId) async {
    final res = await _client.rpc('bump_group_epoch', params: {
      'p_room_id': roomId,
    });
    if (res is Map && res['group_epoch'] is num) {
      return (res['group_epoch'] as num).toInt();
    }
    return null;
  }
}

/// Layanan grup Protokol v2:
/// - Serialisasi per `group:<groupId>` melalui [ProtocolV2DecryptionCoordinator].
/// - Distribusi SKDM terenkripsi di atas sesi 1:1 Protokol v2.
/// - *Two-Phase Staging* dekripsi pesan grup.
/// - Rotasi Sender Key + `bump_group_epoch` saat *membership shrink*.
/// - Kebijakan pembekuan grup v0 (**D-6 A**).
class ProtocolV2GroupService {
  ProtocolV2GroupService({
    ProtocolV2GroupNativeBridge? bridge,
    ProtocolV2GroupRemoteTransport? transport,
    ProtocolV2Service? protocolV2Service,
    ProtocolV2DecryptionCoordinator? coordinator,
  })  : _bridge = bridge ?? FrbProtocolV2GroupBridge(),
        _transport = transport ?? SupabaseProtocolV2GroupTransport(),
        _v2 = protocolV2Service ?? ProtocolV2Service.instance,
        _coordinator = coordinator ?? ProtocolV2DecryptionCoordinator.instance;

  static final ProtocolV2GroupService instance = ProtocolV2GroupService();

  final ProtocolV2GroupNativeBridge _bridge;
  final ProtocolV2GroupRemoteTransport _transport;
  final ProtocolV2Service _v2;
  final ProtocolV2DecryptionCoordinator _coordinator;

  /// Kebijakan D-6 A: grup `v0` (tanpa E2EE) dibekukan menjadi hanya-baca
  /// setelah seluruh anggota aktifnya berada di Protokol v2.
  static bool isGroupV0Frozen({
    required bool isGroup,
    required int roomEncryptionVersion,
    required bool allActiveMembersOnV2,
  }) =>
      isGroup && roomEncryptionVersion == 0 && allActiveMembersOnV2;

  int _nowMs(DateTime? now) => (now ?? DateTime.now().toUtc()).millisecondsSinceEpoch;

  /// Handle grup wajib handle engine milik user sesi aktif; handle
  /// terkarantina/milik akun lama ditolak sebelum menyentuh Rust (C7).
  void _requireOwnedHandle(BigInt handleId) {
    if (!_v2.isHandleUsableForSession(handleId)) {
      throw StateError(
        'Handle engine v2 $handleId bukan milik sesi aktif; ditolak',
      );
    }
  }

  Future<String> ensureSenderKey({
    required BigInt handleId,
    required String groupId,
    DateTime? now,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () {
          _requireOwnedHandle(handleId);
          return _bridge.ensureSenderKeyJson(
            handleId: handleId,
            groupId: groupId,
            nowMs: _nowMs(now),
          );
        },
      );

  Future<bool> registerIncomingSkdm({
    required BigInt handleId,
    required String groupId,
    required String skdmJson,
    DateTime? now,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () {
          _requireOwnedHandle(handleId);
          return _bridge.registerSkdmJson(
            handleId: handleId,
            skdmJson: skdmJson,
            nowMs: _nowMs(now),
          );
        },
      );

  Future<GroupV2SyncResult> syncMembersAndRotateIfNeeded({
    required BigInt handleId,
    required String groupId,
    required List<String> currentMembers,
    DateTime? now,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () async {
          _requireOwnedHandle(handleId);
          final dto = await _bridge.syncMembers(
            handleId: handleId,
            groupId: groupId,
            currentMembers: currentMembers,
            nowMs: _nowMs(now),
          );
          int? bumpedEpoch;
          if (dto.rotated) {
            bumpedEpoch = await _transport.bumpGroupEpoch(groupId);
          }
          return GroupV2SyncResult(
            rotated: dto.rotated,
            newSkdmJson: dto.newSkdmJson,
            bumpedGroupEpoch: bumpedEpoch,
            removedMembers: dto.removedMembers,
            addedMembers: dto.addedMembers,
          );
        },
      );

  /// Mendistribusikan SKDM grup melalui sesi 1:1 Protokol v2 ke anggota yang belum menerima.
  Future<List<String>> distributePendingSkdmViaV2({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required String skdmJson,
    required List<String> currentMembers,
    required Future<void> Function(String peerUserId, String v2EnvelopeJson)
        sendControlEnvelope,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () async {
          _requireOwnedHandle(handleId);
          final pending = await _bridge.pendingSkdmRecipients(
            handleId: handleId,
            groupId: groupId,
            keyId: keyId,
            currentMembers: currentMembers,
          );
          if (pending.isEmpty) return const [];

          final skdmBytes = utf8.encode(skdmJson);
          final delivered = <String>[];
          for (final peerId in pending) {
            final envJson = await _coordinator.runPeerSerialized(
              peerUserId: peerId,
              action: () => _v2.encryptDirectMessage(
                peerUserId: peerId,
                roomId: groupId,
                plaintext: skdmBytes,
              ),
            );
            await sendControlEnvelope(peerId, envJson);
            delivered.add(peerId);
          }
          if (delivered.isNotEmpty) {
            await _bridge.markSkdmDistributed(
              handleId: handleId,
              groupId: groupId,
              keyId: keyId,
              memberIds: delivered,
            );
          }
          return delivered;
        },
      );

  Future<String> encryptGroupMessage({
    required BigInt handleId,
    required String groupId,
    required List<int> plaintext,
    DateTime? now,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () {
          _requireOwnedHandle(handleId);
          return _bridge.encryptGroupJson(
            handleId: handleId,
            groupId: groupId,
            plaintext: plaintext,
            nowMs: _nowMs(now),
          );
        },
      );

  Future<List<int>> decryptAndPersistGroupMessage({
    required BigInt handleId,
    required String groupId,
    required String expectedSenderId,
    required String messageId,
    required String envelopeJson,
    required Future<void> Function(List<int> plaintext) persistLocal,
    DateTime? now,
  }) {
    if (groupId.trim().isEmpty || expectedSenderId.trim().isEmpty) {
      throw ArgumentError(
        'CONTEXT_REQUIRED: groupId dan expectedSenderId wajib diisi.',
      );
    }
    final contextEnvelopeJson = jsonEncode({
      'expected_group_id': groupId,
      'expected_sender_id': expectedSenderId,
      'envelope': jsonDecode(envelopeJson),
    });
    final ackPayload = ProtocolV2Service.buildGroupAckPayload(
      groupId: groupId,
      senderId: expectedSenderId,
      messageId: messageId,
    );
    return _coordinator.runGroupSerialized(
      groupId: groupId,
      action: () async {
        _requireOwnedHandle(handleId);
        final plaintext = await _bridge.decryptGroupJson(
          handleId: handleId,
          messageId: messageId,
          envelopeJson: contextEnvelopeJson,
          nowMs: _nowMs(now),
        );
        await persistLocal(plaintext);
        await _bridge.ackMessagePersisted(
          handleId: handleId,
          messageId: ackPayload,
        );
        return plaintext;
      },
    );
  }

  Future<void> clearGroup({
    required BigInt handleId,
    required String groupId,
  }) =>
      _coordinator.runGroupSerialized(
        groupId: groupId,
        action: () {
          _requireOwnedHandle(handleId);
          return _bridge.clearGroup(handleId: handleId, groupId: groupId);
        },
      );
}
