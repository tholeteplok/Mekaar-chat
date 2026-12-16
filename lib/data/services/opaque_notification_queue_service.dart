import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/mekaar_secure_storage.dart';

enum OpaqueDrainVisibility {
  visible,
  deferredForOtherSession,
  deletedOnServer,
  decryptFailedRetryLater,
  rejectedSkippedKey,
}

/// Amplop referensi buram (Kontrak A): hanya referensi + waktu masuk.
/// Dilarang memuat nama pengirim, isi plaintext, atau label sesi/vault.
class OpaqueQueueEnvelope {
  final String envelopeId;
  final String roomId;
  final String senderId;
  final DateTime receivedAtUtc;
  final String senderChainKey;
  final int messageIndex;
  final String ciphertextB64;

  const OpaqueQueueEnvelope({
    required this.envelopeId,
    this.roomId = '',
    this.senderId = '',
    required this.receivedAtUtc,
    String? senderChainKey,
    this.messageIndex = 0,
    this.ciphertextB64 = '',
  }) : senderChainKey = senderChainKey ?? (senderId != '' ? senderId : 'unknown');

  Map<String, dynamic> toJson() => {
        'envelope_id': envelopeId,
        'message_id': envelopeId,
        'room_id': roomId,
        'sender_id': senderId,
        'received_at_ms': receivedAtUtc.toUtc().millisecondsSinceEpoch,
        'sender_chain_key': senderChainKey,
        'message_index': messageIndex,
        'ciphertext_b64': ciphertextB64,
      };

  factory OpaqueQueueEnvelope.fromJson(Map<String, dynamic> json) {
    final receivedMs = (json['received_at_ms'] as num?)?.toInt() ?? 0;
    final id = (json['message_id'] ?? json['envelope_id'] ?? '').toString();
    final sender = (json['sender_id'] ?? '').toString();
    final chain = (json['sender_chain_key'] ??
            (sender.isNotEmpty ? sender : 'unknown'))
        .toString();
    return OpaqueQueueEnvelope(
      envelopeId: id,
      roomId: (json['room_id'] ?? '').toString(),
      senderId: sender,
      receivedAtUtc: DateTime.fromMillisecondsSinceEpoch(
        receivedMs,
        isUtc: true,
      ),
      senderChainKey: chain,
      messageIndex: (json['message_index'] as num?)?.toInt() ?? 0,
      ciphertextB64: (json['ciphertext_b64'] ?? '').toString(),
    );
  }
}

class OpaqueDrainReport {
  final int deliveredCount;
  final int deferredCount;
  final int deletedOnServerCount;
  final int decryptFailedCount;
  final int expiredPurgedCount;
  final int rejectedSkippedKeyCount;
  final bool stoppedEarly;

  const OpaqueDrainReport({
    this.deliveredCount = 0,
    this.deferredCount = 0,
    this.deletedOnServerCount = 0,
    this.decryptFailedCount = 0,
    this.expiredPurgedCount = 0,
    this.rejectedSkippedKeyCount = 0,
    this.stoppedEarly = false,
  });
}

class _SenderChainState {
  int lastCommittedIndex;
  final Map<int, int> skippedKeyTsMs;

  _SenderChainState({
    required this.lastCommittedIndex,
    required this.skippedKeyTsMs,
  });

  Map<String, dynamic> toJson() => {
        'last_committed_index': lastCommittedIndex,
        'skipped': skippedKeyTsMs.map((k, v) => MapEntry(k.toString(), v)),
      };

  factory _SenderChainState.fromJson(Map<String, dynamic> json) {
    final lastIdx = (json['last_committed_index'] as num?)?.toInt() ?? -1;
    final rawSkipped = json['skipped'];
    final skipped = <int, int>{};
    if (rawSkipped is Map) {
      for (final entry in rawSkipped.entries) {
        final idx = int.tryParse(entry.key.toString());
        final ts = (entry.value as num?)?.toInt();
        if (idx != null && ts != null) {
          skipped[idx] = ts;
        }
      }
    }
    return _SenderChainState(
      lastCommittedIndex: lastIdx,
      skippedKeyTsMs: skipped,
    );
  }
}

class _QueueState {
  final List<OpaqueQueueEnvelope> envelopes;
  final Map<String, int> dedupByEnvelopeId;
  final Map<String, _SenderChainState> chainsBySender;

  _QueueState({
    required this.envelopes,
    required this.dedupByEnvelopeId,
    required this.chainsBySender,
  });

  factory _QueueState.empty() => _QueueState(
        envelopes: <OpaqueQueueEnvelope>[],
        dedupByEnvelopeId: <String, int>{},
        chainsBySender: <String, _SenderChainState>{},
      );

  Map<String, dynamic> toJson() => {
        'envelopes': envelopes.map((e) => e.toJson()).toList(),
        'dedup': dedupByEnvelopeId,
        'chains': chainsBySender.map((k, v) => MapEntry(k, v.toJson())),
      };

  factory _QueueState.fromJson(Map<String, dynamic> json) {
    final rawEnvs = json['envelopes'];
    final envs = <OpaqueQueueEnvelope>[];
    if (rawEnvs is List) {
      for (final item in rawEnvs) {
        if (item is Map<String, dynamic>) {
          envs.add(OpaqueQueueEnvelope.fromJson(item));
        } else if (item is Map) {
          envs.add(
            OpaqueQueueEnvelope.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final dedup = <String, int>{};
    final rawDedup = json['dedup'];
    if (rawDedup is Map) {
      for (final e in rawDedup.entries) {
        final ts = (e.value as num?)?.toInt();
        if (ts != null) dedup[e.key.toString()] = ts;
      }
    }
    final chains = <String, _SenderChainState>{};
    final rawChains = json['chains'];
    if (rawChains is Map) {
      for (final e in rawChains.entries) {
        if (e.value is Map) {
          chains[e.key.toString()] = _SenderChainState.fromJson(
            Map<String, dynamic>.from(e.value as Map),
          );
        }
      }
    }
    return _QueueState(
      envelopes: envs,
      dedupByEnvelopeId: dedup,
      chainsBySender: chains,
    );
  }
}

/// Antrean referensi buram terenkripsi (Kontrak A).
/// - Terenkripsi XChaCha20-Poly1305 memakai kunci penyimpanan aman terpisah dari DEK.
/// - Dedup persisten 7 hari; kedaluwarsa antrean 7 hari dibuang diam-diam.
/// - Maks 1.000 amplop (kelebihan membuang tertua).
/// - Skipped keys: batas 1.000 per rantai pengirim, kedaluwarsa 30 hari.
class OpaqueNotificationQueueService {
  OpaqueNotificationQueueService({
    FlutterSecureStorage? secureStorage,
    Future<SharedPreferences> Function()? prefsProvider,
  })  : _secureStorage = secureStorage ?? MekaarSecureStorage.instance,
        _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  static final OpaqueNotificationQueueService instance =
      OpaqueNotificationQueueService();
  static final Logger _logger = Logger();

  static const String queueKeyStorageKey = 'mekaar_d17_opaque_queue_key_v1';
  static const String queueBlobPrefKey = 'mekaar_d17_opaque_queue_blob_v1';
  static const String corruptBackupPrefPrefix =
      'mekaar_d17_opaque_queue_corrupt_';
  static const Duration queueTtl = Duration(days: 7);
  static const int maxQueueSize = 1000;
  static const int maxSkippedKeysPerSender = 1000;
  static const Duration skippedKeysTtl = Duration(days: 30);

  final FlutterSecureStorage _secureStorage;
  final Future<SharedPreferences> Function() _prefsProvider;
  final Xchacha20 _cipher = Xchacha20.poly1305Aead();
  final Random _random = Random.secure();

  Future<SecretKey> _getOrCreateQueueKey() async {
    final existing = await _secureStorage.read(key: queueKeyStorageKey);
    if (existing != null && existing.isNotEmpty) {
      final bytes = base64Decode(existing);
      if (bytes.length == 32) {
        return SecretKey(bytes);
      }
    }
    final keyBytes = List<int>.generate(32, (_) => _random.nextInt(256));
    await _secureStorage.write(
      key: queueKeyStorageKey,
      value: base64Encode(keyBytes),
    );
    return SecretKey(keyBytes);
  }

  Future<({ _QueueState state, int expiredCount })> _loadStateWithPrunedCount(
    DateTime nowUtc,
  ) async {
    final prefs = await _prefsProvider();
    final raw = prefs.getString(queueBlobPrefKey);
    if (raw == null || raw.isEmpty) {
      return (state: _QueueState.empty(), expiredCount: 0);
    }
    try {
      final key = await _getOrCreateQueueKey();
      final box = SecretBox.fromConcatenation(
        base64Decode(raw),
        nonceLength: 24,
        macLength: 16,
      );
      final plainBytes = await _cipher.decrypt(box, secretKey: key);
      final decoded = jsonDecode(utf8.decode(plainBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Root antrean buram bukan objek JSON.');
      }
      final state = _QueueState.fromJson(decoded);
      final expiredCount = _pruneExpired(state, nowUtc);
      return (state: state, expiredCount: expiredCount);
    } catch (e) {
      // Keadaan antrean rusak / kunci gagal: JANGAN timpa berkas lama secara senyap.
      // Karantina salinan korup untuk laporan internal agar amplop baru bisa masuk.
      final quarantineKey =
          '$corruptBackupPrefPrefix${nowUtc.millisecondsSinceEpoch}';
      await prefs.setString(quarantineKey, raw);
      await prefs.remove(queueBlobPrefKey);
      _logger.w(
        'Antrean buram gagal didekripsi ($e); berkas lama dikarantina ke $quarantineKey.',
      );
      return (state: _QueueState.empty(), expiredCount: 0);
    }
  }

  Future<_QueueState> _loadState(DateTime nowUtc) async =>
      (await _loadStateWithPrunedCount(nowUtc)).state;

  Future<void> _saveState(_QueueState state) async {
    final prefs = await _prefsProvider();
    final key = await _getOrCreateQueueKey();
    final plainBytes = utf8.encode(jsonEncode(state.toJson()));
    final box = await _cipher.encrypt(plainBytes, secretKey: key);
    await prefs.setString(
      queueBlobPrefKey,
      base64Encode(box.concatenation()),
    );
  }

  int _pruneExpired(_QueueState state, DateTime nowUtc) {
    final queueCutoff = nowUtc.subtract(queueTtl).millisecondsSinceEpoch;
    final skippedCutoff =
        nowUtc.subtract(skippedKeysTtl).millisecondsSinceEpoch;

    final beforeCount = state.envelopes.length;
    state.envelopes.removeWhere(
      (e) => e.receivedAtUtc.toUtc().millisecondsSinceEpoch < queueCutoff,
    );
    state.dedupByEnvelopeId.removeWhere((_, tsMs) => tsMs < queueCutoff);

    for (final chain in state.chainsBySender.values) {
      chain.skippedKeyTsMs.removeWhere((_, tsMs) => tsMs < skippedCutoff);
    }
    return beforeCount - state.envelopes.length;
  }

  bool _isSkippedKeyJumpOverLimit(
    _SenderChainState chain,
    int messageIndex,
    DateTime nowUtc,
  ) {
    if (chain.lastCommittedIndex < 0) {
      return messageIndex > maxSkippedKeysPerSender;
    }
    final gap = messageIndex - chain.lastCommittedIndex - 1;
    if (gap <= 0) return false;
    return (chain.skippedKeyTsMs.length + gap) > maxSkippedKeysPerSender;
  }

  /// Menambahkan amplop buram baru ke antrean dengan dedup persisten 7 hari,
  /// batas maks 1.000 amplop (kelebihan membuang tertua), dan penolakan
  /// diam-diam bila melampaui batas skipped keys 1.000.
  Future<bool> enqueue(
    OpaqueQueueEnvelope envelope, {
    DateTime? nowUtc,
  }) async {
    final now = (nowUtc ?? DateTime.now()).toUtc();
    if (envelope.envelopeId.isEmpty) return false;
    if (now.difference(envelope.receivedAtUtc.toUtc()) > queueTtl) {
      return false;
    }

    final state = await _loadState(now);
    if (state.dedupByEnvelopeId.containsKey(envelope.envelopeId)) {
      await _saveState(state);
      return false;
    }

    final chain = state.chainsBySender.putIfAbsent(
      envelope.senderChainKey,
      () => _SenderChainState(lastCommittedIndex: -1, skippedKeyTsMs: {}),
    );

    if (_isSkippedKeyJumpOverLimit(chain, envelope.messageIndex, now)) {
      state.dedupByEnvelopeId[envelope.envelopeId] =
          envelope.receivedAtUtc.toUtc().millisecondsSinceEpoch;
      await _saveState(state);
      return false;
    }

    state.dedupByEnvelopeId[envelope.envelopeId] =
        envelope.receivedAtUtc.toUtc().millisecondsSinceEpoch;
    state.envelopes.add(envelope);
    state.envelopes.sort((a, b) => a.receivedAtUtc.compareTo(b.receivedAtUtc));
    while (state.envelopes.length > maxQueueSize) {
      state.envelopes.removeAt(0);
    }
    await _saveState(state);
    return true;
  }

  Future<List<OpaqueQueueEnvelope>> listEnvelopes({DateTime? nowUtc}) async {
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final state = await _loadState(now);
    await _saveState(state);
    final sorted = List<OpaqueQueueEnvelope>.from(state.envelopes)
      ..sort((a, b) => a.receivedAtUtc.compareTo(b.receivedAtUtc));
    return sorted;
  }

  /// Menguras antrean secara kronologis (`receivedAtUtc` naik) sesudah PIN dibuka.
  Future<OpaqueDrainReport> drainForUnlockedSession({
    required Future<OpaqueDrainVisibility> Function(OpaqueQueueEnvelope env)
        decryptAndClassify,
    bool Function()? shouldStop,
    DateTime? nowUtc,
  }) async {
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final loaded = await _loadStateWithPrunedCount(now);
    final state = loaded.state;
    final expiredCount = loaded.expiredCount;

    final chronological = List<OpaqueQueueEnvelope>.from(state.envelopes)
      ..sort((a, b) => a.receivedAtUtc.compareTo(b.receivedAtUtc));

    var delivered = 0;
    var deferred = 0;
    var deletedOnServer = 0;
    var decryptFailed = 0;
    var rejected = 0;
    var stoppedEarly = false;

    for (final env in chronological) {
      if (shouldStop != null && shouldStop()) {
        stoppedEarly = true;
        break;
      }

      final chain = state.chainsBySender.putIfAbsent(
        env.senderChainKey,
        () => _SenderChainState(lastCommittedIndex: -1, skippedKeyTsMs: {}),
      );

      if (_isSkippedKeyJumpOverLimit(chain, env.messageIndex, now)) {
        state.envelopes.removeWhere((e) => e.envelopeId == env.envelopeId);
        rejected++;
        continue;
      }

      final visibility = await decryptAndClassify(env);
      switch (visibility) {
        case OpaqueDrainVisibility.visible:
          if (env.messageIndex > chain.lastCommittedIndex) {
            final nowMs = now.millisecondsSinceEpoch;
            for (var idx = chain.lastCommittedIndex + 1;
                idx < env.messageIndex;
                idx++) {
              if (idx >= 0) {
                chain.skippedKeyTsMs[idx] = nowMs;
              }
            }
            chain.lastCommittedIndex = env.messageIndex;
          } else {
            chain.skippedKeyTsMs.remove(env.messageIndex);
          }
          state.envelopes.removeWhere((e) => e.envelopeId == env.envelopeId);
          delivered++;
          await _saveState(state);
        case OpaqueDrainVisibility.deferredForOtherSession:
          deferred++;
        case OpaqueDrainVisibility.deletedOnServer:
          state.envelopes.removeWhere((e) => e.envelopeId == env.envelopeId);
          deletedOnServer++;
          await _saveState(state);
        case OpaqueDrainVisibility.decryptFailedRetryLater:
          // Tahan di antrean sampai kedaluwarsa 7 hari; amplop lain tetap mengalir.
          decryptFailed++;
        case OpaqueDrainVisibility.rejectedSkippedKey:
          // Tolak + ack-buang, tanpa UI/badge, rantai tidak berubah.
          state.envelopes.removeWhere((e) => e.envelopeId == env.envelopeId);
          rejected++;
          await _saveState(state);
      }
    }

    await _saveState(state);
    return OpaqueDrainReport(
      deliveredCount: delivered,
      deferredCount: deferred,
      deletedOnServerCount: deletedOnServer,
      decryptFailedCount: decryptFailed,
      expiredPurgedCount: expiredCount,
      rejectedSkippedKeyCount: rejected,
      stoppedEarly: stoppedEarly,
    );
  }

  /// Membersihkan seluruh antrean & kuncinya hanya saat logout / hapus akun.
  Future<void> clearOnAccountLogout() async {
    final prefs = await _prefsProvider();
    await prefs.remove(queueBlobPrefKey);
    await _secureStorage.delete(key: queueKeyStorageKey);
  }

  /// Membaca JSON mentah terenkripsi di SharedPreferences (untuk uji kontrak).
  Future<String?> readRawEncryptedBlobForTest() async {
    final prefs = await _prefsProvider();
    return prefs.getString(queueBlobPrefKey);
  }
}
