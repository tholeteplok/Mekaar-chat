import 'dart:async';
import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:logger/logger.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import '../models/group_sender_key_models.dart';
import 'local_message_database.dart';

/// Kontrak penyimpanan state sender key kriptografi grup (Chain Key, Skipped Keys, Counter).
abstract class SenderKeyStore {
  /// Menyimpan atau memperbarui sender key milik kita sendiri untuk grup tertentu.
  Future<void> saveOurSenderKey(SenderKeyRecord record);

  /// Mengambil sender key aktif milik kita sendiri untuk grup tertentu.
  Future<SenderKeyRecord?> getOurSenderKey(String groupId);

  /// Menghapus sender key milik kita sendiri (misal saat keluar dari grup).
  Future<void> deleteOurSenderKey(String groupId);

  /// Menyimpan atau memperbarui state sender key milik anggota lain.
  Future<void> saveSenderState(SenderKeyState state);

  /// Mengambil state sender key milik anggota lain untuk grup, pengirim, dan keyId spesifik.
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menghapus state sender key anggota lain untuk grup, pengirim, dan keyId spesifik.
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menghapus seluruh state sender key untuk seorang anggota dalam suatu grup (misal saat anggota di-kick/keluar).
  Future<void> deleteSenderStatesForSender(String groupId, String senderId);

  /// Menghapus seluruh state sender key untuk suatu grup (misal saat grup dihapus atau di-reset).
  Future<void> deleteSenderStatesForGroup(String groupId);

  /// Membersihkan seluruh kunci pengirim kita dan state anggota untuk suatu grup (misal saat keluar grup).
  Future<void> clearGroup(String groupId);

  /// Menyimpan message key yang terlewati saat pesan tiba di luar urutan (out-of-order).
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey);

  /// Mengambil dan **seketika menghapus** message key terlewati dari penyimpanan (Zeroisasi/Forward Secrecy).
  /// Mengembalikan `null` jika kunci tidak ditemukan atau sudah pernah dipakai.
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  );

  /// Menghitung jumlah skipped keys yang saat ini disimpan untuk pengirim tertentu.
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Membersihkan skipped keys yang sudah kedaluwarsa.
  Future<void> purgeExpiredSkippedKeys([DateTime? now]);

  /// Mengambil daftar ID anggota terakhir yang diketahui untuk suatu grup secara persisten.
  /// Digunakan untuk mendeteksi penyusutan keanggotaan (membership shrink) bahkan setelah aplikasi di-restart.
  Future<List<String>?> getLastKnownMemberIds(String groupId);

  /// Menyimpan daftar ID anggota terakhir yang diketahui untuk suatu grup secara persisten.
  Future<void> saveLastKnownMemberIds(String groupId, List<String> memberIds);

  /// Mengambil himpunan ID anggota yang sudah menerima SKDM untuk (groupId, keyId).
  Future<Set<String>> getDistributedMemberIds(String groupId, int keyId);

  /// Menandai anggota tertentu telah menerima SKDM untuk (groupId, keyId).
  Future<void> markMembersDistributed(
    String groupId,
    int keyId,
    Iterable<String> memberIds,
  );

  /// Menghapus state sender key & skipped keys kuno dengan keyId < minKeyIdToKeep.
  Future<void> purgeOldSenderStates(
    String groupId,
    String senderId,
    int minKeyIdToKeep,
  );

  /// Mengambil himpunan ID pesan kontrol E2EE yang sudah selesai diproses secara terminal
  /// (berhasil diproses, ditolak permanen, atau gagal ratchet/kripto permanen).
  Future<Set<String>> getTerminalControlMessageIds();

  /// Menandai ID pesan kontrol E2EE sebagai terminal secara persisten.
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds);

  /// Menghapus seluruh state sender key (misal saat logout atau wipe).
  Future<void> clearAll();
}

/// Implementasi penyimpanan SenderKeyStore berbasis memori (In-Memory).
/// Digunakan untuk unit testing, lingkungan headless, atau isolasi deterministik.
class InMemorySenderKeyStore implements SenderKeyStore {
  final Map<String, SenderKeyRecord> _ourKeys = {};
  final Map<String, SenderKeyState> _senderStates = {};
  final Map<String, SkippedMessageKey> _skippedKeys = {};
  final Map<String, List<String>> _persistedMemberIds = {};
  final Map<String, Set<String>> _distributedMembers = {};
  final Set<String> _terminalControlIds = {};

  String _senderStateKey(String groupId, String senderId, int keyId) =>
      '$groupId:$senderId:$keyId';

  String _skippedKeyId(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) =>
      '$groupId:$senderId:$keyId:$counter';

  @override
  Future<void> saveOurSenderKey(SenderKeyRecord record) async {
    _ourKeys[record.groupId] = record;
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKey(String groupId) async {
    return _ourKeys[groupId];
  }

  @override
  Future<void> deleteOurSenderKey(String groupId) async {
    _ourKeys.remove(groupId);
  }

  @override
  Future<void> saveSenderState(SenderKeyState state) async {
    final key = _senderStateKey(state.groupId, state.senderId, state.keyId);
    _senderStates[key] = state;
  }

  @override
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final key = _senderStateKey(groupId, senderId, keyId);
    return _senderStates[key];
  }

  @override
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final key = _senderStateKey(groupId, senderId, keyId);
    _senderStates.remove(key);
  }

  @override
  Future<void> deleteSenderStatesForSender(String groupId, String senderId) async {
    _senderStates.removeWhere((k, _) => k.startsWith('$groupId:$senderId:'));
    _skippedKeys.removeWhere((k, _) => k.startsWith('$groupId:$senderId:'));
  }

  @override
  Future<void> deleteSenderStatesForGroup(String groupId) async {
    _senderStates.removeWhere((k, _) => k.startsWith('$groupId:'));
    _skippedKeys.removeWhere((k, _) => k.startsWith('$groupId:'));
  }

  @override
  Future<void> clearGroup(String groupId) async {
    await deleteOurSenderKey(groupId);
    await deleteSenderStatesForGroup(groupId);
    _persistedMemberIds.remove(groupId);
    _distributedMembers.removeWhere((k, _) => k.startsWith('$groupId:'));
  }

  @override
  Future<List<String>?> getLastKnownMemberIds(String groupId) async {
    final list = _persistedMemberIds[groupId];
    return list != null ? List<String>.from(list) : null;
  }

  @override
  Future<void> saveLastKnownMemberIds(String groupId, List<String> memberIds) async {
    final sorted = List<String>.from(memberIds)..sort();
    _persistedMemberIds[groupId] = sorted;
  }

  @override
  Future<Set<String>> getDistributedMemberIds(String groupId, int keyId) async {
    final set = _distributedMembers['$groupId:$keyId'];
    return set != null ? Set<String>.from(set) : <String>{};
  }

  @override
  Future<void> markMembersDistributed(
    String groupId,
    int keyId,
    Iterable<String> memberIds,
  ) async {
    final set = _distributedMembers.putIfAbsent('$groupId:$keyId', () => <String>{});
    set.addAll(memberIds);
  }

  @override
  Future<void> purgeOldSenderStates(
    String groupId,
    String senderId,
    int minKeyIdToKeep,
  ) async {
    _senderStates.removeWhere(
      (k, v) =>
          v.groupId == groupId &&
          v.senderId == senderId &&
          v.keyId < minKeyIdToKeep,
    );
    _skippedKeys.removeWhere(
      (k, v) =>
          v.groupId == groupId &&
          v.senderId == senderId &&
          v.keyId < minKeyIdToKeep,
    );
  }

  @override
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey) async {
    final key = _skippedKeyId(
      skippedKey.groupId,
      skippedKey.senderId,
      skippedKey.keyId,
      skippedKey.counter,
    );
    _skippedKeys[key] = skippedKey;
  }

  @override
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) async {
    final key = _skippedKeyId(groupId, senderId, keyId, counter);
    final found = _skippedKeys.remove(key);
    if (found != null && found.expiresAt.isBefore(DateTime.now())) {
      return null;
    }
    return found;
  }

  @override
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final prefix = '$groupId:$senderId:$keyId:';
    return _skippedKeys.keys.where((k) => k.startsWith(prefix)).length;
  }

  @override
  Future<void> purgeExpiredSkippedKeys([DateTime? now]) async {
    final threshold = now ?? DateTime.now();
    _skippedKeys.removeWhere((_, v) => v.expiresAt.isBefore(threshold));
  }

  @override
  Future<Set<String>> getTerminalControlMessageIds() async {
    return Set<String>.from(_terminalControlIds);
  }

  @override
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds) async {
    for (final id in messageIds) {
      if (id.isNotEmpty) {
        _terminalControlIds.add(id);
      }
    }
  }

  @override
  Future<void> clearAll() async {
    _ourKeys.clear();
    _senderStates.clear();
    _skippedKeys.clear();
    _persistedMemberIds.clear();
    _distributedMembers.clear();
    _terminalControlIds.clear();
  }
}

/// Implementasi penyimpanan SenderKeyStore berbasis SQLCipher (AES-256 terenkripsi lokal).
/// Menggunakan tabel di LocalMessageDatabase untuk menjamin persistensi aman at-rest.
class SqlCipherSenderKeyStore implements SenderKeyStore {
  SqlCipherSenderKeyStore._();
  static final SqlCipherSenderKeyStore instance = SqlCipherSenderKeyStore._();

  static final Logger _logger = Logger();
  static const String tableOurKeys = 'group_sender_keys';
  static const String tableSenderStates = 'group_sender_states';
  static const String tableSkippedKeys = 'group_skipped_keys';
  static const String tableMembershipTracker = 'group_membership_tracker';
  static const String tableSkdmDistributed = 'group_skdm_distributed';
  static const String tableProcessedControls = 'group_processed_controls';
  static const int _maxProcessedControls = 3000;
  static const int _retainedProcessedControls = 2500;

  static final Ed25519 _ed25519 = Ed25519();

  Future<Database> get _db async => await LocalMessageDatabase.instance.database;

  /// Inisialisasi skema tabel SQLCipher untuk sender keys (dipanggil pada open/upgrade DB).
  static Future<void> createTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableOurKeys (
        group_id TEXT PRIMARY KEY,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_seed TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSenderStates (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSkippedKeys (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        counter INTEGER NOT NULL,
        message_key TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id, counter)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableMembershipTracker (
        group_id TEXT PRIMARY KEY,
        member_ids TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSkdmDistributed (
        group_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        member_id TEXT NOT NULL,
        distributed_at TEXT NOT NULL,
        PRIMARY KEY (group_id, key_id, member_id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableProcessedControls (
        message_id TEXT PRIMARY KEY,
        recorded_at TEXT NOT NULL
      )
    ''');
  }

  @override
  Future<void> saveOurSenderKey(SenderKeyRecord record) async {
    try {
      final db = await _db;
      final seed = await record.signingKeyPair.extractPrivateKeyBytes();
      await db.insert(
        tableOurKeys,
        {
          'group_id': record.groupId,
          'key_id': record.keyId,
          'chain_key': base64Encode(record.chainKey),
          'signing_seed': base64Encode(seed),
          'signing_pub_key': base64Encode(record.signingPublicKeyBytes),
          'counter': record.counter,
          'created_at': record.createdAt.toIso8601String(),
          'updated_at': record.updatedAt.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan our sender key: $e');
      rethrow;
    }
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKey(String groupId) async {
    try {
      final db = await _db;
      final rows = await db.query(
        tableOurKeys,
        where: 'group_id = ?',
        whereArgs: [groupId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;

      final seed = base64Decode(row['signing_seed'] as String);
      final keyPair = await _ed25519.newKeyPairFromSeed(seed);
      final pubKeyBytes = base64Decode(row['signing_pub_key'] as String);

      return SenderKeyRecord(
        groupId: row['group_id'] as String,
        keyId: row['key_id'] as int,
        chainKey: base64Decode(row['chain_key'] as String),
        signingKeyPair: keyPair,
        signingPublicKeyBytes: pubKeyBytes,
        counter: row['counter'] as int,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
      );
    } catch (e) {
      _logger.w('Gagal membaca our sender key untuk grup $groupId: $e');
      return null;
    }
  }

  @override
  Future<void> deleteOurSenderKey(String groupId) async {
    try {
      final db = await _db;
      await db.delete(
        tableOurKeys,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus our sender key: $e');
    }
  }

  @override
  Future<void> saveSenderState(SenderKeyState state) async {
    try {
      final db = await _db;
      await db.insert(
        tableSenderStates,
        {
          'group_id': state.groupId,
          'sender_id': state.senderId,
          'key_id': state.keyId,
          'chain_key': base64Encode(state.chainKey),
          'signing_pub_key': base64Encode(state.signingPublicKeyBytes),
          'counter': state.counter,
          'updated_at': state.updatedAt.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan sender state: $e');
      rethrow;
    }
  }

  @override
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      final rows = await db.query(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;

      return SenderKeyState(
        groupId: row['group_id'] as String,
        senderId: row['sender_id'] as String,
        keyId: row['key_id'] as int,
        chainKey: base64Decode(row['chain_key'] as String),
        signingPublicKeyBytes:
            base64Decode(row['signing_pub_key'] as String),
        counter: row['counter'] as int,
        updatedAt: DateTime.parse(row['updated_at'] as String),
      );
    } catch (e) {
      _logger.w('Gagal membaca sender state ($groupId, $senderId, $keyId): $e');
      return null;
    }
  }

  @override
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender state: $e');
    }
  }

  @override
  Future<void> deleteSenderStatesForSender(String groupId, String senderId) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
      );
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender states ($groupId, $senderId): $e');
    }
  }

  @override
  Future<void> deleteSenderStatesForGroup(String groupId) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender states grup $groupId: $e');
    }
  }

  @override
  Future<void> clearGroup(String groupId) async {
    try {
      final db = await _db;
      await deleteOurSenderKey(groupId);
      await deleteSenderStatesForGroup(groupId);
      await db.delete(
        tableMembershipTracker,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
      await db.delete(
        tableSkdmDistributed,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal clear group $groupId: $e');
    }
  }

  @override
  Future<List<String>?> getLastKnownMemberIds(String groupId) async {
    try {
      final db = await _db;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS $tableMembershipTracker (
          group_id TEXT PRIMARY KEY,
          member_ids TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      final rows = await db.query(
        tableMembershipTracker,
        where: 'group_id = ?',
        whereArgs: [groupId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final raw = rows.first['member_ids'] as String;
      final list = (jsonDecode(raw) as List).cast<String>();
      return list;
    } catch (e) {
      _logger.w('Gagal membaca last known member IDs untuk grup $groupId: $e');
      return null;
    }
  }

  @override
  Future<void> saveLastKnownMemberIds(String groupId, List<String> memberIds) async {
    try {
      final db = await _db;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS $tableMembershipTracker (
          group_id TEXT PRIMARY KEY,
          member_ids TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      final sorted = List<String>.from(memberIds)..sort();
      await db.insert(
        tableMembershipTracker,
        {
          'group_id': groupId,
          'member_ids': jsonEncode(sorted),
          'updated_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan last known member IDs untuk grup $groupId: $e');
      rethrow;
    }
  }

  @override
  Future<Set<String>> getDistributedMemberIds(String groupId, int keyId) async {
    try {
      final db = await _db;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS $tableSkdmDistributed (
          group_id TEXT NOT NULL,
          key_id INTEGER NOT NULL,
          member_id TEXT NOT NULL,
          distributed_at TEXT NOT NULL,
          PRIMARY KEY (group_id, key_id, member_id)
        )
      ''');
      final rows = await db.query(
        tableSkdmDistributed,
        columns: ['member_id'],
        where: 'group_id = ? AND key_id = ?',
        whereArgs: [groupId, keyId],
      );
      return rows.map((r) => r['member_id'] as String).toSet();
    } catch (e) {
      _logger.w('Gagal membaca distributed members ($groupId, $keyId): $e');
      return <String>{};
    }
  }

  @override
  Future<void> markMembersDistributed(
    String groupId,
    int keyId,
    Iterable<String> memberIds,
  ) async {
    final ids = memberIds.toList();
    if (ids.isEmpty) return;
    try {
      final db = await _db;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS $tableSkdmDistributed (
          group_id TEXT NOT NULL,
          key_id INTEGER NOT NULL,
          member_id TEXT NOT NULL,
          distributed_at TEXT NOT NULL,
          PRIMARY KEY (group_id, key_id, member_id)
        )
      ''');
      final now = DateTime.now().toUtc().toIso8601String();
      final batch = db.batch();
      for (final memberId in ids) {
        batch.insert(
          tableSkdmDistributed,
          {
            'group_id': groupId,
            'key_id': keyId,
            'member_id': memberId,
            'distributed_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    } catch (e) {
      _logger.w('Gagal menandai distributed members ($groupId, $keyId): $e');
    }
  }

  @override
  Future<void> purgeOldSenderStates(
    String groupId,
    String senderId,
    int minKeyIdToKeep,
  ) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ? AND key_id < ?',
        whereArgs: [groupId, senderId, minKeyIdToKeep],
      );
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ? AND sender_id = ? AND key_id < ?',
        whereArgs: [groupId, senderId, minKeyIdToKeep],
      );
    } catch (e) {
      _logger.w('Gagal membersihkan sender state kuno ($groupId, $senderId): $e');
    }
  }

  @override
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey) async {
    try {
      final db = await _db;
      await db.insert(
        tableSkippedKeys,
        {
          'group_id': skippedKey.groupId,
          'sender_id': skippedKey.senderId,
          'key_id': skippedKey.keyId,
          'counter': skippedKey.counter,
          'message_key': base64Encode(skippedKey.messageKey),
          'expires_at': skippedKey.expiresAt.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan skipped message key: $e');
      rethrow;
    }
  }

  @override
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) async {
    try {
      final db = await _db;
      final rows = await db.query(
        tableSkippedKeys,
        where:
            'group_id = ? AND sender_id = ? AND key_id = ? AND counter = ?',
        whereArgs: [groupId, senderId, keyId, counter],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;

      // Seketika hapus kunci dari DB (Zeroisasi Forward Secrecy)
      await db.delete(
        tableSkippedKeys,
        where:
            'group_id = ? AND sender_id = ? AND key_id = ? AND counter = ?',
        whereArgs: [groupId, senderId, keyId, counter],
      );

      final expiresAt = DateTime.parse(row['expires_at'] as String);
      if (expiresAt.isBefore(DateTime.now())) {
        return null;
      }

      return SkippedMessageKey(
        groupId: row['group_id'] as String,
        senderId: row['sender_id'] as String,
        keyId: row['key_id'] as int,
        counter: row['counter'] as int,
        messageKey: base64Decode(row['message_key'] as String),
        expiresAt: expiresAt,
      );
    } catch (e) {
      _logger.w('Gagal mengambil skipped key: $e');
      return null;
    }
  }

  @override
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      final count = Sqflite.firstIntValue(await db.rawQuery(
        'SELECT COUNT(*) FROM $tableSkippedKeys WHERE group_id = ? AND sender_id = ? AND key_id = ?',
        [groupId, senderId, keyId],
      ));
      return count ?? 0;
    } catch (e) {
      return 0;
    }
  }

  @override
  Future<void> purgeExpiredSkippedKeys([DateTime? now]) async {
    try {
      final db = await _db;
      final threshold = (now ?? DateTime.now()).toIso8601String();
      await db.delete(
        tableSkippedKeys,
        where: 'expires_at < ?',
        whereArgs: [threshold],
      );
    } catch (e) {
      _logger.w('Gagal membersihkan skipped keys kedaluwarsa: $e');
    }
  }

  Future<void> _ensureProcessedControlsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableProcessedControls (
        message_id TEXT PRIMARY KEY,
        recorded_at TEXT NOT NULL
      )
    ''');
  }

  @override
  Future<Set<String>> getTerminalControlMessageIds() async {
    try {
      final db = await _db;
      await _ensureProcessedControlsTable(db);
      final rows = await db.query(
        tableProcessedControls,
        columns: ['message_id'],
        orderBy: 'recorded_at DESC',
        limit: _maxProcessedControls,
      );
      return rows
          .map((r) => r['message_id'] as String?)
          .whereType<String>()
          .toSet();
    } catch (e) {
      _logger.w('Gagal membaca processed controls: $e');
      return <String>{};
    }
  }

  @override
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds) async {
    final ids = messageIds.where((id) => id.isNotEmpty).toSet().toList();
    if (ids.isEmpty) return;
    try {
      final db = await _db;
      await _ensureProcessedControlsTable(db);
      final now = DateTime.now().toUtc().toIso8601String();
      final batch = db.batch();
      for (final id in ids) {
        batch.insert(
          tableProcessedControls,
          {
            'message_id': id,
            'recorded_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);

      final count = Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM $tableProcessedControls'),
          ) ??
          0;
      if (count > _maxProcessedControls) {
        await db.rawDelete(
          '''
          DELETE FROM $tableProcessedControls
          WHERE message_id NOT IN (
            SELECT message_id FROM $tableProcessedControls
            ORDER BY recorded_at DESC
            LIMIT ?
          )
          ''',
          [_retainedProcessedControls],
        );
      }
    } catch (e) {
      _logger.w('Gagal menandai processed controls: $e');
    }
  }

  @override
  Future<void> clearAll() async {
    try {
      final db = await _db;
      await db.delete(tableOurKeys);
      await db.delete(tableSenderStates);
      await db.delete(tableSkippedKeys);
      await db.delete(tableMembershipTracker);
      try {
        await db.delete(tableSkdmDistributed);
      } catch (_) {}
      try {
        await _ensureProcessedControlsTable(db);
        await db.delete(tableProcessedControls);
      } catch (_) {}
    } catch (e) {
      _logger.e('Gagal clear all sender keys: $e');
    }
  }
}
