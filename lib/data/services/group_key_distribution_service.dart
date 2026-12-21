import 'dart:async';
import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:logger/logger.dart';

import '../models/group_sender_key_models.dart';
import '../models/group_skdm_models.dart';
import '../models/message_model.dart';
import '../repositories/chat_repository.dart';
import 'e2ee_key_trust_service.dart';
import 'e2ee_service.dart';
import 'group_e2ee_service.dart';
import 'group_sender_key_store.dart';
import 'supabase_service.dart';

/// Service untuk orkestrasi distribusi Sender Key Distribution Message (SKDM),
/// penanganan rekeying otomatis saat perubahan keanggotaan grup, serta mekanisme
/// self-healing request key antar-anggota grup.
class GroupKeyDistributionService {
  GroupKeyDistributionService({
    GroupE2eeService? groupE2eeService,
    ChatRepository? chatRepository,
    SenderKeyStore? senderKeyStore,
    SupabaseService? supabaseService,
    Future<String?> Function(String userId)? identityKeyResolver,
    Future<bool> Function(String groupId, String senderId, String currentUserId)?
        membershipVerifier,
  })  : _groupE2eeService = groupE2eeService ?? GroupE2eeService.instance,
        _chatRepository = chatRepository ?? ChatRepository(SupabaseService()),
        _senderKeyStore = senderKeyStore ?? SqlCipherSenderKeyStore.instance,
        _supabase = supabaseService ?? SupabaseService(),
        _identityKeyResolver = identityKeyResolver,
        _membershipVerifier = membershipVerifier;

  static final GroupKeyDistributionService instance =
      GroupKeyDistributionService();

  static final Logger _logger = Logger();
  static final Ed25519 _ed25519 = Ed25519();
  static const Duration _controlCooldown = Duration(seconds: 15);

  final GroupE2eeService _groupE2eeService;
  final ChatRepository _chatRepository;
  final SenderKeyStore _senderKeyStore;
  final SupabaseService _supabase;
  final Future<String?> Function(String userId)? _identityKeyResolver;
  final Future<bool> Function(
      String groupId, String senderId, String currentUserId)? _membershipVerifier;

  final Map<String, List<String>> _lastKnownMemberIdsCache = {};
  final Map<String, String> _identityKeyCache = {};
  final Map<String, DateTime> _skRequestCooldown = {};
  final Map<String, DateTime> _skReplyCooldown = {};
  bool _isSyncingControlMessages = false;

  /// Membersihkan seluruh cache in-memory saat pengguna logout.
  void clearSession() {
    _lastKnownMemberIdsCache.clear();
    _identityKeyCache.clear();
    _skRequestCooldown.clear();
    _skReplyCooldown.clear();
    _isSyncingControlMessages = false;
  }

  /// Memverifikasi apakah pengirim dan pengguna saat ini sama-sama anggota aktif grup (PCS enforcement).
  Future<bool> _verifyBothActiveGroupMembers(
    String groupId,
    String senderId,
    String currentUserId,
  ) async {
    final verifier = _membershipVerifier;
    if (verifier != null) {
      return await verifier(groupId, senderId, currentUserId);
    }
    try {
      final rows = await _supabase.client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', groupId)
          .inFilter('profile_id', [senderId, currentUserId])
          .isFilter('deleted_at', null);
      final activeIds =
          (rows as List).map((r) => r['profile_id'] as String).toSet();
      return activeIds.contains(senderId) && activeIds.contains(currentUserId);
    } catch (e) {
      _logger.w('Gagal memverifikasi keanggotaan aktif grup $groupId (fail-closed): $e');
      return false;
    }
  }

  /// Mengambil kunci identitas Ed25519 langsung dari view public_profiles Supabase
  /// atau menggunakan resolver kustom (misal pada unit testing).
  Future<String?> _fetchIdentityKeyFromProfile(String userId) async {
    final resolver = _identityKeyResolver;
    if (resolver != null) {
      return await resolver(userId);
    }
    try {
      final row = await _supabase.client
          .from('public_profiles')
          .select('ed25519_identity_key')
          .eq('id', userId)
          .maybeSingle();
      return row?['ed25519_identity_key'] as String?;
    } catch (e) {
      _logger.w('Gagal mengambil ed25519_identity_key untuk $userId dari Supabase: $e');
      return null;
    }
  }

  /// Mendaftarkan atau mencache kunci identitas Ed25519 untuk seorang pengguna.
  void cacheUserIdentityKey(String userId, String identityKeyB64) {
    _identityKeyCache[userId] = identityKeyB64;
  }

  /// Tipe payload kontrol sistem untuk distribusi sender key
  static const String controlTypeSkdm = 'group_skdm';

  /// Tipe payload kontrol sistem untuk permintaan kunci ulang (resync)
  static const String controlTypeSkRequest = 'group_sk_request';

  /// Batas usia maksimum paket SKDM (selaras dengan batas rotasi berkala grup 30 hari)
  static const Duration maxSkdmAge = Duration(days: 30);

  /// Toleransi clock-skew ke masa depan untuk stempel waktu SKDM
  static const Duration maxSkdmFutureSkew = Duration(minutes: 5);

  /// Membangun dan menandatangani paket SKDM dari sebuah SenderKeyRecord milik kita
  /// menggunakan Kunci Identitas Ed25519 pengirim (Brief §3.2, D1).
  Future<SenderKeyDistributionMessage> buildSignedSkdm(
    SenderKeyRecord record,
    String senderId, {
    SimpleKeyPair? identityKeyPair,
  }) async {
    final now = DateTime.now().toUtc();
    final canonical = SenderKeyDistributionMessage.buildCanonicalPayload(
      groupId: record.groupId,
      senderId: senderId,
      keyId: record.keyId,
      counter: record.counter,
      chainKeyB64: base64Encode(record.chainKey),
      signingPubKeyB64: base64Encode(record.signingPublicKeyBytes),
      isoTime: now.toIso8601String(),
    );

    // Ambil kunci identitas persisten pengirim untuk menandatangani SKDM
    final signingIdentityKey = identityKeyPair ??
        await _groupE2eeService.getOrGenerateIdentityKeyPair(userId: senderId);

    final signature = await _ed25519.sign(
      utf8.encode(canonical),
      keyPair: signingIdentityKey,
    );

    return SenderKeyDistributionMessage(
      version: SenderKeyDistributionMessage.currentVersion,
      groupId: record.groupId,
      senderId: senderId,
      keyId: record.keyId,
      counter: record.counter,
      chainKey: record.chainKey,
      signingPublicKeyBytes: record.signingPublicKeyBytes,
      createdAt: now,
      signatureB64: base64Encode(signature.bytes),
    );
  }

  /// Memverifikasi tanda tangan digital Ed25519 terhadap kunci identitas pengirim
  /// dan mendaftarkan state pengirim ke GroupE2eeService (Brief §3.2, D1).
  /// Mengembalikan `true` jika valid dan berhasil didaftarkan.
  Future<bool> verifyAndProcessSkdm(
    SenderKeyDistributionMessage skdm, {
    required String expectedSenderId,
    String? expectedSenderIdentityKeyB64,
    String? currentUserId,
    DateTime? now,
  }) async {
    if (skdm.version != SenderKeyDistributionMessage.currentVersion) {
      _logger.w(
        'Menolak SKDM versi v=${skdm.version} dari ${skdm.senderId}: '
        'protokol mewajibkan SKDM v${SenderKeyDistributionMessage.currentVersion} (MEKAAR_SKDM_V2).',
      );
      return false;
    }
    if (skdm.senderId != expectedSenderId) {
      _logger.w('SKDM senderId (${skdm.senderId}) tidak cocok dengan pengirim 1:1 ($expectedSenderId)');
      return false;
    }

    // Validasi kesegaran SKDM (anti-replay paket lama / clock-skew ekstrem) (K-07)
    final referenceNow = (now ?? DateTime.now()).toUtc();
    final skdmTime = skdm.createdAt.toUtc();
    if (referenceNow.difference(skdmTime) > maxSkdmAge) {
      _logger.w(
        'Menolak SKDM kedaluwarsa dari ${skdm.senderId} untuk grup ${skdm.groupId} '
        '(createdAt=${skdmTime.toIso8601String()})',
      );
      return false;
    }
    if (skdmTime.difference(referenceNow) > maxSkdmFutureSkew) {
      _logger.w(
        'Menolak SKDM dengan stempel waktu masa depan dari ${skdm.senderId} '
        '(createdAt=${skdmTime.toIso8601String()})',
      );
      return false;
    }

    // PCS / Group-Membership Enforcement: pastikan pengirim & penerima anggota aktif grup (K-07)
    if (currentUserId != null) {
      final isMember = await _verifyBothActiveGroupMembers(
        skdm.groupId,
        skdm.senderId,
        currentUserId,
      );
      if (!isMember) {
        _logger.w(
          'PCS BLOCK: Menolak SKDM dari ${skdm.senderId} untuk grup ${skdm.groupId} '
          'karena pengirim atau penerima bukan anggota aktif grup.',
        );
        return false;
      }
    }

    try {
      // 1. Ambil atau gunakan kunci identitas pengirim yang terpercaya dari cache/profil
      String? senderIdentityKeyB64 =
          expectedSenderIdentityKeyB64 ?? _identityKeyCache[expectedSenderId];
      if (senderIdentityKeyB64 == null || senderIdentityKeyB64.isEmpty) {
        senderIdentityKeyB64 = await _fetchIdentityKeyFromProfile(expectedSenderId);
        if (senderIdentityKeyB64 != null && senderIdentityKeyB64.isNotEmpty) {
          _identityKeyCache[expectedSenderId] = senderIdentityKeyB64;
        }
      }

      final sigBytes = base64Decode(skdm.signatureB64);
      if (sigBytes.length != 64) {
        _logger.w('Panjang tanda tangan SKDM tidak valid');
        return false;
      }

      bool isValid = false;
      if (senderIdentityKeyB64 != null && senderIdentityKeyB64.isNotEmpty) {
        final identityPubKeyBytes = base64Decode(senderIdentityKeyB64);
        if (identityPubKeyBytes.length == 32) {
          final identityPubKey = SimplePublicKey(
            identityPubKeyBytes,
            type: KeyPairType.ed25519,
          );
          isValid = await _ed25519.verify(
            utf8.encode(skdm.canonicalPayload),
            signature: Signature(sigBytes, publicKey: identityPubKey),
          );
        }
      }

      // Sisa A: Jika verifikasi awal gagal, batalkan cache lokal dan ambil ulang kunci segar dari profil (anggota ganti perangkat)
      if (!isValid) {
        _logger.w('Tanda tangan digital SKDM awal dari ${skdm.senderId} tidak cocok. Membatalkan cache dan mengambil identitas segar...');
        _identityKeyCache.remove(expectedSenderId);
        final freshIdentityKeyB64 = await _fetchIdentityKeyFromProfile(expectedSenderId);
        if (freshIdentityKeyB64 != null &&
            freshIdentityKeyB64.isNotEmpty &&
            freshIdentityKeyB64 != senderIdentityKeyB64) {
          final freshBytes = base64Decode(freshIdentityKeyB64);
          if (freshBytes.length == 32) {
            final freshPubKey = SimplePublicKey(freshBytes, type: KeyPairType.ed25519);
            final isReverified = await _ed25519.verify(
              utf8.encode(skdm.canonicalPayload),
              signature: Signature(sigBytes, publicKey: freshPubKey),
            );
            if (isReverified) {
              _logger.i('SKDM berhasil diverifikasi ulang dengan kunci identitas segar untuk $expectedSenderId (pengirim berganti perangkat)');
              _identityKeyCache[expectedSenderId] = freshIdentityKeyB64;
              senderIdentityKeyB64 = freshIdentityKeyB64;
              isValid = true;
            }
          }
        }
      }

      if (!isValid) {
        _logger.w('Tanda tangan digital identitas SKDM dari ${skdm.senderId} tetap tidak valid / ditolak!');
        return false;
      }

      // K-10: Evaluasi & catat sidik jari kunci identitas Ed25519 pengirim secara lokal (non-fatal di test)
      if (currentUserId != null &&
          senderIdentityKeyB64 != null &&
          senderIdentityKeyB64.isNotEmpty) {
        try {
          final edFp = E2eeService.getPublicKeyFingerprint(senderIdentityKeyB64);
          if (edFp.isNotEmpty) {
            final edEval = await E2eeKeyTrustService.instance
                .evaluatePeerEd25519Fingerprint(
              ownerUserId: currentUserId,
              peerUserId: expectedSenderId,
              currentEd25519Fingerprint: edFp,
            );
            if (edEval.hasEd25519Changed) {
              _logger.w(
                'Peringatan K-10: Kunci identitas Ed25519 pengirim $expectedSenderId berubah.',
              );
            }
          }
        } catch (_) {}
      }

      // Daftarkan ke engine GroupE2eeService beserta counter akurat
      await _groupE2eeService.registerSenderKeyState(
        groupId: skdm.groupId,
        senderId: skdm.senderId,
        keyId: skdm.keyId,
        chainKey: skdm.chainKey,
        signingPublicKeyBytes: skdm.signingPublicKeyBytes,
        counter: skdm.counter,
      );

      _logger.i('SKDM dari ${skdm.senderId} berhasil diverifikasi dengan identity key & didaftarkan untuk grup ${skdm.groupId}');
      return true;
    } catch (e) {
      _logger.e('Gagal memproses SKDM: $e');
      return false;
    }
  }

  /// Memeriksa apakah himpunan anggota grup menyusut (ada yang keluar / di-kick).
  /// Sesuai Brief §4.2 & Review Sisa B:
  /// Saat keanggotaan menyusut dan pengguna saat ini masih berada di grup:
  /// Picu rekeying otomatis (keyId + 1), hapus state mantan anggota,
  /// dan distribusikan sender key baru ke anggota yang tersisa.
  /// Penanda himpunan anggota terakhir dipersistensikan di SenderKeyStore untuk
  /// mendeteksi penyusutan yang terjadi saat aplikasi sedang tertutup (offline).
  Future<bool> checkAndRekeyIfMembershipShrunk({
    required String groupId,
    required String currentUserId,
    required List<String> currentMemberIds,
  }) async {
    if (!currentMemberIds.contains(currentUserId)) {
      _lastKnownMemberIdsCache.remove(groupId);
      await _senderKeyStore.clearGroup(groupId);
      return false;
    }

    final sortedCurrent = List<String>.from(currentMemberIds)..sort();
    List<String>? previous = _lastKnownMemberIdsCache[groupId];
    previous ??= await _senderKeyStore.getLastKnownMemberIds(groupId);

    // Jika belum ada riwayat sebelumnya, inisialisasi cache & database persisten lalu selesai.
    if (previous == null) {
      _lastKnownMemberIdsCache[groupId] = sortedCurrent;
      await _senderKeyStore.saveLastKnownMemberIds(groupId, sortedCurrent);
      return false;
    }

    // Deteksi apakah ada anggota yang hilang dari daftar sebelumnya (membership shrink)
    final removedMembers = previous.where((id) => !sortedCurrent.contains(id)).toList();
    if (removedMembers.isNotEmpty) {
      _logger.w('Deteksi pengurangan anggota di grup $groupId: $removedMembers. Memulai rekeying pengamat pasif...');
      try {
        final remainingMembers = sortedCurrent.where((id) => id != currentUserId).toList();
        for (final removedId in removedMembers) {
          await _senderKeyStore.deleteSenderStatesForSender(groupId, removedId);
        }

        // Jalankan rekeying sender key kita
        final existingKey = await _senderKeyStore.getOurSenderKey(groupId);
        final nextKeyId = (existingKey?.keyId ?? 0) + 1;
        final newRecord = await _groupE2eeService.generateSenderKey(
          groupId,
          keyId: nextKeyId,
        );

        if (remainingMembers.isNotEmpty) {
          final skdm = await buildSignedSkdm(newRecord, currentUserId);
          final controlPayload = jsonEncode({
            'type': controlTypeSkdm,
            'payload': skdm.toJson(),
          });

          final newlyDistributed = <String>[];
          for (final memberId in remainingMembers) {
            try {
              final directRoomId = await _chatRepository.createRoom(memberId, 'normal');
              await _chatRepository.sendMessage(
                directRoomId,
                controlPayload,
                type: MessageType.system,
                isGroup: false,
              );
              newlyDistributed.add(memberId);
            } catch (e) {
              _logger.w('Gagal mengirimkan SKDM baru ke $memberId: $e');
            }
          }
          if (newlyDistributed.isNotEmpty) {
            await _senderKeyStore.markMembersDistributed(
              groupId,
              newRecord.keyId,
              newlyDistributed,
            );
          }
        }

        // Penanda hanya dimajukan setelah rekey dan distribusi berhasil
        _lastKnownMemberIdsCache[groupId] = sortedCurrent;
        await _senderKeyStore.saveLastKnownMemberIds(groupId, sortedCurrent);
        _logger.i('Rekeying pengamat pasif berhasil untuk grup $groupId (keyId: $nextKeyId)');
        return true;
      } catch (e) {
        _logger.e('Gagal melakukan rekeying pengamat pasif: $e');
        return false;
      }
    } else {
      _lastKnownMemberIdsCache[groupId] = sortedCurrent;
      await _senderKeyStore.saveLastKnownMemberIds(groupId, sortedCurrent);
      return false;
    }
  }

  /// Melakukan rotasi berkala sender key kita dan mendistribusikannya ke seluruh anggota grup (Brief §4.4, D3).
  Future<SenderKeyRecord> rotateAndDistributeSenderKey({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
  }) async {
    final existingKey = await _senderKeyStore.getOurSenderKey(groupId);
    final nextKeyId = (existingKey?.keyId ?? 0) + 1;
    final newRecord = await _groupE2eeService.generateSenderKey(
      groupId,
      keyId: nextKeyId,
    );
    await distributeSenderKeyToGroupMembers(
      groupId: groupId,
      currentUserId: currentUserId,
      memberUserIds: memberUserIds,
    );
    _logger.i('Rotasi berkala sender key berhasil untuk grup $groupId (keyId: $nextKeyId)');
    return newRecord;
  }

  /// Mendistribusikan sender key aktif kita ke seluruh anggota grup via kanal 1:1 E2EE.
  /// Anggota yang sedang offline akan menerima pesan ini saat kembali online (Store-and-Forward).
  /// Menggunakan pelacakan persisten agar tidak membanjiri anggota yang sudah menerima keyId aktif.
  Future<void> distributeSenderKeyToGroupMembers({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
    bool forceResend = false,
  }) async {
    final ourRecord = await _groupE2eeService.getOrGenerateOurSenderKey(groupId);
    final alreadyDistributed = forceResend
        ? <String>{}
        : await _senderKeyStore.getDistributedMemberIds(groupId, ourRecord.keyId);

    final pendingTargets = memberUserIds
        .where((id) => id != currentUserId && !alreadyDistributed.contains(id))
        .toList();
    if (pendingTargets.isEmpty) return;

    final skdm = await buildSignedSkdm(ourRecord, currentUserId);
    final controlPayload = jsonEncode({
      'type': controlTypeSkdm,
      'payload': skdm.toJson(),
    });

    final newlyDistributed = <String>[];
    for (final memberId in pendingTargets) {
      try {
        // Dapatkan atau buat kanal obrolan 1:1 langsung
        final directRoomId = await _chatRepository.createRoom(memberId, 'normal');

        // Kirim sebagai pesan sistem terenkripsi E2EE 1:1
        await _chatRepository.sendMessage(
          directRoomId,
          controlPayload,
          type: MessageType.system,
          isGroup: false,
        );
        newlyDistributed.add(memberId);
        _logger.d('SKDM terkirim ke anggota $memberId untuk grup $groupId (keyId: ${ourRecord.keyId}, ctr: ${ourRecord.counter})');
      } catch (e) {
        _logger.w('Gagal mendistribusikan SKDM ke anggota $memberId: $e');
      }
    }

    if (newlyDistributed.isNotEmpty) {
      await _senderKeyStore.markMembersDistributed(
        groupId,
        ourRecord.keyId,
        newlyDistributed,
      );
    }
  }

  /// Meminta kunci ulang (resync / self-healing) ke pengirim spesifik saat dekripsi pesan tertunda.
  Future<void> requestSenderKeyFromMember({
    required String groupId,
    required String currentUserId,
    required String targetSenderId,
    required int keyId,
  }) async {
    final cooldownKey = '$groupId:$targetSenderId:$keyId';
    final now = DateTime.now().toUtc();
    final lastSent = _skRequestCooldown[cooldownKey];
    if (lastSent != null && now.difference(lastSent) < _controlCooldown) {
      return;
    }
    _skRequestCooldown[cooldownKey] = now;

    final request = SenderKeyRequest(
      groupId: groupId,
      requesterId: currentUserId,
      targetSenderId: targetSenderId,
      keyId: keyId,
      requestedAt: now,
    );

    final controlPayload = jsonEncode({
      'type': controlTypeSkRequest,
      'payload': request.toJson(),
    });

    try {
      final directRoomId = await _chatRepository.createRoom(targetSenderId, 'normal');
      await _chatRepository.sendMessage(
        directRoomId,
        controlPayload,
        type: MessageType.system,
        isGroup: false,
      );
      _logger.i('sender_key_request dikirim ke $targetSenderId untuk grup $groupId (keyId: $keyId)');
    } catch (e) {
      _logger.e('Gagal mengirim sender_key_request ke $targetSenderId: $e');
    }
  }

  /// Menangani pesan sistem kontrol 1:1 masuk (SKDM atau sender_key_request) secara otomatis.
  /// Mengembalikan `true` jika pesan berhasil diidentifikasi dan ditangani sebagai kontrol E2EE grup.
  Future<bool> handleIncomingSystemControlMessage({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  }) async {
    try {
      final map = jsonDecode(rawContent);
      if (map is! Map<String, dynamic>) return false;

      final type = map['type'] as String?;
      final payload = map['payload'];

      if (type == controlTypeSkdm) {
        final skdm = SenderKeyDistributionMessage.tryParse(payload);
        if (skdm == null) {
          final versionErr =
              SenderKeyDistributionMessage.detectUnsupportedVersionError(payload);
          if (versionErr != null) {
            _logger.w(versionErr);
          }
          return false;
        }
        return await verifyAndProcessSkdm(
          skdm,
          expectedSenderId: senderId,
          currentUserId: currentUserId,
        );
      } else if (type == controlTypeSkRequest) {
        final req = SenderKeyRequest.tryParse(payload);
        if (req == null) return false;
        if (req.targetSenderId != currentUserId) return true;
        if (req.requesterId != senderId || senderId == currentUserId) {
          _logger.w('Menolak sender_key_request palsu: requesterId (${req.requesterId}) != senderId ($senderId)');
          return true;
        }

        // PCS Enforcement (Temuan T1): Verifikasi bahwa peminta dan kita masih anggota aktif grup!
        final isAuthorized = await _verifyBothActiveGroupMembers(
          req.groupId,
          senderId,
          currentUserId,
        );
        if (!isAuthorized) {
          _logger.w(
            'PCS BLOCK: Menolak sender_key_request dari $senderId untuk grup ${req.groupId} '
            'karena bukan anggota aktif.',
          );
          return true;
        }

        // Rate-limit balasan SKDM agar tidak terjadi badai loop
        final replyCooldownKey = '${req.groupId}:$senderId';
        final now = DateTime.now().toUtc();
        final lastReply = _skReplyCooldown[replyCooldownKey];
        if (lastReply != null && now.difference(lastReply) < _controlCooldown) {
          return true;
        }
        _skReplyCooldown[replyCooldownKey] = now;

        // Requester meminta kunci aktif kita untuk grup tersebut
        final ourRecord = await _groupE2eeService.getOrGenerateOurSenderKey(req.groupId);
        final skdmReply = await buildSignedSkdm(ourRecord, currentUserId);
        final replyPayload = jsonEncode({
          'type': controlTypeSkdm,
          'payload': skdmReply.toJson(),
        });

        final directRoomId = await _chatRepository.createRoom(senderId, 'normal');
        await _chatRepository.sendMessage(
          directRoomId,
          replyPayload,
          type: MessageType.system,
          isGroup: false,
        );
        await _senderKeyStore.markMembersDistributed(
          req.groupId,
          ourRecord.keyId,
          [senderId],
        );
        _logger.i('Auto-reply SKDM dikirimkan balik ke $senderId untuk grup ${req.groupId}');
        return true;
      }

      return false;
    } catch (_) {
      return false;
    }
  }

  /// Memanen pesan kontrol E2EE 1:1 (SKDM / SK Request) yang tiba saat pengguna sedang offline
  /// agar pertukaran kunci grup langsung selesai tanpa harus membuka ruang obrolan 1:1 pengirim.
  ///
  /// **A3:** Mendukung dekripsi v1 maupun Protokol v2 melalui `ChatRepository.decryptAndHandleDirectMessage`
  /// serta opsional gerbang pra-dekripsi Guest ([isGuestCloaked]).
  Future<int> syncPendingControlMessages({
    bool Function(String roomId)? isGuestCloaked,
  }) async {
    if (_isSyncingControlMessages) return 0;
    final currentUserId = _supabase.currentUserId;
    if (currentUserId == null) return 0;

    _isSyncingControlMessages = true;
    int processedCount = 0;
    try {
      final hiddenRows = await _supabase.client
          .from('hidden_messages')
          .select('message_id')
          .eq('profile_id', currentUserId)
          .timeout(const Duration(seconds: 4));
      final hiddenIds = (hiddenRows as List)
          .map((r) => r['message_id'] as String?)
          .whereType<String>()
          .toSet();

      final rows = await _supabase.client
          .from('messages')
          .select(
            'id, room_id, sender_id, content, msg_type, is_encrypted, '
            'encryption_version, is_control_event, created_at, updated_at',
          )
          .eq('msg_type', 'system')
          .eq('is_encrypted', true)
          .eq('is_deleted', false)
          .eq('is_silent_deleted', false)
          .neq('sender_id', currentUserId)
          .order('created_at', ascending: true)
          .limit(50)
          .timeout(const Duration(seconds: 6));

      for (final row in (rows as List)) {
        final msgId = row['id'] as String?;
        final roomId = row['room_id'] as String?;
        final senderId = row['sender_id'] as String?;
        final rawContent = row['content'] as String?;
        if (msgId == null ||
            roomId == null ||
            senderId == null ||
            rawContent == null ||
            rawContent.isEmpty ||
            hiddenIds.contains(msgId)) {
          continue;
        }
        // Gerbang pra-dekripsi Guest: jangan memicu dekripsi/ack pada room tertutup mode tamu.
        if (isGuestCloaked != null && isGuestCloaked(roomId)) {
          continue;
        }

        try {
          final nowIso = DateTime.now().toUtc().toIso8601String();
          final msg = Message.fromJson({
            'id': msgId,
            'room_id': roomId,
            'sender_id': senderId,
            'content': rawContent,
            'msg_type': row['msg_type'] ?? 'system',
            'is_encrypted': row['is_encrypted'] ?? true,
            'encryption_version': row['encryption_version'] ?? 0,
            'is_control_event': row['is_control_event'] ?? false,
            'created_at': row['created_at'] ?? nowIso,
            'updated_at': row['updated_at'] ?? nowIso,
          });

          final res = await _chatRepository.decryptAndHandleDirectMessage(
            roomId: roomId,
            msg: msg,
            currentUserId: currentUserId,
          );
          if (res.isUndecryptable) continue;
          if (res.isControl) {
            if (res.handledByControl) processedCount++;
            unawaited(_chatRepository.hideMessageForMe(msgId, roomId: roomId));
          }
        } catch (e) {
          _logger.w(
            'Gagal menyinkronkan pesan kontrol ($msgId): ${e.runtimeType}',
          );
        }
      }
    } catch (e) {
      _logger.w('syncPendingControlMessages gagal: ${e.runtimeType}');
    } finally {
      _isSyncingControlMessages = false;
    }
    return processedCount;
  }

  /// Menjalankan Rekeying Wajib saat ada anggota yang keluar atau dikeluarkan (Kick) dari grup.
  /// Sesuai §4.2:
  /// - Sender key lama dimusnahkan.
  /// - Kunci baru (keyId + 1) dibuat.
  /// - State anggota yang dikeluarkan dibersihkan dari DB lokal.
  /// - Sender key baru didistribusikan HANYA kepada anggota yang tersisa.
  Future<void> rekeyGroupOnMembershipChange({
    required String groupId,
    required String currentUserId,
    required List<String> remainingMemberIds,
    String? excludedMemberId,
  }) async {
    _logger.i('Memulai Rekeying grup $groupId akibat perubahan keanggotaan...');

    // 1. Ambil keyId terakhir
    final existingKey = await _senderKeyStore.getOurSenderKey(groupId);
    final nextKeyId = (existingKey?.keyId ?? 0) + 1;

    // 2. Generate sender key baru dengan keyId bertambah
    final newRecord = await _groupE2eeService.generateSenderKey(
      groupId,
      keyId: nextKeyId,
    );

    // 3. Jika ada anggota yang dikeluarkan, hapus seluruh state pengirim miliknya
    if (excludedMemberId != null && excludedMemberId.isNotEmpty) {
      await _senderKeyStore.deleteSenderStatesForSender(groupId, excludedMemberId);
      _logger.d('State sender key untuk anggota tereksklusi $excludedMemberId dihapus');
    }

    // 4. Distribusikan kunci baru HANYA ke sisa anggota yang sah
    final skdm = await buildSignedSkdm(newRecord, currentUserId);
    final controlPayload = jsonEncode({
      'type': controlTypeSkdm,
      'payload': skdm.toJson(),
    });

    final newlyDistributed = <String>[];
    for (final memberId in remainingMemberIds) {
      if (memberId == currentUserId || memberId == excludedMemberId) continue;

      try {
        final directRoomId = await _chatRepository.createRoom(memberId, 'normal');
        await _chatRepository.sendMessage(
          directRoomId,
          controlPayload,
          type: MessageType.system,
          isGroup: false,
        );
        newlyDistributed.add(memberId);
      } catch (e) {
        _logger.w('Gagal mengirim rekey SKDM ke $memberId: $e');
      }
    }
    if (newlyDistributed.isNotEmpty) {
      await _senderKeyStore.markMembersDistributed(
        groupId,
        newRecord.keyId,
        newlyDistributed,
      );
    }

    _logger.i('Rekeying grup $groupId selesai (KeyId baru: $nextKeyId)');
  }
}
