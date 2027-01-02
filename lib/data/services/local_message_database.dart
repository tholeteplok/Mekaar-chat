import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';
import '../models/chat_draft_model.dart';
import '../../core/utils/e2ee_sentinel_presenter.dart';
import '../../features/chat/utils/message_search_helper.dart';
import '../models/message_model.dart';
import '../models/call_model.dart';
import 'database_key_service.dart';
import 'system_control_payload_guard.dart';

/// Hasil deteksi riwayat kotor pra-cutoff (C27 / R10).
enum DirtyHistoryDetection { clean, dirty, unknown }

/// Database lokal SQLite terenkripsi (SQLCipher AES-256) untuk persistensi pesan yang sudah didekripsi.
///
/// Menyediakan akses offline 0ms ke riwayat obrolan, mengeliminasi kebutuhan
/// untuk mendekripsi ulang setiap pesan dari cloud server saat aplikasi dibuka kembali,
/// dan mencegah kebocoran forensik fisik (at-rest) jika perangkat di-root atau di-ekstrak via ADB.
class LocalMessageDatabase {
  LocalMessageDatabase._();

  /// Penanda internal: metadata cutoff belum diketahui -> permukaan
  /// pra-cutoff wajib fail-closed (C29 / R10).
  static final DateTime _unknownCutoff = DateTime.utc(9999);
  static final LocalMessageDatabase instance = LocalMessageDatabase._();

  static final Logger _logger = Logger();
  static const String _tableName = 'local_messages';
  static const String _roomsCacheTableName = 'local_rooms_cache';
  static const String _callsTableName = 'local_calls';
  static const String _draftsTableName = 'chat_drafts';
  static const String _masterDbFileName = 'mekaar_local_messages.db';
  static const String _ftsTableName = 'local_messages_fts';
  static const String _ftsMapTableName = 'local_messages_fts_map';
  static const String _searchMetaTableName = 'search_index_meta';
  static const String _groupSenderKeysTableName = 'group_sender_keys';
  static const String _groupSenderStatesTableName = 'group_sender_states';
  static const String _groupSkippedKeysTableName = 'group_skipped_keys';
  static const String _groupSkdmQuarantineTableName = 'group_skdm_quarantine';
  static const String _groupPendingKeyRequestsTableName =
      'group_pending_key_requests';
  static const String _roomFilterMetaTableName = 'room_filter_metadata';
  static const String _pendingV2ControlTableName = 'pending_v2_control_events';
  static const int _dbVersion = 15;
  static const int _sqlInChunkSize = 500;
  bool _ftsAvailable = true;

  /// Status apakah SQLite FTS5 aktif & tersedia di engine lokal
  bool get isFtsAvailable => _ftsAvailable;

  Database? _db;
  Completer<Database>? _dbInitCompleter;
  final Map<String, DateTime> _localLastReadMemory = <String, DateTime>{};
  final Map<String, ({bool isKnown, DateTime? historyClearedAt})>
      _roomFilterMetaMemory = {};
  int _roomsCacheGeneration = 0;
  final Map<String, int> _deletedRoomGenerations = <String, int>{};

  /// Generasi monotonik cache room saat ini (dipakai untuk menolak snapshot basi — T2b).
  int get currentRoomsCacheGeneration => _roomsCacheGeneration;

  /// Menghapus permanen baris payload kontrol internal (SKDM / SK Request) lama
  /// yang terlanjur tersimpan plaintext di database lokal beserta indeks FTS-nya (A5).
  ///
  /// Idempoten dan tidak menyentuh pesan `MessageType.system` yang sah.
  Future<int> purgeLegacyControlMessages() async {
    try {
      final db = await database;
      return await purgeLegacyControlMessagesOnDb(
        db,
        ftsAvailable: _ftsAvailable,
      );
    } catch (e) {
      _logger.w('Gagal membersihkan payload kontrol legacy di DB lokal: $e');
      return 0;
    }
  }

  @visibleForTesting
  Future<int> purgeLegacyControlMessagesOnDb(
    Database db, {
    bool ftsAvailable = false,
  }) async {
    final candidates = await db.query(
      _tableName,
      columns: ['id', 'msg_type', 'content', 'is_control_event'],
      where: "is_control_event = 1 OR msg_type = 'system'",
    );
    if (candidates.isEmpty) return 0;

    final idsToDelete = <String>[];
    for (final row in candidates) {
      final id = row['id'] as String?;
      if (id == null || id.isEmpty) continue;
      final msgType = (row['msg_type'] as String?) ?? '';
      final content = (row['content'] as String?) ?? '';
      final isControlEvent = (row['is_control_event'] as int? ?? 0) == 1;
      if (SystemControlPayloadGuard.isSystemControlRaw(
        msgType: msgType,
        content: content,
        isControlEvent: isControlEvent,
      )) {
        idsToDelete.add(id);
      }
    }
    if (idsToDelete.isEmpty) return 0;

    final prevFts = _ftsAvailable;
    _ftsAvailable = ftsAvailable;
    try {
      await db.transaction((txn) async {
        await _deleteFtsByMessageIds(txn, idsToDelete);
        for (int i = 0; i < idsToDelete.length; i += _sqlInChunkSize) {
          final chunk = idsToDelete.sublist(
            i,
            (i + _sqlInChunkSize > idsToDelete.length)
                ? idsToDelete.length
                : i + _sqlInChunkSize,
          );
          final placeholders = List.filled(chunk.length, '?').join(',');
          await txn.rawDelete(
            'DELETE FROM $_tableName WHERE id IN ($placeholders)',
            chunk,
          );
        }
      });
    } finally {
      _ftsAvailable = prevFts;
    }
    return idsToDelete.length;
  }

  /// Menyuntikkan instance database (mis. in-memory `sqflite_common_ffi`) untuk pengujian DAO.
  @visibleForTesting
  void setDatabaseForTest(Database? db, {bool ftsAvailable = false}) {
    _db = db;
    _dbInitCompleter = null;
    _ftsAvailable = ftsAvailable;
    _roomsCacheGeneration = 0;
    _deletedRoomGenerations.clear();
  }

  /// Status mode decoy selalu false (slot duress/decoy DB telah dihapus pada Fase 3).
  bool get isDecoy => false;

  /// No-op untuk kompatibilitas pemanggil lama; selalu menggunakan database pesan utama.
  Future<void> switchMode({required bool isDecoy}) async {}

  /// Memusnahkan file database pesan decoy lama (`mekaar_decoy.db` + WAL/SHM) dari disk.
  Future<void> destroyLegacyDecoyMessageDb() async {
    try {
      final dbPath = await getDatabasesPath();
      for (final suffix in const ['', '-wal', '-shm']) {
        final file = File('$dbPath/mekaar_decoy.db$suffix');
        if (await file.exists()) {
          await file.delete();
        }
      }
    } catch (e) {
      _logger.w('Gagal memusnahkan DB pesan decoy legacy: $e');
    }
  }

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) return _db!;

    if (_dbInitCompleter != null) {
      return _dbInitCompleter!.future;
    }

    final completer = Completer<Database>();
    _dbInitCompleter = completer;
    try {
      final dbPath = await getDatabasesPath();
      final path = '$dbPath/$_masterDbFileName';
      final key = await DatabaseKeyService.instance.getMessageDatabaseKey();

      // Cek dan migrasikan jika file lokal masih berupa database SQLite plaintext legacy
      await _checkAndMigrateLegacyPlaintextDb(path, key);

      _db = await openDatabase(
        path,
        password: key,
        version: _dbVersion,
        onOpen: (db) async {
          try {
            await db.rawQuery('PRAGMA secure_delete = ON');
          } catch (e) {
            _logger.w('Gagal mengaktifkan PRAGMA secure_delete: $e');
          }
          await _checkFtsAvailability(db);
        },
        onCreate: (db, version) async {
          await _onCreate(db, version);
          await _createRoomsCacheTable(db);
          await _createDraftsTable(db);
          await _setupFtsAndSearchMetaTable(db);
          await _createFtsMapTable(db);
          await _createCallsTable(db);
          await _createGroupSenderKeyTables(db);
          await _ensurePendingV2ControlEventsTable(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) {
            await _createRoomsCacheTable(db);
          }
          if (oldVersion < 3) {
            await _createDraftsTable(db);
          }
          if (oldVersion < 4) {
            await _setupFtsAndSearchMetaTable(db);
            _triggerBackgroundFtsBackfill(db);
          }
          if (oldVersion < 5) {
            await _createCallsTable(db);
            try {
              await db.execute(
                'ALTER TABLE $_roomsCacheTableName ADD COLUMN scheduled_wipe_mode TEXT DEFAULT \'off\'',
              );
            } catch (_) {}
            try {
              await db.execute(
                'ALTER TABLE $_roomsCacheTableName ADD COLUMN scheduled_wipe_time TEXT',
              );
            } catch (_) {}
            try {
              await db.execute(
                'ALTER TABLE $_roomsCacheTableName ADD COLUMN scheduled_wipe_target_at TEXT',
              );
            } catch (_) {}
          }
          if (oldVersion < 6) {
            await _createGroupSenderKeyTables(db);
          }
          if (oldVersion < 7) {
            await _createFtsMapTable(db);
            if (_ftsAvailable) {
              try {
                await db.execute('''
                  INSERT OR REPLACE INTO $_ftsMapTableName (msg_id, room_id, fts_rowid)
                  SELECT msg_id, room_id, rowid FROM $_ftsTableName
                ''');
              } catch (_) {}
            }
          }
          if (oldVersion < 8) {
            try {
              await db.execute(
                'ALTER TABLE $_tableName ADD COLUMN is_forwarded INTEGER NOT NULL DEFAULT 0',
              );
            } catch (_) {}
          }
          if (oldVersion < 9) {
            try {
              await db.execute(
                'ALTER TABLE $_roomsCacheTableName ADD COLUMN local_last_read_at TEXT',
              );
            } catch (_) {}
          }
          if (oldVersion < 10) {
            try {
              await db.execute(
                'ALTER TABLE $_tableName ADD COLUMN encryption_version INTEGER NOT NULL DEFAULT 0',
              );
            } catch (_) {}
            try {
              await db.execute(
                'ALTER TABLE $_tableName ADD COLUMN is_control_event INTEGER NOT NULL DEFAULT 0',
              );
            } catch (_) {}
            try {
              await db.execute('''
                CREATE INDEX IF NOT EXISTS idx_local_messages_reply_to_id
                ON $_tableName (room_id, reply_to_id)
                WHERE reply_to_id IS NOT NULL
              ''');
            } catch (_) {}
          }
          if (oldVersion < 11) {
            await _createGroupSkdmQuarantineTable(db);
          }
          if (oldVersion < 12) {
            await _ensurePendingV2ControlEventsTable(db);
          }
          if (oldVersion < 13) {
            await migrateToLedgerV13(db);
          }
          if (oldVersion < 14) {
            await _createGroupPendingKeyRequestsTable(db);
          }
          if (oldVersion < 15) {
            await ensureLedgerEpochColumnV15(db);
          }
        },
      );

      _dbInitCompleter!.complete(_db!);
      return _db!;
    } catch (e, st) {
      if (e is MissingPluginException ||
          e.toString().contains('MissingPluginException')) {
        _logger.d(
          'LocalMessageDatabase SQLCipher tidak aktif di lingkungan headless/test: $e',
        );
      } else {
        _logger.e(
          'Gagal menginisialisasi LocalMessageDatabase SQLCipher: $e',
          error: e,
          stackTrace: st,
        );
      }
      // T-8 (#2): Hindari unhandled async error di zone bila tidak ada waiter lain.
      _dbInitCompleter?.future.ignore();
      _dbInitCompleter?.completeError(e, st);
      rethrow;
    } finally {
      _dbInitCompleter = null;
    }
  }

  /// Memeriksa ketersediaan modul virtual table FTS5
  Future<void> _checkFtsAvailability(Database db) async {
    try {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='$_ftsTableName'",
      );
      _ftsAvailable = rows.isNotEmpty;
    } catch (_) {
      _ftsAvailable = false;
    }
  }

  /// Membuat tabel virtual FTS5 mandiri dan tabel metadata pencarian
  Future<void> _setupFtsAndSearchMetaTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_searchMetaTableName (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');

    try {
      await db.execute('''
        CREATE VIRTUAL TABLE IF NOT EXISTS $_ftsTableName USING fts5(
          body,
          msg_id UNINDEXED,
          room_id UNINDEXED,
          tokenize = 'unicode61 remove_diacritics 2'
        )
      ''');
      _ftsAvailable = true;
    } catch (e) {
      _logger.w(
        'SQLite FTS5 tidak didukung pada engine ini: $e. Fallback ke LIKE query.',
      );
      _ftsAvailable = false;
    }
  }

  Future<void> _createFtsMapTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_ftsMapTableName (
        msg_id TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        fts_rowid INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_fts_map_room
      ON $_ftsMapTableName (room_id)
    ''');
  }

  Future<void> _deleteFtsByMessageIds(
    Transaction txn,
    List<String> msgIds,
  ) async {
    if (!_ftsAvailable || msgIds.isEmpty) return;
    for (int i = 0; i < msgIds.length; i += _sqlInChunkSize) {
      final chunk = msgIds.sublist(
        i,
        (i + _sqlInChunkSize > msgIds.length)
            ? msgIds.length
            : i + _sqlInChunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final mapRows = await txn.rawQuery(
        'SELECT fts_rowid FROM $_ftsMapTableName WHERE msg_id IN ($placeholders)',
        chunk,
      );
      if (mapRows.isNotEmpty) {
        final rowIds = mapRows
            .map((r) => r['fts_rowid'])
            .whereType<int>()
            .toList();
        if (rowIds.isNotEmpty) {
          final rowIdPlaceholders = List.filled(rowIds.length, '?').join(',');
          await txn.rawDelete(
            'DELETE FROM $_ftsTableName WHERE rowid IN ($rowIdPlaceholders)',
            rowIds,
          );
        }
        await txn.rawDelete(
          'DELETE FROM $_ftsMapTableName WHERE msg_id IN ($placeholders)',
          chunk,
        );
      }
    }
  }

  Future<void> _deleteFtsByRoomId(Transaction txn, String roomId) async {
    if (!_ftsAvailable) return;
    final mapRows = await txn.query(
      _ftsMapTableName,
      columns: ['fts_rowid'],
      where: 'room_id = ?',
      whereArgs: [roomId],
    );
    if (mapRows.isEmpty) return;
    final rowIds = mapRows.map((r) => r['fts_rowid']).whereType<int>().toList();
    for (int i = 0; i < rowIds.length; i += _sqlInChunkSize) {
      final chunk = rowIds.sublist(
        i,
        (i + _sqlInChunkSize > rowIds.length)
            ? rowIds.length
            : i + _sqlInChunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      await txn.rawDelete(
        'DELETE FROM $_ftsTableName WHERE rowid IN ($placeholders)',
        chunk,
      );
    }
    await txn.delete(
      _ftsMapTableName,
      where: 'room_id = ?',
      whereArgs: [roomId],
    );
  }

  /// Menjalankan backfill FTS di latar belakang tanpa memblokir thread UI atau proses migrasi DB
  void _triggerBackgroundFtsBackfill(Database db) {
    if (!_ftsAvailable) return;
    unawaited(() async {
      try {
        final metaRows = await db.query(
          _searchMetaTableName,
          where: 'key = ?',
          whereArgs: ['fts_backfill_complete'],
          limit: 1,
        );
        if (metaRows.isNotEmpty && metaRows.first['value'] == '1') {
          return;
        }

        final rows = await db.query(
          _tableName,
          where:
              'is_deleted = 0 AND is_silent_deleted = 0 AND is_view_once = 0',
        );

        final batch = db.batch();
        int batchCount = 0;
        for (final row in rows) {
          final msg = _mapToMessage(row);
          final text = msg.searchableText;
          if (text != null && text.trim().isNotEmpty) {
            batch.delete(
              _ftsTableName,
              where: 'msg_id = ?',
              whereArgs: [msg.id],
            );
            batch.insert(_ftsTableName, {
              'body': text,
              'msg_id': msg.id,
              'room_id': msg.roomId,
            });
            batchCount++;
          }
        }

        if (batchCount > 0) {
          await batch.commit(noResult: true);
        }

        await db.insert(_searchMetaTableName, {
          'key': 'fts_backfill_complete',
          'value': '1',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        _logger.i('✅ FTS backfill selesai: $batchCount pesan terindeks.');
      } catch (e) {
        _logger.w('Gagal melakukan background FTS backfill: $e');
      }
    }());
  }

  /// Mengembalikan daftar kamar decoy alami untuk mode tamu / duress
  Future<List<Map<String, dynamic>>> getDecoyRooms() async {
    Message? lastMsg;
    if (_db != null && _db!.isOpen) {
      try {
        lastMsg = await getLastActiveMessageForRoom('room_welcome_mekaar');
      } catch (_) {}
    }
    final createdAt = lastMsg?.createdAt ?? DateTime.now();
    final content =
        lastMsg?.content ??
        'Selamat datang di Mekaar Chat! Pesan dan privasi Anda terlindungi dengan enkripsi end-to-end terstandar.';
    return [
      {
        'id': 'room_welcome_mekaar',
        'room_id': 'room_welcome_mekaar',
        'roomType': 'direct',
        'room_type': 'direct',
        'name': 'Mekaar Official',
        'chat_name': 'Mekaar Official',
        'avatar': 'M',
        'avatarUrl': null,
        'avatar_url': null,
        'otherUserId': 'mekaar_official',
        'other_user_id': 'mekaar_official',
        'isGuardian': false,
        'is_guardian': false,
        'isGroup': false,
        'is_group': false,
        'isMuted': false,
        'is_muted': false,
        'isArchived': false,
        'is_archived': false,
        'unreadCount': 0,
        'unread_count': 0,
        'memberCount': 2,
        'member_count': 2,
        'timestamp': createdAt,
        'lastMessage': content,
        'last_message': content,
      },
    ];
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE $_tableName (
        id TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        content TEXT NOT NULL,
        media_url TEXT,
        msg_type TEXT NOT NULL,
        is_view_once INTEGER NOT NULL DEFAULT 0,
        is_opened INTEGER NOT NULL DEFAULT 0,
        opened_at TEXT,
        reply_to_id TEXT,
        is_deleted INTEGER NOT NULL DEFAULT 0,
        is_silent_deleted INTEGER NOT NULL DEFAULT 0,
        auto_delete_at TEXT,
        edited_at TEXT,
        reactions TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        is_encrypted INTEGER NOT NULL DEFAULT 0,
        encryption_version INTEGER NOT NULL DEFAULT 0,
        is_control_event INTEGER NOT NULL DEFAULT 0,
        is_forwarded INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_local_messages_room_created
      ON $_tableName (room_id, created_at ASC)
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_local_messages_auto_delete
      ON $_tableName (auto_delete_at)
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_local_messages_reply_to_id
      ON $_tableName (room_id, reply_to_id)
      WHERE reply_to_id IS NOT NULL
    ''');
  }

  Future<void> _createRoomsCacheTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_roomsCacheTableName (
        room_id TEXT PRIMARY KEY,
        room_type TEXT NOT NULL,
        chat_name TEXT NOT NULL,
        avatar_url TEXT,
        other_user_id TEXT,
        is_guardian INTEGER NOT NULL DEFAULT 0,
        is_muted INTEGER NOT NULL DEFAULT 0,
        is_archived INTEGER NOT NULL DEFAULT 0,
        unread_count INTEGER NOT NULL DEFAULT 0,
        is_group INTEGER NOT NULL DEFAULT 0,
        member_count INTEGER NOT NULL DEFAULT 0,
        scheduled_wipe_mode TEXT DEFAULT 'off',
        scheduled_wipe_time TEXT,
        scheduled_wipe_target_at TEXT,
        local_last_read_at TEXT,
        raw_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_rooms_cache_updated
      ON $_roomsCacheTableName (updated_at DESC)
    ''');
  }

  Future<void> _createCallsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_callsTableName (
        id TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        caller_id TEXT NOT NULL,
        receiver_id TEXT NOT NULL,
        call_type TEXT NOT NULL,
        status TEXT NOT NULL,
        started_at TEXT,
        ended_at TEXT,
        duration_seconds INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_local_calls_room_created
      ON $_callsTableName (room_id, created_at DESC)
    ''');
  }

  /// Migrasi lokal v12 -> v13 (M4/M5): dijalankan dalam satu transaksi `onUpgrade`.
  /// Menambahkan `ledger_cutover_required` (menandai seluruh kunci lama = 1),
  /// menambahkan `delivery_state` pada ledger (baris lama default `'sent'`),
  /// dan menghapus tabel penanda lama `group_membership_tracker`.
  static Future<void> migrateToLedgerV13(DatabaseExecutor db) async {
    final keyCols = await db.rawQuery(
      'PRAGMA table_info($_groupSenderKeysTableName)',
    );
    if (keyCols.isNotEmpty) {
      final hasCutoverCol = keyCols.any(
        (c) => c['name'] == 'ledger_cutover_required',
      );
      if (!hasCutoverCol) {
        await db.execute(
          'ALTER TABLE $_groupSenderKeysTableName '
          'ADD COLUMN ledger_cutover_required INTEGER NOT NULL DEFAULT 0',
        );
      }
      await db.execute(
        'UPDATE $_groupSenderKeysTableName SET ledger_cutover_required = 1',
      );
    }

    final ledgerCols = await db.rawQuery(
      'PRAGMA table_info(group_skdm_distributed)',
    );
    if (ledgerCols.isEmpty) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS group_skdm_distributed (
          group_id TEXT NOT NULL,
          key_id INTEGER NOT NULL,
          member_id TEXT NOT NULL,
          delivery_state TEXT NOT NULL DEFAULT 'sent'
            CHECK (delivery_state IN ('intent','sent')),
          distributed_at TEXT NOT NULL,
          PRIMARY KEY (group_id, key_id, member_id)
        )
      ''');
    } else {
      final hasStateCol = ledgerCols.any((c) => c['name'] == 'delivery_state');
      if (!hasStateCol) {
        await db.execute(
          'ALTER TABLE group_skdm_distributed '
          "ADD COLUMN delivery_state TEXT NOT NULL DEFAULT 'sent' "
          "CHECK (delivery_state IN ('intent','sent'))",
        );
      }
    }

    await db.execute('DROP TABLE IF EXISTS group_membership_tracker');
  }

  /// Migrasi lokal v14 -> v15 (C14/R5): kolom epoch ledger
  /// `group_skdm_distributed.signing_pub_key`. Baris lama NULL = epoch tidak
  /// terbukti, sehingga `sent` lama tidak menahan redistribusi record pemenang.
  static Future<void> ensureLedgerEpochColumnV15(DatabaseExecutor db) async {
    final ledgerCols =
        await db.rawQuery('PRAGMA table_info(group_skdm_distributed)');
    if (ledgerCols.isEmpty) return;
    final hasEpochCol = ledgerCols.any((c) => c['name'] == 'signing_pub_key');
    if (!hasEpochCol) {
      await db.execute(
        'ALTER TABLE group_skdm_distributed ADD COLUMN signing_pub_key TEXT',
      );
    }
  }

  Future<void> _createGroupSenderKeyTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_groupSenderKeysTableName (
        group_id TEXT PRIMARY KEY,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_seed TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        ledger_cutover_required INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_groupSenderStatesTableName (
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
      CREATE TABLE IF NOT EXISTS $_groupSkippedKeysTableName (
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
      CREATE TABLE IF NOT EXISTS group_skdm_distributed (
        group_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        member_id TEXT NOT NULL,
        delivery_state TEXT NOT NULL DEFAULT 'sent'
          CHECK (delivery_state IN ('intent','sent')),
        signing_pub_key TEXT,
        distributed_at TEXT NOT NULL,
        PRIMARY KEY (group_id, key_id, member_id)
      )
    ''');

    await _createGroupSkdmQuarantineTable(db);
    await _createGroupPendingKeyRequestsTable(db);
  }

  Future<void> _createGroupPendingKeyRequestsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_groupPendingKeyRequestsTableName (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        first_seen_at TEXT NOT NULL,
        last_requested_at TEXT,
        next_retry_at TEXT NOT NULL,
        attempt_count INTEGER NOT NULL DEFAULT 0,
        last_status TEXT NOT NULL DEFAULT 'pending',
        PRIMARY KEY (group_id, sender_id, key_id)
      )
    ''');
  }

  Future<void> _createGroupSkdmQuarantineTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_groupSkdmQuarantineTableName (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        identity_ed25519_fp TEXT NOT NULL,
        chain_key TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        received_at TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id, identity_ed25519_fp)
      )
    ''');
  }

  Future<void> _createDraftsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_draftsTableName (
        room_id TEXT PRIMARY KEY,
        content TEXT NOT NULL,
        reply_to_id TEXT,
        updated_at INTEGER NOT NULL
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_chat_drafts_updated
      ON $_draftsTableName (updated_at DESC)
    ''');
  }

  /// Menyiapkan map room agar aman diserialisasi ke JSON (mengonversi DateTime & Message).
  @visibleForTesting
  static Map<String, dynamic> serializeRoomForCache(Map<String, dynamic> room) {
    final serializableMap = Map<String, dynamic>.from(room);
    final lastMsg = serializableMap['lastMessage'];
    if (lastMsg is Message) {
      serializableMap['lastMessage'] = lastMsg.toJson();
    }
    for (final key in serializableMap.keys.toList()) {
      final value = serializableMap[key];
      if (value is DateTime) {
        serializableMap[key] = value.toUtc().toIso8601String();
      }
    }
    return serializableMap;
  }

  /// Merekonstruksi field DateTime & Message dari JSON cache lokal.
  @visibleForTesting
  static Map<String, dynamic> deserializeRoomFromCache(
    Map<String, dynamic> decoded,
  ) {
    final result = Map<String, dynamic>.from(decoded);
    if (result['lastMessage'] != null && result['lastMessage'] is Map) {
      try {
        result['lastMessage'] = Message.fromJson(
          (result['lastMessage'] as Map).cast<String, dynamic>(),
        );
      } catch (_) {}
    }
    final rawTs = result['timestamp'];
    if (rawTs is String) {
      result['timestamp'] = DateTime.tryParse(rawTs)?.toLocal();
    }
    for (final utcKey in const ['otherLastReadAt', 'lastReadAt']) {
      final rawVal = result[utcKey];
      if (rawVal is String) {
        result[utcKey] = DateTime.tryParse(rawVal)?.toUtc();
      }
    }
    return result;
  }

  /// Menghapus satu baris cache room secara seketika dan mencatat tombstone generasi
  /// agar snapshot basi yang fetch-nya dimulai sebelum penghapusan tidak menghidupkannya lagi.
  Future<void> deleteCachedRoom(String roomId) async {
    if (roomId.isEmpty) return;
    _roomsCacheGeneration++;
    _deletedRoomGenerations[roomId] = _roomsCacheGeneration;
    try {
      final db = await database;
      await db.delete(
        _roomsCacheTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.w('Gagal menghapus cache room ($roomId): $e');
    }
  }

  /// Menyimpan snapshot otoritatif penuh daftar chat rooms ke cache SQLCipher lokal.
  ///
  /// - **T1 (Prune):** Menghapus baris `local_rooms_cache` yang tidak ada di snapshot
  ///   dalam transaksi yang sama (termasuk saat snapshot kosong `[]`).
  /// - **T2b (Anti-Resurrection):** Snapshot dengan [snapshotGeneration] lebih lama
  ///   dari tombstone `deleteCachedRoom(roomId)` tidak akan menghidupkan kembali room tersebut.
  /// Mengembalikan daftar `room_id` bilateral (`normal`/`guardian`/`direct`) yang
  /// di-prune dari cache karena tidak lagi ada di snapshot otoritatif server.
  /// Room `group` dan `self_device` tidak pernah dimasukkan ke daftar hasil ini.
  Future<List<String>> saveRoomsCache(
    List<Map<String, dynamic>> rooms, {
    int? snapshotGeneration,
  }) async {
    final prunedBilateralRoomIds = <String>[];
    try {
      final db = await database;
      final effectiveGeneration = snapshotGeneration ?? _roomsCacheGeneration;
      await db.transaction((txn) async {
        // Pertahankan metadata pembersihan terjadwal lokal jika payload inbox tidak menyertakannya
        final existingWipes = <String, Map<String, Object?>>{};
        try {
          final existingRows = await txn.query(
            _roomsCacheTableName,
            columns: [
              'room_id',
              'room_type',
              'is_group',
              'scheduled_wipe_mode',
              'scheduled_wipe_time',
              'scheduled_wipe_target_at',
              'local_last_read_at',
            ],
          );
          for (final row in existingRows) {
            final id = row['room_id'] as String?;
            if (id != null) existingWipes[id] = row;
          }
        } catch (_) {}

        final keptIds = <String>{};
        final batch = txn.batch();
        final now = DateTime.now().toUtc().toIso8601String();

        for (final r in rooms) {
          final roomId = r['id'] as String? ?? r['room_id'] as String?;
          if (roomId == null || roomId.isEmpty) continue;

          final deletedGen = _deletedRoomGenerations[roomId];
          if (deletedGen != null) {
            if (effectiveGeneration < deletedGen) {
              // T2b: Snapshot dimulai sebelum penghapusan lokal — jangan hidupkan kembali.
              continue;
            }
            // Room benar-benar kembali pada snapshot yang fetch-nya dimulai sesudah penghapusan.
            _deletedRoomGenerations.remove(roomId);
          }

          keptIds.add(roomId);

          final serializableMap = serializeRoomForCache(r);
          final rawJson = jsonEncode(serializableMap);
          final rawTs = r['timestamp'];
          final String timestampStr;
          if (rawTs is DateTime) {
            timestampStr = rawTs.toUtc().toIso8601String();
          } else if (rawTs is String && rawTs.isNotEmpty) {
            timestampStr =
                DateTime.tryParse(rawTs)?.toUtc().toIso8601String() ?? rawTs;
          } else {
            timestampStr = rawTs?.toString() ?? now;
          }
          final existingWipe = existingWipes[roomId];
          final wipeMode = r.containsKey('scheduled_wipe_mode')
              ? (r['scheduled_wipe_mode'] as String? ?? 'off')
              : (existingWipe?['scheduled_wipe_mode'] as String? ?? 'off');
          final wipeTime = r.containsKey('scheduled_wipe_time')
              ? r['scheduled_wipe_time'] as String?
              : existingWipe?['scheduled_wipe_time'] as String?;
          final wipeTarget = r.containsKey('scheduled_wipe_target_at')
              ? r['scheduled_wipe_target_at'] as String?
              : existingWipe?['scheduled_wipe_target_at'] as String?;

          batch.insert(_roomsCacheTableName, {
            'room_id': roomId,
            'room_type':
                r['roomType'] as String? ??
                r['room_type'] as String? ??
                'direct',
            'chat_name':
                r['name'] as String? ?? r['chat_name'] as String? ?? '',
            'avatar_url':
                r['avatarUrl'] as String? ?? r['avatar_url'] as String?,
            'other_user_id':
                r['otherUserId'] as String? ?? r['other_user_id'] as String?,
            'is_guardian': (r['isGuardian'] == true || r['is_guardian'] == true)
                ? 1
                : 0,
            'is_muted': (r['isMuted'] == true || r['is_muted'] == true) ? 1 : 0,
            'is_archived': (r['isArchived'] == true || r['is_archived'] == true)
                ? 1
                : 0,
            'unread_count':
                r['unreadCount'] as int? ?? r['unread_count'] as int? ?? 0,
            'is_group': (r['isGroup'] == true || r['is_group'] == true) ? 1 : 0,
            'member_count':
                r['memberCount'] as int? ?? r['member_count'] as int? ?? 0,
            'scheduled_wipe_mode': wipeMode,
            'scheduled_wipe_time': wipeTime,
            'scheduled_wipe_target_at': wipeTarget,
            'local_last_read_at':
                (existingWipe?['local_last_read_at'] as String?) ??
                    _localLastReadMemory[roomId]?.toUtc().toIso8601String(),
            'raw_json': rawJson,
            'updated_at': timestampStr,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }

        if (keptIds.isNotEmpty) {
          await batch.commit(noResult: true);
        }

        final idsToPrune = existingWipes.keys
            .where((id) => !keptIds.contains(id))
            .toList();
        if (idsToPrune.isNotEmpty) {
          for (final id in idsToPrune) {
            final row = existingWipes[id];
            final rawRoomType = (row?['room_type'] as String? ?? '')
                .toLowerCase();
            final isGroupInt = (row?['is_group'] as int?) ?? 0;
            if (isGroupInt == 0 &&
                rawRoomType != 'group' &&
                rawRoomType != 'self_device') {
              prunedBilateralRoomIds.add(id);
            }
          }
          for (int i = 0; i < idsToPrune.length; i += _sqlInChunkSize) {
            final chunk = idsToPrune.sublist(
              i,
              (i + _sqlInChunkSize > idsToPrune.length)
                  ? idsToPrune.length
                  : i + _sqlInChunkSize,
            );
            final placeholders = List.filled(chunk.length, '?').join(',');
            await txn.rawDelete(
              'DELETE FROM $_roomsCacheTableName WHERE room_id IN ($placeholders)',
              chunk,
            );
          }
        }
      });
      return prunedBilateralRoomIds;
    } catch (e) {
      _logger.w('Gagal menyimpan local rooms cache: $e');
      return const [];
    }
  }

  /// Menyimpan penanda baca lokal room (digunakan agar badge unread milik
  /// pengguna sendiri tetap bersih saat Bukti Baca dimatikan - P1-2).
  Future<void> saveRoomLocalLastReadAt(
    String roomId,
    DateTime readAtUtc,
  ) async {
    final targetUtc = readAtUtc.toUtc();
    final memExisting = _localLastReadMemory[roomId];
    if (memExisting == null || targetUtc.isAfter(memExisting)) {
      _localLastReadMemory[roomId] = targetUtc;
    }
    try {
      final db = await database;
      final existing = await getRoomLocalLastReadAt(roomId);
      if (existing != null && !targetUtc.isAfter(existing.toUtc())) {
        return;
      }
      await db.update(
        _roomsCacheTableName,
        {'local_last_read_at': targetUtc.toIso8601String()},
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.d('Gagal menyimpan local_last_read_at ($roomId): $e');
    }
  }

  /// Mengambil penanda baca lokal room bila tersimpan di SQLCipher cache (P1-2).
  Future<DateTime?> getRoomLocalLastReadAt(String roomId) async {
    final memExisting = _localLastReadMemory[roomId];
    try {
      final db = await database;
      final rows = await db.query(
        _roomsCacheTableName,
        columns: ['local_last_read_at'],
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (rows.isEmpty) return memExisting;
      final raw = rows.first['local_last_read_at'] as String?;
      final dbTs = (raw == null || raw.isEmpty)
          ? null
          : DateTime.tryParse(raw)?.toUtc();
      if (dbTs == null) return memExisting;
      if (memExisting == null) return dbTs;
      return memExisting.isAfter(dbTs) ? memExisting : dbTs;
    } catch (_) {
      return memExisting;
    }
  }

  /// Mengambil snapshot daftar chat rooms dari SQLite lokal secara instan (0-5 ms, zero network)
  Future<List<Map<String, dynamic>>> getCachedRooms() async {
    try {
      final db = await database;
      final rows = await db.query(
        _roomsCacheTableName,
        orderBy: _instantOrderBy('updated_at', descending: true),
      );

      final List<Map<String, dynamic>> result = [];
      for (final row in rows) {
        final rawJsonStr = row['raw_json'] as String?;
        if (rawJsonStr == null || rawJsonStr.isEmpty) continue;

        final decoded = jsonDecode(rawJsonStr) as Map<String, dynamic>;
        final roomMap = deserializeRoomFromCache(decoded);
        final rid = roomMap['id'] as String?;
        if (rid != null && rid.isNotEmpty) {
          final meta = await getRoomHistoryClearedMeta(rid);
          final cutoff = meta.historyClearedAt;
          final ts = roomMap['timestamp'];
          if (!meta.isKnown ||
              (cutoff != null &&
              ts is DateTime &&
                  !ts.toUtc().isAfter(cutoff.toUtc())) ||
              (cutoff != null && ts == null)) {
            roomMap['lastMessage'] = '';
            roomMap['last_message'] = '';
            roomMap['unreadCount'] = 0;
            roomMap['unread_count'] = 0;
            roomMap['timestamp'] = null;
            roomMap['lastMessageIsCall'] = false;
            roomMap.remove('lastMessageSenderId');
          }
        }
        result.add(roomMap);
      }
      return result;
    } catch (e) {
      _logger.w('Gagal memuat local rooms cache: $e');
      return [];
    }
  }

  /// Update snapshot pesan terakhir dan unread count suatu room di local rooms cache
  Future<void> updateRoomCacheLastMessage({
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    int? unreadCount,
    String? lastMessageSenderId,
    bool? lastMessageIsSending,
  }) async {
    try {
      final db = await database;
      final existing = await db.query(
        _roomsCacheTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (existing.isEmpty) return;

      final row = existing.first;
      final rawJsonStr = row['raw_json'] as String?;
      Map<String, dynamic> decoded = {};
      if (rawJsonStr != null && rawJsonStr.isNotEmpty) {
        try {
          decoded = jsonDecode(rawJsonStr) as Map<String, dynamic>;
        } catch (_) {}
      }

      final utcIso = timestamp.toUtc().toIso8601String();
      decoded['lastMessage'] = previewText;
      decoded['timestamp'] = utcIso;
      if (unreadCount != null) {
        decoded['unreadCount'] = unreadCount;
      }
      if (lastMessageSenderId != null) {
        decoded['lastMessageSenderId'] = lastMessageSenderId;
      }
      if (lastMessageIsSending != null) {
        decoded['lastMessageIsSending'] = lastMessageIsSending;
      }
      decoded['lastMessageIsCall'] = false;
      decoded.remove('lastMessageCallDirection');
      decoded.remove('lastMessageCallIsVideo');

      final updates = <String, dynamic>{
        'raw_json': jsonEncode(decoded),
        'updated_at': utcIso,
      };
      if (unreadCount != null) {
        updates['unread_count'] = unreadCount;
      }

      await db.update(
        _roomsCacheTableName,
        updates,
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      if (e is! MissingPluginException &&
          !e.toString().contains('MissingPluginException')) {
        _logger.w('Gagal memperbarui room cache last message: $e');
      }
    }
  }

  /// Mengambil semua ID pesan lokal beserta `created_at` (UTC) untuk suatu [roomId]
  /// secara ketat sebelum penanda reset server/pengosongan lokal berjalan.
  Future<List<({String id, DateTime createdAt})>> getMessageRefsForRoom(
    String roomId,
  ) async {
    final db = await database;
    final rows = await db.query(
      _tableName,
      columns: ['id', 'created_at'],
      where: 'room_id = ?',
      whereArgs: [roomId],
    );
    final refs = <({String id, DateTime createdAt})>[];
    for (final r in rows) {
      final id = (r['id'] ?? '').toString();
      if (id.isEmpty) {
        throw StateError('Baris pesan lokal pada $roomId tidak memiliki id.');
      }
      final rawTs = (r['created_at'] ?? '').toString();
      final parsed = DateTime.tryParse(rawTs)?.toUtc();
      if (parsed == null) {
        throw StateError(
          'Timestamp pesan lokal $id pada $roomId tidak valid: $rawTs',
        );
      }
      refs.add((id: id, createdAt: parsed));
    }
    return refs;
  }

  /// Mengambil semua ID pesan lokal untuk suatu [roomId] (mis. pembersihan penanda view-once).
  Future<List<String>> getMessageIdsForRoom(String roomId) async {
    try {
      final db = await database;
      final rows = await db.query(
        _tableName,
        columns: ['id'],
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
      return rows
          .map((r) => (r['id'] ?? '').toString())
          .where((id) => id.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const <String>[];
    }
  }

  /// Ekspresi SQL tunggal untuk mengonversi kolom timestamp ke nilai `julianday`.
  /// - Baris berpenanda zona (`Z` atau offset `±HH:MM`) dievaluasi langsung
  ///   sebagai instant UTC oleh `julianday($column)`.
  /// - Baris lokal lawas tanpa penanda zona dievaluasi via `julianday($column, 'utc')`
  ///   agar format spasi dan baris korup tanpa penanda zona juga menghasilkan `NULL`
  ///   dan tidak terhapus diam-diam.
  static String _instantJulianExpr(String column) =>
      "CASE "
      "WHEN ($column LIKE '%Z' OR $column GLOB '*[+-][0-9][0-9]:[0-9][0-9]') "
      "THEN julianday($column) "
      "ELSE julianday($column, 'utc') "
      "END";

  /// Predikat SQL sadar zona/offset untuk perbandingan instant timestamp.
  /// - Baris berpenanda zona (`Z` atau offset `±HH:MM`) dan baris lokal lawas
  ///   tanpa penanda sama-sama dievaluasi lewat [_instantJulianExpr] sehingga
  ///   offset berbeda (`+07:00`, `-05:00`, `Z`) dan format spasi tidak salah urutan.
  /// - Baris dengan hasil `julianday(...)` bernilai `NULL` (format korup, baik
  ///   berpenanda zona maupun lokal) tidak pernah cocok dengan `<=`, `<`, atau `>`,
  ///   sehingga tidak terhapus diam-diam.
  /// - Khusus `op == '<'` (kursor pagination), ditambahkan tie-breaker leksikografis
  ///   untuk string UTC kanonis (`%Z`) agar dua pesan berselisih < 40 µs tidak terlewat.
  /// - **Batas desain (BS-4):** baris lokal lawas tanpa penanda zona diinterpretasikan
  ///   relatif terhadap zona waktu aktif perangkat saat evaluasi `'utc'`.
  static (String, List<Object?>) _instantWhere(
    String column,
    String op,
    DateTime instant,
  ) {
    assert(
      op == '<=' || op == '<' || op == '>',
      'Operator tidak didukung: $op',
    );
    final instantUtcIso = instant.toUtc().toIso8601String();
    final expr = _instantJulianExpr(column);
    if (op == '<') {
      final sql =
          "(($expr) < julianday(?) "
          "OR (($expr) = julianday(?) AND $column LIKE '%Z' AND $column < ?))";
      return (sql, <Object?>[instantUtcIso, instantUtcIso, instantUtcIso]);
    }
    return ("(($expr) $op julianday(?))", <Object?>[instantUtcIso]);
  }

  /// Predikat pencarian agar baris `auto_delete_at` yang belum kedaluwarsa ATAU
  /// korup (`julianday(...) IS NULL`) tetap tampil dan tidak disembunyikan diam-diam.
  static (String, List<Object?>) _searchNotExpiredWhere(
    String column,
    DateTime nowUtc,
  ) {
    final expr = _instantJulianExpr(column);
    final nowUtcIso = nowUtc.toUtc().toIso8601String();
    return (
      "($column IS NULL OR ($expr) IS NULL OR ($expr) > julianday(?))",
      <Object?>[nowUtcIso],
    );
  }

  /// Ekspresi SQL ORDER BY berbasis instant (`julianday`) untuk baris berpenanda
  /// `Z` / `±HH:MM` dan cabang lokal `'utc'` untuk baris lokal lawas tanpa penanda.
  static String _instantOrderBy(String column, {required bool descending}) {
    final dir = descending ? 'DESC' : 'ASC';
    return '${_instantJulianExpr(column)} $dir, $column $dir';
  }

  /// Mencatat jumlah baris timestamp non-NULL (berpenanda zona maupun lokal lawas)
  /// yang hasil [_instantJulianExpr]-nya NULL (korup) agar tidak diabaikan senyap.
  Future<void> _logCorruptInstantRows(
    DatabaseExecutor executor,
    String table,
    String column, {
    String? roomId,
  }) async {
    try {
      final whereParts = <String>[
        '$column IS NOT NULL',
        '(${_instantJulianExpr(column)}) IS NULL',
      ];
      final whereArgs = <Object?>[];
      if (roomId != null) {
        whereParts.insert(0, 'room_id = ?');
        whereArgs.add(roomId);
      }
      final rows = await executor.rawQuery(
        'SELECT COUNT(*) AS cnt FROM $table WHERE ${whereParts.join(' AND ')}',
        whereArgs,
      );
      final rawCount = rows.isNotEmpty ? rows.first['cnt'] : 0;
      final count = rawCount is int ? rawCount : int.tryParse('$rawCount') ?? 0;
      if (count > 0) {
        _logger.w(
          'Ditemukan $count baris timestamp korup (julianday NULL) pada '
          '$table.$column${roomId != null ? ' (room: $roomId)' : ''}; '
          'baris dipertahankan dan tidak dihapus.',
        );
      }
    } catch (_) {}
  }

  @visibleForTesting
  static (String, List<Object?>) buildInstantWhereForTest(
    String column,
    String op,
    DateTime instant,
  ) => _instantWhere(column, op, instant);

  @visibleForTesting
  static (String, List<Object?>) buildSearchNotExpiredWhereForTest(
    String column,
    DateTime nowUtc,
  ) => _searchNotExpiredWhere(column, nowUtc);

  @visibleForTesting
  static String buildInstantOrderByForTest(
    String column, {
    required bool descending,
  }) => _instantOrderBy(column, descending: descending);

  /// Membersihkan ringkasan cache room secara ketat bila tidak ada pesan lokal
  /// lebih baru daripada [cutoffUtc] (melindungi pesan baru yang tiba sesudah penanda).
  Future<void> clearRoomCacheSummaryUpTo(
    String roomId,
    DateTime cutoffUtc,
  ) async {
    final db = await database;
    final (newerWhere, newerArgs) = _instantWhere('created_at', '>', cutoffUtc);
    final newer = await db.query(
      _tableName,
      columns: ['id'],
      where: 'room_id = ? AND $newerWhere',
      whereArgs: [roomId, ...newerArgs],
      limit: 1,
    );
    if (newer.isNotEmpty) return;
    await clearRoomCacheSummary(roomId);
  }

  /// Membersihkan cuplikan pesan, unread count, dan metadata panggilan di `local_rooms_cache`
  /// untuk [roomId] tanpa menghapus relasi room/grup.
  Future<void> clearRoomCacheSummary(String roomId) async {
    final db = await database;
    final existing = await db.query(
      _roomsCacheTableName,
      where: 'room_id = ?',
      whereArgs: [roomId],
      limit: 1,
    );
    if (existing.isEmpty) return;

    final row = existing.first;
    final rawJsonStr = row['raw_json'] as String?;
    Map<String, dynamic> decoded = {};
    if (rawJsonStr != null && rawJsonStr.isNotEmpty) {
      try {
        decoded = jsonDecode(rawJsonStr) as Map<String, dynamic>;
      } catch (_) {}
    }

    decoded['lastMessage'] = '';
    decoded['unreadCount'] = 0;
    decoded['lastMessageIsCall'] = false;
    decoded.remove('timestamp');
    decoded.remove('lastMessageSenderId');
    decoded.remove('lastMessageIsSending');
    decoded.remove('lastMessageCallDirection');
    decoded.remove('lastMessageCallIsVideo');

    await db.update(
      _roomsCacheTableName,
      {'raw_json': jsonEncode(decoded), 'unread_count': 0},
      where: 'room_id = ?',
      whereArgs: [roomId],
    );
  }

  /// Update timestamp otherLastReadAt pada local rooms cache secara monotonik
  Future<void> updateRoomCacheOtherLastRead({
    required String roomId,
    required DateTime otherLastReadAt,
  }) async {
    try {
      final db = await database;
      final existing = await db.query(
        _roomsCacheTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (existing.isEmpty) return;

      final row = existing.first;
      final rawJsonStr = row['raw_json'] as String?;
      if (rawJsonStr == null || rawJsonStr.isEmpty) return;

      final decoded = jsonDecode(rawJsonStr) as Map<String, dynamic>;
      final readAtUtc = otherLastReadAt.toUtc();
      final currentRaw = decoded['otherLastReadAt'];
      final currentUtc = currentRaw is String
          ? DateTime.tryParse(currentRaw)?.toUtc()
          : null;
      if (currentUtc != null && !readAtUtc.isAfter(currentUtc)) {
        return;
      }

      decoded['otherLastReadAt'] = readAtUtc.toIso8601String();
      await db.update(
        _roomsCacheTableName,
        {'raw_json': jsonEncode(decoded)},
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      if (e is! MissingPluginException &&
          !e.toString().contains('MissingPluginException')) {
        _logger.w('Gagal memperbarui room cache otherLastReadAt: $e');
      }
    }
  }

  /// Menyimpan konfigurasi pembersihan terjadwal ke cache lokal suatu room
  Future<void> saveRoomScheduledWipe({
    required String roomId,
    required String mode,
    String? timeString,
    DateTime? targetAtUtc,
  }) async {
    try {
      final db = await database;
      await db.update(
        _roomsCacheTableName,
        {
          'scheduled_wipe_mode': mode,
          'scheduled_wipe_time': timeString,
          'scheduled_wipe_target_at': targetAtUtc?.toUtc().toIso8601String(),
        },
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.w('Gagal menyimpan scheduled wipe cache: $e');
    }
  }

  /// Membaca konfigurasi pembersihan terjadwal dari cache lokal suatu room
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async {
    try {
      final db = await database;
      final rows = await db.query(
        _roomsCacheTableName,
        columns: [
          'scheduled_wipe_mode',
          'scheduled_wipe_time',
          'scheduled_wipe_target_at',
        ],
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return rows.first;
    } catch (_) {
      return null;
    }
  }

  /// Menyimpan atau memperbarui draf pesan untuk room tertentu di database SQLCipher lokal
  Future<void> saveDraft(
    String roomId,
    String content, {
    String? replyToId,
  }) async {
    if (roomId.trim().isEmpty) return;
    try {
      final db = await database;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await db.insert(_draftsTableName, {
        'room_id': roomId,
        'content': content,
        'reply_to_id': replyToId,
        'updated_at': nowMs,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (e) {
      _logger.w('Gagal menyimpan draf pesan lokal: $e');
    }
  }

  /// Mengambil draf pesan untuk room tertentu dari database SQLCipher lokal
  Future<ChatDraft?> getDraft(String roomId) async {
    if (roomId.trim().isEmpty) return null;
    try {
      final db = await database;
      final rows = await db.query(
        _draftsTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return ChatDraft.fromMap(rows.first);
      }
      return null;
    } catch (e) {
      _logger.w('Gagal membaca draf pesan lokal: $e');
      return null;
    }
  }

  /// Menghapus draf pesan lokal room yang `updated_at <= cutoffUtc` (milidetik epoch)
  /// secara ketat. Draf yang lebih baru dari [cutoffUtc] dipertahankan.
  Future<void> deleteDraftUpTo(String roomId, DateTime cutoffUtc) async {
    if (roomId.trim().isEmpty) return;
    final db = await database;
    final cutoffMs = cutoffUtc.toUtc().millisecondsSinceEpoch;
    await db.delete(
      _draftsTableName,
      where: 'room_id = ? AND updated_at <= ?',
      whereArgs: [roomId, cutoffMs],
    );
  }

  /// Menghapus draf pesan untuk room tertentu dari database SQLCipher lokal
  Future<void> deleteDraft(String roomId) async {
    if (roomId.trim().isEmpty) return;
    try {
      final db = await database;
      await db.delete(
        _draftsTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.w('Gagal menghapus draf pesan lokal: $e');
    }
  }

  /// Mengambil seluruh draf aktif untuk dipetakan ke state RAM saat aplikasi dimulai
  Future<Map<String, ChatDraft>> getAllDrafts() async {
    try {
      final db = await database;
      final rows = await db.query(_draftsTableName, orderBy: 'updated_at DESC');
      final Map<String, ChatDraft> drafts = {};
      for (final row in rows) {
        final draft = ChatDraft.fromMap(row);
        drafts[draft.roomId] = draft;
      }
      return drafts;
    } catch (e) {
      _logger.w('Gagal membaca seluruh draf pesan lokal: $e');
      return {};
    }
  }

  /// Memeriksa apakah file lokal masih berformat SQLite teks polos (legacy).
  /// Jika ya, migrasikan datanya ke database SQLCipher terenkripsi, lalu musnahkan file lama.
  Future<void> _checkAndMigrateLegacyPlaintextDb(
    String path,
    String key,
  ) async {
    final file = File(path);
    if (!await file.exists()) return;

    try {
      final raf = await file.open(mode: FileMode.read);
      final headerBytes = await raf.read(16);
      await raf.close();

      // SQLite plaintext magic header adalah "SQLite format 3\x00"
      const sqliteMagic = [
        0x53,
        0x51,
        0x4c,
        0x69,
        0x74,
        0x65,
        0x20,
        0x66,
        0x6f,
        0x72,
        0x6d,
        0x61,
        0x74,
        0x20,
        0x33,
        0x00,
      ];

      bool isLegacyPlaintext = true;
      if (headerBytes.length >= 16) {
        for (int i = 0; i < 16; i++) {
          if (headerBytes[i] != sqliteMagic[i]) {
            isLegacyPlaintext = false;
            break;
          }
        }
      } else {
        isLegacyPlaintext = false;
      }

      if (!isLegacyPlaintext) return;

      _logger.w(
        '⚠️ Terdeteksi database pesan lama (plaintext). Memulai auto-migrasi ke SQLCipher...',
      );
      final legacyPath = '$path.legacy_plaintext';
      await file.rename(legacyPath);

      // Buka legacy DB tanpa password
      final legacyDb = await openDatabase(legacyPath);
      List<Map<String, dynamic>> rows = [];
      try {
        rows = await legacyDb.query(_tableName);
      } catch (_) {}
      await legacyDb.close();

      // Buat database terenkripsi baru
      final encryptedDb = await openDatabase(
        path,
        password: key,
        version: _dbVersion,
        onOpen: (db) async {
          try {
            await db.rawQuery('PRAGMA secure_delete = ON');
          } catch (e) {
            _logger.w('Gagal mengaktifkan PRAGMA secure_delete: $e');
          }
          await _checkFtsAvailability(db);
        },
        onCreate: _onCreate,
      );

      if (rows.isNotEmpty) {
        final batch = encryptedDb.batch();
        for (final row in rows) {
          batch.insert(
            _tableName,
            row,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await batch.commit(noResult: true);
      }
      await encryptedDb.close();

      // Musnahkan file legacy secara forensik
      await DatabaseKeyService.instance.shredFile(File(legacyPath));
      _logger.i(
        '✅ Auto-migrasi ke SQLCipher selesai. File plaintext lama telah dimusnahkan secara forensik.',
      );
    } catch (e, st) {
      _logger.e(
        'Gagal melakukan migrasi database pesan legacy: $e',
        error: e,
        stackTrace: st,
      );
    }
  }

  /// Simpan satu pesan bersih (terdekripsi) ke SQLite serta perbarui indeks FTS
  Future<void> saveMessage(Message message) async {
    try {
      final db = await database;
      await db.transaction((txn) async {
        await txn.insert(
          _tableName,
          _messageToMap(message),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        if (_ftsAvailable) {
          try {
            await _deleteFtsByMessageIds(txn, [message.id]);
            final text = message.searchableText;
            if (text != null && text.trim().isNotEmpty) {
              final ftsRowId = await txn.insert(_ftsTableName, {
                'body': text,
                'msg_id': message.id,
                'room_id': message.roomId,
              });
              await txn.insert(_ftsMapTableName, {
                  'msg_id': message.id,
                  'room_id': message.roomId,
                  'fts_rowid': ftsRowId,
              }, conflictAlgorithm: ConflictAlgorithm.replace);
            }
          } catch (ftsErr) {
            _logger.w('Gagal memperbarui FTS (${message.id}): $ftsErr');
          }
        }
      });
    } catch (e) {
      _logger.w('Gagal menyimpan pesan ke SQLite (${message.id}): $e');
    }
  }

  /// Simpan batch pesan bersih ke SQLite secara atomic dan perbarui indeks FTS
  Future<void> saveMessagesBatch(List<Message> messages) async {
    if (messages.isEmpty) return;
    try {
      final db = await database;
      await db.transaction((txn) async {
        final mainBatch = txn.batch();
        for (final msg in messages) {
          mainBatch.insert(
            _tableName,
            _messageToMap(msg),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await mainBatch.commit(noResult: true);

        if (_ftsAvailable) {
          try {
            final ids = messages.map((m) => m.id).toList();
            await _deleteFtsByMessageIds(txn, ids);

            final mapBatch = txn.batch();
            bool hasMapInserts = false;
            for (final msg in messages) {
              final text = msg.searchableText;
              if (text != null && text.trim().isNotEmpty) {
                final ftsRowId = await txn.insert(_ftsTableName, {
                  'body': text,
                  'msg_id': msg.id,
                  'room_id': msg.roomId,
                });
                mapBatch.insert(_ftsMapTableName, {
                    'msg_id': msg.id,
                    'room_id': msg.roomId,
                    'fts_rowid': ftsRowId,
                }, conflictAlgorithm: ConflictAlgorithm.replace);
                hasMapInserts = true;
              }
            }
            if (hasMapInserts) {
              await mapBatch.commit(noResult: true);
            }
          } catch (ftsErr) {
            _logger.w('Gagal memperbarui batch FTS: $ftsErr');
          }
        }
      });
    } catch (e) {
      _logger.w('Gagal menyimpan batch pesan ke SQLite: $e');
    }
  }

  /// Ambil riwayat pesan untuk ruang tertentu, diurutkan kronologis (ASC).
  /// Mendukung pagination window ([limit] & [beforeCreatedAt]) agar riwayat
  /// ribuan pesan tidak dimuat seluruhnya ke RAM saat membuka ruangan.
  Future<List<Message>> getMessagesForRoom(
    String roomId, {
    int? limit,
    DateTime? beforeCreatedAt,
  }) async {
    try {
      final db = await database;
      if (limit != null) {
        final whereParts = <String>['room_id = ?', 'is_silent_deleted = 0'];
        final whereArgs = <Object?>[roomId];
        if (beforeCreatedAt != null) {
          final (cursorSql, cursorArgs) = _instantWhere(
            'created_at',
            '<',
            beforeCreatedAt,
          );
          whereParts.add(cursorSql);
          whereArgs.addAll(cursorArgs);
        }
        final rows = await db.query(
          _tableName,
          where: whereParts.join(' AND '),
          whereArgs: whereArgs,
          orderBy: _instantOrderBy('created_at', descending: true),
          limit: limit,
        );
        return rows.map(_mapToMessage).toList().reversed.toList();
      }

      final rows = await db.query(
        _tableName,
        where: 'room_id = ? AND is_silent_deleted = 0',
        whereArgs: [roomId],
        orderBy: _instantOrderBy('created_at', descending: false),
      );

      return rows.map(_mapToMessage).toList();
    } catch (e) {
      _logger.w('Gagal memuat pesan dari SQLite (room: $roomId): $e');
      return [];
    }
  }

  /// Cari timestamp [created_at] tertua untuk pesan yang cocok dengan [query]
  /// di SQLite lokal agar pencarian dalam room dapat menjangkau pesan di luar
  /// jendela pagination awal.
  Future<DateTime?> findOldestMatchingMessageCreatedAt(
    String roomId,
    String query,
  ) async {
    final trimmed = query.trim().toLowerCase();
    if (trimmed.isEmpty) return null;
    try {
      final db = await database;
      final rows = await db.query(
        _tableName,
        columns: ['created_at'],
        where:
            'room_id = ? AND is_deleted = 0 AND is_silent_deleted = 0 AND LOWER(content) LIKE ?',
        whereArgs: [roomId, '%$trimmed%'],
        orderBy: _instantOrderBy('created_at', descending: false),
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final raw = rows.first['created_at'] as String?;
      return raw != null ? DateTime.tryParse(raw)?.toUtc() : null;
    } catch (e) {
      _logger.w('Gagal mencari kecocokan pesan di SQLite (room: $roomId): $e');
      return null;
    }
  }

  /// Ambil satu pesan aktif paling mutakhir untuk preview di inbox/chat list (0ms, direct indexed query)
  Future<Message?> getLastActiveMessageForRoom(
    String roomId, {
    Set<String> hiddenIds = const {},
    DateTime? historyClearedAt,
  }) async {
    try {
      final db = await database;
      DateTime? effectiveCutoff = historyClearedAt?.toUtc();
      if (effectiveCutoff == null) {
        final meta = await getRoomHistoryClearedMeta(roomId);
        if (!meta.isKnown) return null;
        effectiveCutoff = meta.historyClearedAt?.toUtc();
      }
      final rows = await db.query(
        _tableName,
        where: 'room_id = ? AND is_deleted = 0 AND is_silent_deleted = 0',
        whereArgs: [roomId],
        orderBy: _instantOrderBy('created_at', descending: true),
        limit: 10,
      );

      for (final row in rows) {
        final id = row['id'] as String?;
        if (id == null || hiddenIds.contains(id)) continue;
        final msg = _mapToMessage(row);
        if (effectiveCutoff != null &&
            !msg.createdAt.toUtc().isAfter(effectiveCutoff)) {
          continue;
        }
        return msg;
      }
      return null;
    } catch (e) {
      _logger.w('Gagal memuat pesan terakhir dari SQLite (room: $roomId): $e');
      return null;
    }
  }

  /// Ambil satu pesan berdasarkan ID
  Future<Message?> getMessage(String messageId) async {
    try {
      final db = await database;
      final rows = await db.query(
        _tableName,
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return _mapToMessage(rows.first);
    } catch (e) {
      _logger.w('Gagal memuat pesan dari SQLite ($messageId): $e');
      return null;
    }
  }

  /// Ambil banyak pesan sekaligus berdasarkan daftar ID dalam query batch
  Future<Map<String, Message>> getMessagesByIds(List<String> ids) async {
    if (ids.isEmpty) return {};
    final Map<String, Message> result = {};
    try {
      final db = await database;
      for (int i = 0; i < ids.length; i += _sqlInChunkSize) {
        final chunk = ids.sublist(
          i,
          (i + _sqlInChunkSize > ids.length) ? ids.length : i + _sqlInChunkSize,
        );
        final placeholders = List.filled(chunk.length, '?').join(',');
        final rows = await db.query(
          _tableName,
          where: 'id IN ($placeholders)',
          whereArgs: chunk,
        );
        for (final row in rows) {
          final msg = _mapToMessage(row);
          if (msg.id.isNotEmpty) {
            result[msg.id] = msg;
          }
        }
      }
    } catch (e) {
      _logger.w('Gagal memuat batch pesan dari SQLite: $e');
    }
    return result;
  }

  /// Hapus satu pesan dari database lokal dan indeks FTS
  Future<void> deleteMessage(String messageId) async {
    try {
      final db = await database;
      await db.transaction((txn) async {
        await txn.delete(_tableName, where: 'id = ?', whereArgs: [messageId]);
        if (_ftsAvailable) {
          try {
            await _deleteFtsByMessageIds(txn, [messageId]);
          } catch (_) {}
        }
      });
    } catch (e) {
      _logger.w('Gagal menghapus pesan dari SQLite ($messageId): $e');
    }
  }

  /// Tandai pesan sebagai disembunyikan untuk user ini dan hapus dari indeks FTS
  Future<void> markSilentDeleted(String messageId) async {
    try {
      final db = await database;
      await db.transaction((txn) async {
        await txn.update(
          _tableName,
          {'is_silent_deleted': 1},
          where: 'id = ?',
          whereArgs: [messageId],
        );
        if (_ftsAvailable) {
          try {
            await _deleteFtsByMessageIds(txn, [messageId]);
          } catch (_) {}
        }
      });
    } catch (e) {
      _logger.w('Gagal menyembunyikan pesan di SQLite ($messageId): $e');
    }
  }

  /// Hapus seluruh pesan di suatu room (mis. Burn on Exit atau bersihkan chat)
  Future<void> deleteRoomMessages(String roomId) async {
    try {
      final db = await database;
      await db.transaction((txn) async {
        await txn.delete(_tableName, where: 'room_id = ?', whereArgs: [roomId]);
        if (_ftsAvailable) {
          try {
            await _deleteFtsByRoomId(txn, roomId);
          } catch (_) {}
        }
      });
    } catch (e) {
      _logger.w('Gagal membersihkan riwayat room dari SQLite ($roomId): $e');
    }
  }

  /// Menghapus pesan di suatu room yang `created_at <= cutoffUtc` (inklusif)
  /// secara ketat, mempertahankan pesan baru yang datang sesudah stempel penanda server.
  Future<void> deleteRoomMessagesUpTo(String roomId, DateTime cutoffUtc) async {
    final db = await database;
    final (cutoffWhere, cutoffArgs) = _instantWhere(
      'created_at',
      '<=',
      cutoffUtc,
    );
    final whereSql = 'room_id = ? AND $cutoffWhere';
    final whereArgs = <Object?>[roomId, ...cutoffArgs];
    await db.transaction((txn) async {
      await _logCorruptInstantRows(
        txn,
        _tableName,
        'created_at',
        roomId: roomId,
      );
      if (_ftsAvailable) {
        final rows = await txn.query(
          _tableName,
          columns: ['id'],
          where: whereSql,
          whereArgs: whereArgs,
        );
        final ids = rows
            .map((r) => r['id'] as String?)
            .whereType<String>()
            .toList();
        if (ids.isNotEmpty) {
          await _deleteFtsByMessageIds(txn, ids);
        }
      }
      await txn.delete(_tableName, where: whereSql, whereArgs: whereArgs);
    });
  }

  /// Menghapus semua pesan di room lokal yang created_at <= targetTime
  /// (paritas penuh dengan execute_room_scheduled_wipe di Postgres).
  Future<int> executeRoomScheduledWipeLocal(
    String roomId,
    DateTime targetTime,
  ) async {
    try {
      final db = await database;
      // Perbandingan instant memakai julianday(...) untuk timestamp berpenanda zona
      // (Z / ±HH:MM), dan cabang string lokal untuk baris lokal lawas tanpa penanda.
      final (instantSql, instantArgs) = _instantWhere(
        'created_at',
        '<=',
        targetTime,
      );
      final wipeWhere = 'room_id = ? AND $instantSql';
      final wipeArgs = <Object?>[roomId, ...instantArgs];

      return await db.transaction((txn) async {
        await _logCorruptInstantRows(
          txn,
          _tableName,
          'created_at',
          roomId: roomId,
        );
        await _logCorruptInstantRows(
          txn,
          _callsTableName,
          'created_at',
          roomId: roomId,
        );
        if (_ftsAvailable) {
          try {
            final wipeRows = await txn.query(
              _tableName,
              columns: ['id'],
              where: wipeWhere,
              whereArgs: wipeArgs,
            );
            final wipeIds = wipeRows
                .map((r) => r['id'] as String?)
                .whereType<String>()
                .toList();
            if (wipeIds.isNotEmpty) {
              await _deleteFtsByMessageIds(txn, wipeIds);
            }
          } catch (_) {}
        }
        final deleted = await txn.delete(
          _tableName,
          where: wipeWhere,
          whereArgs: wipeArgs,
        );
        try {
          await txn.delete(
            _callsTableName,
            where: wipeWhere,
            whereArgs: wipeArgs,
          );
        } catch (_) {}
        return deleted;
      });
    } catch (e) {
      _logger.w(
        'Gagal mengeksekusi scheduled wipe lokal untuk room $roomId: $e',
      );
      return 0;
    }
  }

  /// Perbarui auto_delete_at untuk seluruh pesan non-deleted di suatu room saat
  /// jadwal pembersihan (scheduled wipe) diaktifkan atau dinonaktifkan.
  Future<void> updateRoomMessagesAutoDelete(
    String roomId,
    DateTime? targetAtUtc,
  ) async {
    try {
      final db = await database;
      final targetIso = targetAtUtc?.toUtc().toIso8601String();
      await db.transaction((txn) async {
        if (targetIso != null) {
          // Kunci auto_delete_at ke target pembersihan terjadwal jika sebelumnya NULL atau lebih lama dari target
          final (gtWhere, gtArgs) = _instantWhere(
            'auto_delete_at',
            '>',
            targetAtUtc!,
          );
          await txn.update(
            _tableName,
            {'auto_delete_at': targetIso},
            where:
                'room_id = ? AND is_deleted = 0 AND (auto_delete_at IS NULL OR $gtWhere)',
            whereArgs: [roomId, ...gtArgs],
          );
        } else {
          // Jika jadwal dimatikan (mode 'off'), reset auto_delete_at ke NULL
          await txn.update(
            _tableName,
            {'auto_delete_at': null},
            where: 'room_id = ? AND is_deleted = 0',
            whereArgs: [roomId],
          );
        }
      });
    } catch (e) {
      _logger.w(
        'Gagal memperbarui auto_delete_at lokal untuk room $roomId: $e',
      );
    }
  }

  /// Memperbarui `auto_delete_at` seluruh pesan non-deleted di suatu room secara
  /// retroaktif saat durasi pesan menghilang (menit) diubah, sambil tetap menghormati
  /// tenggat scheduled wipe bila lebih awal (`earliest`). Mengembalikan target scheduled
  /// wipe aktif (UTC) jika ada agar pool memori RAM tetap konsisten.
  Future<DateTime?> updateRoomMessagesDisappearingDuration(
    String roomId,
    int minutes,
  ) async {
    DateTime? activeWipeTargetUtc;
    try {
      final db = await database;
      final nowUtc = DateTime.now().toUtc();
      await db.transaction((txn) async {
        try {
          final roomRows = await txn.query(
            _roomsCacheTableName,
            columns: ['scheduled_wipe_mode', 'scheduled_wipe_target_at'],
            where: 'room_id = ?',
            whereArgs: [roomId],
            limit: 1,
          );
          if (roomRows.isNotEmpty) {
            final mode =
                roomRows.first['scheduled_wipe_mode'] as String? ?? 'off';
            final targetStr =
                roomRows.first['scheduled_wipe_target_at'] as String?;
            if (mode != 'off' && targetStr != null) {
              final parsed = DateTime.tryParse(targetStr)?.toUtc();
              if (parsed != null && parsed.isAfter(nowUtc)) {
                activeWipeTargetUtc = parsed;
              }
            }
          }
        } catch (_) {}

        final rows = await txn.query(
          _tableName,
          columns: ['id', 'created_at'],
          where: 'room_id = ? AND is_deleted = 0',
          whereArgs: [roomId],
        );

        for (final row in rows) {
          final msgId = row['id'] as String?;
          final createdStr = row['created_at'] as String?;
          if (msgId == null || createdStr == null) continue;

          DateTime? targetUtc;
          if (minutes > 0) {
            final createdUtc = DateTime.tryParse(createdStr)?.toUtc();
            if (createdUtc == null) continue;
            final disappearingAt = createdUtc.add(Duration(minutes: minutes));
            final wipeAt = activeWipeTargetUtc;
            targetUtc = (wipeAt != null && wipeAt.isBefore(disappearingAt))
                ? wipeAt
                : disappearingAt;
          } else {
            targetUtc = activeWipeTargetUtc;
          }

          await txn.update(
            _tableName,
            {'auto_delete_at': targetUtc?.toUtc().toIso8601String()},
            where: 'id = ?',
            whereArgs: [msgId],
          );
        }
      });
    } catch (e) {
      _logger.w(
        'Gagal menyinkronkan durasi pesan menghilang lokal untuk room $roomId: $e',
      );
    }
    return activeWipeTargetUtc;
  }

  /// Mengembalikan daftar room yang pembersihan terjadwalnya sudah jatuh tempo
  /// pada atau sebelum [nowUtc], TANPA menghapus pesan/panggilan lokal terlebih
  /// dahulu (menghormati Legal Hold server P2-2).
  Future<
    List<
      ({String roomId, String mode, String? timeString, DateTime targetAtUtc})
    >
  >
  getDueScheduledWipeRooms(DateTime nowUtc) async {
    try {
      final db = await database;
      final effectiveNowUtc = nowUtc.toUtc();
      final scheduledRooms = await db.query(
        _roomsCacheTableName,
        columns: [
          'room_id',
          'scheduled_wipe_mode',
          'scheduled_wipe_time',
          'scheduled_wipe_target_at',
        ],
        where:
            "scheduled_wipe_mode != 'off' AND scheduled_wipe_target_at IS NOT NULL",
      );
      final due =
          <
            ({
              String roomId,
              String mode,
              String? timeString,
              DateTime targetAtUtc,
            })
          >[];
      for (final r in scheduledRooms) {
        final rId = r['room_id'] as String?;
        final mode = r['scheduled_wipe_mode'] as String? ?? 'off';
        final timeStr = r['scheduled_wipe_time'] as String?;
        final targetStr = r['scheduled_wipe_target_at'] as String?;
        if (rId == null || mode == 'off' || targetStr == null) continue;
        final targetTime = DateTime.tryParse(targetStr)?.toUtc();
        if (targetTime == null || targetTime.isAfter(effectiveNowUtc)) continue;
        due.add((
          roomId: rId,
          mode: mode,
          timeString: timeStr,
          targetAtUtc: targetTime,
        ));
      }
      return due;
    } catch (e) {
      _logger.w('Gagal membaca due scheduled wipe rooms dari SQLite: $e');
      return const [];
    }
  }

  /// Hapus pesan-pesan yang waktu autoDeleteAt atau pembersihan terjadwalnya sudah kedaluwarsa.
  /// Mengembalikan himpunan `roomId` yang terkena eksekusi pembersihan terjadwal lokal.
  Future<Set<String>> purgeExpiredMessages({
    bool executeScheduledWipesLocally = true,
  }) async {
    final Set<String> wipedRoomIds = {};
    try {
      final db = await database;
      final nowUtc = DateTime.now().toUtc();
      await db.transaction((txn) async {
        // Perbandingan instant memakai julianday(...) untuk timestamp berpenanda zona
        // (Z / ±HH:MM), dan cabang string lokal untuk baris lokal lawas tanpa penanda.
        await _logCorruptInstantRows(txn, _tableName, 'auto_delete_at');
        final (instantSql, purgeArgs) = _instantWhere(
          'auto_delete_at',
          '<=',
          nowUtc,
        );
        final purgeWhere = 'auto_delete_at IS NOT NULL AND $instantSql';

        final expiredRows = await txn.query(
          _tableName,
          columns: ['id'],
          where: purgeWhere,
          whereArgs: purgeArgs,
        );
        final expiredIds = expiredRows
            .map((r) => r['id'] as String?)
            .whereType<String>()
            .toList();

        if (expiredIds.isNotEmpty) {
          if (_ftsAvailable) {
            try {
              await _deleteFtsByMessageIds(txn, expiredIds);
            } catch (_) {}
          }
          await txn.delete(_tableName, where: purgeWhere, whereArgs: purgeArgs);
        }
      });

      // Evaluasi dan bersihkan pesan pada kamar yang scheduled wipe-nya sudah jatuh tempo (timezone-agnostic)
      if (executeScheduledWipesLocally) {
        try {
          final scheduledRooms = await db.query(
            _roomsCacheTableName,
            columns: [
              'room_id',
              'scheduled_wipe_mode',
              'scheduled_wipe_time',
              'scheduled_wipe_target_at',
              'local_last_read_at',
            ],
            where:
                "scheduled_wipe_mode != 'off' AND scheduled_wipe_target_at IS NOT NULL",
          );
          for (final r in scheduledRooms) {
            final rId = r['room_id'] as String?;
            final mode = r['scheduled_wipe_mode'] as String? ?? 'off';
            final timeStr = r['scheduled_wipe_time'] as String?;
            final targetStr = r['scheduled_wipe_target_at'] as String?;
            if (rId == null || targetStr == null) continue;

            final targetTime = DateTime.tryParse(targetStr)?.toUtc();
            if (targetTime == null || targetTime.isAfter(nowUtc)) continue;

            await executeRoomScheduledWipeLocal(rId, targetTime);
            wipedRoomIds.add(rId);

            if (mode == 'one_shot') {
              await saveRoomScheduledWipe(
                roomId: rId,
                mode: 'off',
                timeString: null,
                targetAtUtc: null,
              );
            } else if (mode == 'daily') {
              var nextTarget = targetTime.add(const Duration(days: 1));
              while (!nextTarget.isAfter(nowUtc)) {
                nextTarget = nextTarget.add(const Duration(days: 1));
              }
              await saveRoomScheduledWipe(
                roomId: rId,
                mode: 'daily',
                timeString: timeStr,
                targetAtUtc: nextTarget,
              );
            }
          }
        } catch (_) {}
      }
    } catch (e) {
      _logger.w('Gagal membersihkan pesan kedaluwarsa di SQLite: $e');
    }
    return wipedRoomIds;
  }

  /// Bersihkan seluruh database lokal (saat logout / hapus akun).
  /// Fail-closed: kegagalan hapus database nyata dilempar ke pemanggil.
  Future<void> clearAll() async {
    try {
      final db = await database;
      await db.transaction((txn) async {
        Future<void> deleteTableIfExists(String tableName) async {
          try {
            await txn.delete(tableName);
          } catch (e) {
            if (!e.toString().contains('no such table')) {
              rethrow;
            }
          }
        }

        await txn.delete(_tableName);
        if (_ftsAvailable) {
          await deleteTableIfExists(_ftsTableName);
          await deleteTableIfExists(_ftsMapTableName);
        }
        await deleteTableIfExists(_searchMetaTableName);
        await deleteTableIfExists(_callsTableName);
        await deleteTableIfExists(_roomsCacheTableName);
        await deleteTableIfExists(_draftsTableName);
        await deleteTableIfExists(_groupSenderKeysTableName);
        await deleteTableIfExists(_groupSenderStatesTableName);
        await deleteTableIfExists(_groupSkippedKeysTableName);
        await deleteTableIfExists(_groupSkdmQuarantineTableName);
        await deleteTableIfExists(_groupPendingKeyRequestsTableName);
        await deleteTableIfExists('group_membership_tracker');
        await deleteTableIfExists('group_skdm_distributed');
        await deleteTableIfExists(_roomFilterMetaTableName);
        await deleteTableIfExists(_pendingV2ControlTableName);
        await deleteTableIfExists(_outboundControlResendTableName);
        await deleteTableIfExists(_fulfilledOutboundControlResendTableName);
        await deleteTableIfExists(_outboundControlResendRequestsTableName);
      });
      _deletedRoomGenerations.clear();
      _roomFilterMetaMemory.clear();
    } catch (e) {
      if (e is MissingPluginException ||
          e.toString().contains('MissingPluginException')) {
        _logger.d(
          'LocalMessageDatabase.clearAll dilewati di lingkungan headless/test: $e',
        );
        return;
      }
      _logger.w('Gagal mengosongkan LocalMessageDatabase: $e');
      rethrow;
    }
  }

  Future<void> _ensureRoomFilterMetaTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_roomFilterMetaTableName (
        room_id TEXT PRIMARY KEY,
        history_cleared_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
  }

  /// Membaca metadata filter `history_cleared_at` terakhir yang terkonfirmasi
  /// untuk [roomId]. Membedakan `isKnown: true, historyClearedAt: null`
  /// ("diketahui tanpa batas") dari `isKnown: false` ("belum pernah diketahui").
  Future<({bool isKnown, DateTime? historyClearedAt})>
      getRoomHistoryClearedMeta(String roomId) async {
    final mem = _roomFilterMetaMemory[roomId];
    if (mem != null) return mem;
    try {
      final db = await database;
      await _ensureRoomFilterMetaTable(db);
      final rows = await db.query(
        _roomFilterMetaTableName,
        columns: ['history_cleared_at'],
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (rows.isEmpty) {
        return (isKnown: false, historyClearedAt: null);
      }
      final raw = rows.first['history_cleared_at'] as String?;
      final parsed = (raw != null && raw.isNotEmpty)
          ? DateTime.tryParse(raw)?.toUtc()
          : null;
      if (raw != null && raw.isNotEmpty && parsed == null) {
        return (isKnown: false, historyClearedAt: null);
      }
      final meta = (isKnown: true, historyClearedAt: parsed);
      _roomFilterMetaMemory[roomId] = meta;
      return meta;
    } catch (_) {
      return (isKnown: false, historyClearedAt: null);
    }
  }

  /// Menyimpan metadata filter `history_cleared_at` (termasuk `null` yang
  /// diketahui) agar buka ulang room dapat memancarkan cache lokal tersaring
  /// tanpa menunggu metadata jaringan terlebih dahulu.
  Future<void> saveRoomHistoryClearedMeta(
    String roomId,
    DateTime? historyClearedAt,
  ) async {
    final utc = historyClearedAt?.toUtc();
    _roomFilterMetaMemory[roomId] = (isKnown: true, historyClearedAt: utc);
    try {
      final db = await database;
      await _ensureRoomFilterMetaTable(db);
      await db.insert(_roomFilterMetaTableName, {
          'room_id': roomId,
          'history_cleared_at': utc?.toIso8601String(),
          'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (_) {}
  }

  // ─────────────────────────────────────────
  // Local Calls DAO (Riwayat Panggilan Offline-First)
  // ─────────────────────────────────────────

  /// Menyimpan satu data panggilan ke database lokal
  Future<void> saveCall(CallModel call) async {
    try {
      final db = await database;
      await db.insert(
        _callsTableName,
        call.toJson(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.w('Gagal menyimpan call lokal (${call.id}): $e');
    }
  }

  /// Menyimpan batch data panggilan ke database lokal
  Future<void> saveCalls(List<CallModel> calls) async {
    if (calls.isEmpty) return;
    try {
      final db = await database;
      final batch = db.batch();
      for (final c in calls) {
        batch.insert(
          _callsTableName,
          c.toJson(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    } catch (e) {
      _logger.w('Gagal menyimpan batch calls lokal: $e');
    }
  }

  /// Mengambil riwayat panggilan untuk room tertentu dari database lokal
  Future<List<CallModel>> getCallsForRoom(
    String roomId, {
    DateTime? historyClearedAt,
    Set<String>? hiddenCallIds,
  }) async {
    try {
      final db = await database;
      final rows = await db.query(
        _callsTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
        orderBy: _instantOrderBy('created_at', descending: false),
      );

      final List<CallModel> result = [];
      for (final r in rows) {
        final call = CallModel.fromJson(r);
        if (hiddenCallIds != null && hiddenCallIds.contains(call.id)) {
          continue;
        }
        if (historyClearedAt != null &&
            !call.createdAt.toUtc().isAfter(historyClearedAt.toUtc())) {
          continue;
        }
        result.add(call);
      }
      return result;
    } catch (e) {
      _logger.w('Gagal mengambil calls untuk room $roomId: $e');
      return [];
    }
  }

  /// Mengambil panggilan terbaru per room untuk preview daftar obrolan (offline-first).
  Future<Map<String, CallModel>> getLatestCallsForRooms(
    List<String> roomIds, {
    Map<String, Set<String>>? hiddenCallIdsByRoom,
  }) async {
    if (roomIds.isEmpty) return {};
    try {
      final db = await database;
      final placeholders = List.filled(roomIds.length, '?').join(',');
      final rows = await db.query(
        _callsTableName,
        where: 'room_id IN ($placeholders)',
        whereArgs: roomIds,
        orderBy: _instantOrderBy('created_at', descending: true),
      );
      final Map<String, CallModel> latest = {};
      for (final r in rows) {
        final call = CallModel.fromJson(r);
        if (call.roomId.isEmpty) continue;
        if (hiddenCallIdsByRoom?[call.roomId]?.contains(call.id) == true) {
          continue;
        }
        latest.putIfAbsent(call.roomId, () => call);
      }
      return latest;
    } catch (e) {
      _logger.w('Gagal mengambil latest calls untuk rooms: $e');
      return {};
    }
  }

  /// Menghapus satu panggilan dari database lokal
  Future<void> deleteCall(String callId) async {
    try {
      final db = await database;
      await db.delete(_callsTableName, where: 'id = ?', whereArgs: [callId]);
    } catch (e) {
      _logger.w('Gagal menghapus call lokal ($callId): $e');
    }
  }

  /// Menghapus seluruh riwayat panggilan untuk room tertentu
  Future<void> deleteRoomCalls(String roomId) async {
    try {
      final db = await database;
      await db.delete(
        _callsTableName,
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.w('Gagal menghapus room calls lokal ($roomId): $e');
    }
  }

  /// Menghapus panggilan di room tertentu yang terjadi sebelum/sama dengan [cutoffUtc]
  /// secara ketat (tanpa menelan error).
  Future<void> deleteRoomCallsUpTo(String roomId, DateTime cutoffUtc) async {
    final db = await database;
    await _logCorruptInstantRows(
      db,
      _callsTableName,
      'created_at',
      roomId: roomId,
    );
    final (cutoffWhere, cutoffArgs) = _instantWhere(
      'created_at',
      '<=',
      cutoffUtc,
    );
    await db.delete(
      _callsTableName,
      where: 'room_id = ? AND $cutoffWhere',
      whereArgs: [roomId, ...cutoffArgs],
    );
  }

  /// Menghapus panggilan di room tertentu yang terjadi sebelum stempel waktu tertentu (history_cleared_at)
  Future<void> deleteCallsBefore(String roomId, DateTime beforeUtc) async {
    try {
      final db = await database;
      await _logCorruptInstantRows(
        db,
        _callsTableName,
        'created_at',
        roomId: roomId,
      );
      final (beforeWhere, beforeArgs) = _instantWhere(
        'created_at',
        '<=',
        beforeUtc,
      );
      await db.delete(
        _callsTableName,
        where: 'room_id = ? AND $beforeWhere',
        whereArgs: [roomId, ...beforeArgs],
      );
    } catch (e) {
      _logger.w('Gagal menghapus calls lokal sebelum $beforeUtc ($roomId): $e');
    }
  }

  /// Menghapus panggilan di room tertentu yang telah kedaluwarsa berdasarkan disappearing_hours
  Future<void> deleteExpiredCalls(String roomId, int disappearingHours) async {
    if (disappearingHours <= 0) return;
    try {
      final db = await database;
      await _logCorruptInstantRows(
        db,
        _callsTableName,
        'created_at',
        roomId: roomId,
      );
      final cutoff = DateTime.now().toUtc().subtract(
        Duration(hours: disappearingHours),
      );
      final (cutoffWhere, cutoffArgs) = _instantWhere(
        'created_at',
        '<=',
        cutoff,
      );
      await db.delete(
        _callsTableName,
        where: 'room_id = ? AND $cutoffWhere',
        whereArgs: [roomId, ...cutoffArgs],
      );
    } catch (e) {
      _logger.w('Gagal menghapus expired calls lokal ($roomId): $e');
    }
  }

  /// Optimasi indeks pencarian FTS5 dan bersihkan baris yatim (orphan rows)
  Future<void> optimizeSearchIndex() async {
    if (!_ftsAvailable) return;
    try {
      final db = await database;
      await db.transaction((txn) async {
        await txn.rawDelete('''
          DELETE FROM $_ftsTableName
          WHERE msg_id NOT IN (SELECT id FROM $_tableName)
        ''');
        await txn.rawDelete('''
          DELETE FROM $_ftsMapTableName
          WHERE msg_id NOT IN (SELECT id FROM $_tableName)
        ''');
        await txn.rawInsert(
          "INSERT INTO $_ftsTableName($_ftsTableName) VALUES('optimize')",
        );
      });
    } catch (e) {
      _logger.w('Gagal melakukan optimize search index: $e');
    }
  }

  /// Melakukan pencarian pesan lintas-room menggunakan FTS5 atau fallback LIKE query ter-escape.
  Future<List<Message>> searchMessagesAcrossRooms({
    required String query,
    Set<String> excludedRoomIds = const {},
    int limit = 50,
    int offset = 0,
  }) async {
    final trimmed = query.trim();
    if (trimmed.length < 2) return [];

    try {
      final db = await database;
      final nowUtc = DateTime.now().toUtc();

      if (_ftsAvailable) {
        final ftsQuery = MessageSearchHelper.buildFtsQuery(trimmed);
        if (ftsQuery == null) return [];

        final (notExpiredWhere, notExpiredArgs) = _searchNotExpiredWhere(
          'lm.auto_delete_at',
          nowUtc,
        );
        final whereClauses = <String>[
          '$_ftsTableName MATCH ?',
          'lm.is_deleted = 0',
          'lm.is_silent_deleted = 0',
          'lm.is_view_once = 0',
          notExpiredWhere,
        ];
        final whereArgs = <dynamic>[ftsQuery, ...notExpiredArgs];

        if (excludedRoomIds.isNotEmpty) {
          final placeholders = List.filled(
            excludedRoomIds.length,
            '?',
          ).join(',');
          whereClauses.add('lm.room_id NOT IN ($placeholders)');
          whereArgs.addAll(excludedRoomIds);
        }

        whereArgs.add(limit);
        whereArgs.add(offset);

        final sql =
            '''
          SELECT lm.* FROM $_ftsTableName f
          JOIN $_tableName lm ON lm.id = f.msg_id
          WHERE ${whereClauses.join(' AND ')}
          ORDER BY ${_instantOrderBy('lm.created_at', descending: true)}
          LIMIT ? OFFSET ?
        ''';

        final rows = await db.rawQuery(sql, whereArgs);
        final mapped = rows.map(_mapToMessage).toList();
        final filtered = <Message>[];
        final cutoffCache = <String, DateTime?>{};
        for (final m in mapped) {
          if (m.content.startsWith('[E2EE:')) continue;
          if (!cutoffCache.containsKey(m.roomId)) {
            final meta = await getRoomHistoryClearedMeta(m.roomId);
            cutoffCache[m.roomId] = meta.isKnown
                ? meta.historyClearedAt?.toUtc()
                : _unknownCutoff;
          }
          final cutoff = cutoffCache[m.roomId];
          if (cutoff != null && !m.createdAt.toUtc().isAfter(cutoff)) {
            continue;
          }
          filtered.add(m);
        }
        return filtered;
      } else {
        // Fallback LIKE query jika FTS5 tidak didukung pada engine
        final escapedQuery = trimmed
            .replaceAll(r'\', r'\\')
            .replaceAll('%', r'\%')
            .replaceAll('_', r'\_');

        final (notExpiredWhere, notExpiredArgs) = _searchNotExpiredWhere(
          'auto_delete_at',
          nowUtc,
        );
        final whereClauses = <String>[
          'is_deleted = 0',
          'is_silent_deleted = 0',
          'is_view_once = 0',
          notExpiredWhere,
          "content LIKE ? ESCAPE '\\'",
        ];
        final whereArgs = <dynamic>[...notExpiredArgs, '%$escapedQuery%'];

        if (excludedRoomIds.isNotEmpty) {
          final placeholders = List.filled(
            excludedRoomIds.length,
            '?',
          ).join(',');
          whereClauses.add('room_id NOT IN ($placeholders)');
          whereArgs.addAll(excludedRoomIds);
        }

        whereArgs.add(limit);
        whereArgs.add(offset);

        final sql =
            '''
          SELECT * FROM $_tableName
          WHERE ${whereClauses.join(' AND ')}
          ORDER BY ${_instantOrderBy('created_at', descending: true)}
          LIMIT ? OFFSET ?
        ''';

        final rows = await db.rawQuery(sql, whereArgs);
        final lowerTrimmed = trimmed.toLowerCase();
        final mapped = rows
            .map(_mapToMessage)
            .where(
          (m) =>
              !m.content.startsWith('[E2EE:') &&
                  m.searchableText?.toLowerCase().contains(lowerTrimmed) ==
                      true,
        );
        final filtered = <Message>[];
        final cutoffCache = <String, DateTime?>{};
        for (final m in mapped) {
          if (!cutoffCache.containsKey(m.roomId)) {
            final meta = await getRoomHistoryClearedMeta(m.roomId);
            cutoffCache[m.roomId] = meta.isKnown
                ? meta.historyClearedAt?.toUtc()
                : _unknownCutoff;
          }
          final cutoff = cutoffCache[m.roomId];
          if (cutoff != null && !m.createdAt.toUtc().isAfter(cutoff)) {
            continue;
          }
          filtered.add(m);
        }
        return filtered;
      }
    } catch (e, st) {
      _logger.w(
        'Gagal melakukan pencarian pesan lintas-chat: $e',
        error: e,
        stackTrace: st,
      );
      return [];
    }
  }

  // ── Helper Pemetaan Model ↔ SQLite ─────────────────────────

  Map<String, dynamic> _messageToMap(Message m) {
    return {
      'id': m.id,
      'room_id': m.roomId,
      'sender_id': m.senderId,
      'content': m.content,
      'media_url': m.mediaUrl,
      'msg_type': m.type.name,
      'is_view_once': m.isViewOnce ? 1 : 0,
      'is_opened': m.isOpened ? 1 : 0,
      'opened_at': m.openedAt?.toIso8601String(),
      'reply_to_id': m.replyToId,
      'is_deleted': m.isDeleted ? 1 : 0,
      'is_silent_deleted': m.isSilentDeleted ? 1 : 0,
      'auto_delete_at': m.autoDeleteAt?.toUtc().toIso8601String(),
      'edited_at': m.editedAt?.toUtc().toIso8601String(),
      'reactions': jsonEncode(m.reactions),
      'created_at': m.createdAt.toUtc().toIso8601String(),
      'updated_at': m.updatedAt.toUtc().toIso8601String(),
      'is_encrypted': m.isEncrypted ? 1 : 0,
      'encryption_version': m.encryptionVersion,
      'is_control_event': m.isControlEvent ? 1 : 0,
      'is_forwarded': m.isForwarded ? 1 : 0,
    };
  }

  Message _mapToMessage(Map<String, dynamic> row) {
    MessageType mType = MessageType.text;
    final typeStr = row['msg_type'] as String?;
    if (typeStr != null) {
      mType = MessageType.values.firstWhere(
        (e) => e.name == typeStr,
        orElse: () => MessageType.text,
      );
    }

    Map<String, List<String>> parsedReactions = {};
    final rawReactions = row['reactions'];
    if (rawReactions is String && rawReactions.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawReactions);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            if (value is List) {
              parsedReactions[key.toString()] = value
                  .map((e) => e.toString())
                  .toList();
            }
          });
        }
      } catch (_) {}
    }

    return Message(
      id: row['id']?.toString() ?? '',
      roomId: row['room_id']?.toString() ?? '',
      senderId: row['sender_id']?.toString() ?? '',
      content: row['content'] as String? ?? '',
      mediaUrl: row['media_url'] as String?,
      type: mType,
      isViewOnce: (row['is_view_once'] as int? ?? 0) == 1,
      isOpened: (row['is_opened'] as int? ?? 0) == 1,
      openedAt: row['opened_at'] != null
          ? DateTime.tryParse(row['opened_at'].toString())
          : null,
      replyToId: row['reply_to_id']?.toString(),
      isDeleted: (row['is_deleted'] as int? ?? 0) == 1,
      isSilentDeleted: (row['is_silent_deleted'] as int? ?? 0) == 1,
      autoDeleteAt: row['auto_delete_at'] != null
          ? DateTime.tryParse(row['auto_delete_at'].toString())?.toUtc()
          : null,
      editedAt: row['edited_at'] != null
          ? DateTime.tryParse(row['edited_at'].toString())
          : null,
      reactions: parsedReactions,
      createdAt: row['created_at'] != null
          ? (DateTime.tryParse(row['created_at'].toString()) ?? DateTime.now())
              .toUtc()
          : DateTime.now().toUtc(),
      updatedAt: row['updated_at'] != null
          ? (DateTime.tryParse(row['updated_at'].toString()) ?? DateTime.now())
              .toUtc()
          : DateTime.now().toUtc(),
      isEncrypted: (row['is_encrypted'] as int? ?? 0) == 1,
      encryptionVersion: (row['encryption_version'] as int? ?? 0),
      isControlEvent: (row['is_control_event'] as int? ?? 0) == 1,
      isForwarded: (row['is_forwarded'] as int? ?? 0) == 1,
      isSending: false,
    );
  }

  /// Mengambil daftar balasan lokal menggunakan indeks `idx_local_messages_reply_to_id`.
  Future<List<Message>> getRepliesForMessage(
    String roomId,
    String parentMessageId,
  ) async {
    final db = await database;
    final rows = await db.query(
      _tableName,
      where: 'room_id = ? AND reply_to_id = ? AND is_deleted = 0',
      whereArgs: [roomId, parentMessageId],
      orderBy: 'created_at ASC',
    );
    return rows.map(_mapToMessage).toList();
  }

  Future<void> _ensurePendingV2ControlEventsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_pendingV2ControlTableName (
        control_message_id TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        target_id TEXT NOT NULL,
        actor_user_id TEXT NOT NULL,
        raw_json TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_pending_v2_ctrl_room_target
      ON $_pendingV2ControlTableName (room_id, target_id)
    ''');
  }

  /// Menyimpan event kontrol *append-only* v2 yang tiba sebelum pesan target
  /// secara durable agar tidak hilang bila aplikasi crash sebelum target termuat.
  /// Error tulis sengaja tidak ditelan supaya koordinator menahan `ack`.
  Future<void> savePendingV2ControlEvent({
    required String controlMessageId,
    required String roomId,
    required String targetId,
    required String actorUserId,
    required String rawJson,
    int? createdAtMs,
  }) async {
    final db = await database;
    await _ensurePendingV2ControlEventsTable(db);
    await db.insert(_pendingV2ControlTableName, {
        'control_message_id': controlMessageId,
        'room_id': roomId,
        'target_id': targetId,
        'actor_user_id': actorUserId,
        'raw_json': rawJson,
        'created_at_ms':
            createdAtMs ?? DateTime.now().toUtc().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<
      List<
          ({
            String controlMessageId,
            String roomId,
            String targetId,
            String actorUserId,
            String rawJson,
      })
    >
  >
  getPendingV2ControlEventsForTarget({
    required String roomId,
    required String targetId,
  }) async {
    final db = await database;
    await _ensurePendingV2ControlEventsTable(db);
    final rows = await db.query(
      _pendingV2ControlTableName,
      where: 'room_id = ? AND target_id = ?',
      whereArgs: [roomId, targetId],
      orderBy: 'created_at_ms ASC',
    );
    return rows
        .map(
          (r) => (
            controlMessageId: r['control_message_id']?.toString() ?? '',
            roomId: r['room_id']?.toString() ?? '',
            targetId: r['target_id']?.toString() ?? '',
            actorUserId: r['actor_user_id']?.toString() ?? '',
            rawJson: r['raw_json']?.toString() ?? '',
          ),
        )
        .where((e) => e.controlMessageId.isNotEmpty)
        .toList(growable: false);
  }

  Future<void> deletePendingV2ControlEvent(String controlMessageId) async {
    final db = await database;
    await _ensurePendingV2ControlEventsTable(db);
    await db.delete(
      _pendingV2ControlTableName,
      where: 'control_message_id = ?',
      whereArgs: [controlMessageId],
    );
  }

  static const String _outboundControlResendTableName =
      'outbound_v2_control_resend_meta';

  Future<void> _ensureOutboundControlResendTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_outboundControlResendTableName (
        control_msg_id TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        target_id TEXT NOT NULL,
        payload_json TEXT,
        created_at TEXT NOT NULL
      )
    ''');
  }

  /// Menyimpan metadata kontrol keluar lokal (TANPA materi kunci rahasia SKDM)
  /// agar permintaan kirim ulang pada kontrol v2 yang gagal permanen di sisi
  /// penerima dapat dipenuhi secara idempoten oleh pengirim asli.
  Future<void> saveOutboundControlResendMeta({
    required String controlMsgId,
    required String roomId,
    required String kind,
    required String targetId,
    String? payloadJson,
    DateTime? createdAtUtc,
  }) async {
    if (controlMsgId.isEmpty || roomId.isEmpty || targetId.isEmpty) return;
    final db = await database;
    await _ensureOutboundControlResendTable(db);
    await db.insert(_outboundControlResendTableName, {
        'control_msg_id': controlMsgId,
        'room_id': roomId,
        'kind': kind,
        'target_id': targetId,
        'payload_json': kind == 'skdm' ? null : payloadJson,
        'created_at': (createdAtUtc ?? DateTime.now().toUtc())
            .toUtc()
            .toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<
      ({
        String controlMsgId,
        String roomId,
        String kind,
        String targetId,
        String? payloadJson,
    })?
  >
  getOutboundControlResendMeta(String controlMsgId) async {
    if (controlMsgId.isEmpty) return null;
    final db = await database;
    await _ensureOutboundControlResendTable(db);
    final rows = await db.query(
      _outboundControlResendTableName,
      where: 'control_msg_id = ?',
      whereArgs: [controlMsgId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    final id = r['control_msg_id']?.toString() ?? '';
    final roomId = r['room_id']?.toString() ?? '';
    final kind = r['kind']?.toString() ?? '';
    final targetId = r['target_id']?.toString() ?? '';
    if (id.isEmpty || roomId.isEmpty || kind.isEmpty || targetId.isEmpty) {
      return null;
    }
    return (
      controlMsgId: id,
      roomId: roomId,
      kind: kind,
      targetId: targetId,
      payloadJson: r['payload_json'] as String?,
    );
  }

  static const String _fulfilledOutboundControlResendTableName =
      'fulfilled_outbound_control_resends';

  Future<void> _ensureFulfilledOutboundControlResendTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_fulfilledOutboundControlResendTableName (
        control_msg_id TEXT PRIMARY KEY,
        fulfilled_at TEXT NOT NULL
      )
    ''');
  }

  /// Mengecek secara persisten (lintas restart aplikasi) apakah permintaan
  /// kirim ulang untuk `controlMsgId` sudah pernah dipenuhi oleh perangkat ini.
  Future<bool> hasFulfilledOutboundControlResend(String controlMsgId) async {
    if (controlMsgId.isEmpty) return false;
    final db = await database;
    await _ensureFulfilledOutboundControlResendTable(db);
    final rows = await db.query(
      _fulfilledOutboundControlResendTableName,
      columns: ['control_msg_id'],
      where: 'control_msg_id = ?',
      whereArgs: [controlMsgId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Mencatat secara persisten bahwa permintaan kirim ulang untuk
  /// `controlMsgId` telah dipenuhi (mencegah duplikasi pasca restart).
  Future<void> markOutboundControlResendFulfilled(
    String controlMsgId, {
    DateTime? fulfilledAtUtc,
  }) async {
    if (controlMsgId.isEmpty) return;
    final db = await database;
    await _ensureFulfilledOutboundControlResendTable(db);
    await db.insert(_fulfilledOutboundControlResendTableName, {
        'control_msg_id': controlMsgId,
        'fulfilled_at': (fulfilledAtUtc ?? DateTime.now().toUtc())
            .toUtc()
            .toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static const String _outboundControlResendRequestsTableName =
      'outbound_control_resend_requests';

  Future<void> _ensureOutboundControlResendRequestsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_outboundControlResendRequestsTableName (
        request_msg_id TEXT PRIMARY KEY,
        control_msg_id TEXT NOT NULL,
        status TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
  }

  /// Membaca state idempoten per-permintaan (`in_progress` | `control_sent` |
  /// `completed`) secara strict; error DB dilempar ke pemanggil (fail-closed).
  Future<
      ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
    })?
  >
  getOutboundControlResendRequestState(String requestMsgId) async {
    if (requestMsgId.isEmpty) return null;
    final db = await database;
    await _ensureOutboundControlResendRequestsTable(db);
    final rows = await db.query(
      _outboundControlResendRequestsTableName,
      where: 'request_msg_id = ?',
      whereArgs: [requestMsgId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    final reqId = r['request_msg_id']?.toString() ?? '';
    final ctrlId = r['control_msg_id']?.toString() ?? '';
    final status = r['status']?.toString() ?? '';
    final updatedRaw = r['updated_at']?.toString() ?? '';
    if (reqId.isEmpty || ctrlId.isEmpty || status.isEmpty) return null;
    return (
      requestMsgId: reqId,
      controlMsgId: ctrlId,
      status: status,
      updatedAtUtc:
          DateTime.tryParse(updatedRaw)?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  /// Menyimpan/memperbarui state idempoten per-permintaan secara strict.
  Future<void> upsertOutboundControlResendRequestState({
    required String requestMsgId,
    required String controlMsgId,
    required String status,
    DateTime? updatedAtUtc,
  }) async {
    if (requestMsgId.isEmpty || controlMsgId.isEmpty || status.isEmpty) {
      throw ArgumentError('Parameter state kirim ulang kontrol tidak valid.');
    }
    final db = await database;
    await _ensureOutboundControlResendRequestsTable(db);
    await db.insert(_outboundControlResendRequestsTableName, {
        'request_msg_id': requestMsgId,
        'control_msg_id': controlMsgId,
        'status': status,
        'updated_at': (updatedAtUtc ?? DateTime.now().toUtc())
            .toUtc()
            .toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Menghapus baris state idempoten saat pengiriman kontrol gagal (non-terminal).
  Future<void> deleteOutboundControlResendRequestState(
    String requestMsgId,
  ) async {
    if (requestMsgId.isEmpty) return;
    final db = await database;
    await _ensureOutboundControlResendRequestsTable(db);
    await db.delete(
      _outboundControlResendRequestsTableName,
      where: 'request_msg_id = ?',
      whereArgs: [requestMsgId],
    );
  }

  /// Mengecek apakah balasan keluar kita yang mengutip `replyToId` sudah
  /// tersimpan di DB lokal sejak `sinceUtc` (deduplikasi pasca-crash).
  /// Bila [expectedContent] diisi, isi balasan wajib cocok persis agar balasan
  /// biasa/berbeda tidak menekan balasan pemulihan yang diminta.
  Future<bool> hasOutboundReplyToMessageSince({
    required String roomId,
    required String replyToId,
    required String senderId,
    required DateTime sinceUtc,
    String? expectedContent,
  }) async {
    if (roomId.isEmpty || replyToId.isEmpty || senderId.isEmpty) return false;
    final db = await database;
    final whereParts = <String>[
      'room_id = ?',
      'reply_to_id = ?',
      'sender_id = ?',
      'is_deleted = 0',
      'is_silent_deleted = 0',
      'created_at >= ?',
    ];
    final whereArgs = <Object?>[
      roomId,
      replyToId,
      senderId,
      sinceUtc.toUtc().toIso8601String(),
    ];
    if (expectedContent != null) {
      whereParts.add('content = ?');
      whereArgs.add(expectedContent);
    }
    final rows = await db.query(
      _tableName,
      columns: ['id'],
      where: whereParts.join(' AND '),
      whereArgs: whereArgs,
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Klasifikasi satu baris lokal untuk bukti retroaktif / manual cleanup:
  /// terbaca, tak terbaca (sentinel/ciphertext), atau bukan riwayat pengguna.
  static ({bool readable, bool unreadable}) classifyLocalRowForCleanSlate({
    required String? content,
    required String? msgType,
    required String? mediaUrl,
  }) {
    final type = msgType ?? 'text';
    if (type == 'system') return (readable: false, unreadable: false);
    final text = (content ?? '').trim();
    if (E2eeSentinelPresenter.isSentinel(text) ||
        text.startsWith('[E2EE:') ||
        text.startsWith('{"v":') ||
        text.startsWith('{"e2ee":') ||
        text == 'Pesan tidak dapat dibaca' ||
        text == 'Pesan tidak dapat dipulihkan' ||
        text == 'Memulihkan kunci pesan...') {
      return (readable: false, unreadable: true);
    }
    final hasMedia =
        (mediaUrl != null && mediaUrl.trim().isNotEmpty) ||
        type == 'image' ||
        type == 'video' ||
        type == 'voice' ||
        type == 'file' ||
        type == 'location';
    // Media ber-content kosong tetap riwayat terbaca (C27 / R10): jangan
    // dilewati hitungan bukti hanya karena caption/content kosong.
    if (text.isNotEmpty || hasMedia) {
      return (readable: true, unreadable: false);
    }
    return (readable: false, unreadable: false);
  }

  /// Menghitung pesan lokal terbaca (non-sentinel, non-ciphertext, non-kontrol,
  /// non-terhapus, termasuk media ber-content kosong) bertimestamp
  /// `<= cutoffUtc` untuk syarat bukti retroaktif (C27 / R10).
  Future<int> countReadableNonSentinelMessagesUpTo(DateTime cutoffUtc) async {
    try {
      final db = await database;
      final cutoffIso = cutoffUtc.toUtc().toIso8601String();
      final rows = await db.query(
        _tableName,
        columns: ['content', 'msg_type', 'media_url'],
        where:
            'is_deleted = 0 AND is_silent_deleted = 0 AND is_control_event = 0 AND created_at <= ?',
        whereArgs: [cutoffIso],
      );
      var count = 0;
      for (final row in rows) {
        final c = classifyLocalRowForCleanSlate(
          content: row['content'] as String?,
          msgType: row['msg_type'] as String?,
          mediaUrl: row['media_url'] as String?,
        );
        if (c.readable) count++;
      }
      return count;
    } catch (_) {
      // Fail-closed: bila gagal membaca, jangan mengklaim 0 pesan terbaca.
      return 1;
    }
  }

  /// Deteksi riwayat kotor pra-cutoff dari pesan lokal DAN ringkasan room
  /// (C27 / R10). Error baca = [DirtyHistoryDetection.unknown]: pemanggil
  /// DILARANG menandai evaluasi retroaktif selesai permanen.
  Future<DirtyHistoryDetection> detectDirtyPreCutoffHistory(
    DateTime? cutoffUtc,
  ) async {
    try {
      final db = await database;
      final rows = await db.query(
        _tableName,
        columns: ['content', 'msg_type', 'media_url', 'created_at'],
        where:
            'is_deleted = 0 AND is_silent_deleted = 0 AND is_control_event = 0',
      );
      for (final row in rows) {
        final c = classifyLocalRowForCleanSlate(
          content: row['content'] as String?,
          msgType: row['msg_type'] as String?,
          mediaUrl: row['media_url'] as String?,
        );
        if (!c.readable && !c.unreadable) continue;
        final tsRaw = row['created_at'] as String?;
        final ts = tsRaw != null ? DateTime.tryParse(tsRaw)?.toUtc() : null;
        if (c.unreadable) {
          // Sentinel pra-cutoff = kotor; sentinel pasca-cutoff adalah
          // sentinel jujur pesan baru dan bukan bukti perangkat kotor.
          if (cutoffUtc == null) return DirtyHistoryDetection.dirty;
          if (ts == null) return DirtyHistoryDetection.unknown;
          if (!ts.isAfter(cutoffUtc.toUtc())) {
            return DirtyHistoryDetection.dirty;
          }
          continue;
        }
        if (cutoffUtc != null && ts != null && !ts.isAfter(cutoffUtc.toUtc())) {
          return DirtyHistoryDetection.dirty;
        }
        if (cutoffUtc != null && ts == null) {
          return DirtyHistoryDetection.unknown;
        }
      }
      final summaryRows = await db.query(
        _roomsCacheTableName,
        columns: ['raw_json'],
      );
      for (final row in summaryRows) {
        final raw = row['raw_json'] as String?;
        if (raw == null || raw.isEmpty) continue;
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return DirtyHistoryDetection.unknown;
        final preview = (decoded['lastMessage'] as String? ?? '').trim();
        final tsRaw = decoded['timestamp'] as String?;
        final ts = tsRaw != null ? DateTime.tryParse(tsRaw)?.toUtc() : null;
        final unreadablePreview =
            preview.isNotEmpty &&
            (E2eeSentinelPresenter.isSentinel(preview) ||
                preview.contains('Pesan tidak dapat dibaca') ||
                preview.contains('Pesan tidak dapat dipulihkan') ||
                preview.contains('Memulihkan kunci pesan'));
        if (unreadablePreview) {
          // Ringkasan pasca-cutoff adalah sentinel jujur pesan baru,
          // bukan kotor (C27). Tanpa timestamp tak terbukti: unknown.
          if (cutoffUtc == null) return DirtyHistoryDetection.dirty;
          if (ts == null) return DirtyHistoryDetection.unknown;
          if (!ts.isAfter(cutoffUtc.toUtc())) {
            return DirtyHistoryDetection.dirty;
          }
          continue;
        }
        if (cutoffUtc != null &&
            ts != null &&
            !ts.isAfter(cutoffUtc.toUtc()) &&
            preview.isNotEmpty &&
            preview != 'Mulai percakapan...') {
          return DirtyHistoryDetection.dirty;
        }
      }
      return DirtyHistoryDetection.clean;
    } catch (_) {
      return DirtyHistoryDetection.unknown;
    }
  }

  /// Kompatibilitas pemanggil lama: error baca TIDAK lagi diklaim bersih.
  Future<bool> hasAnyUndecryptableOrPreCutoffRoomSummary(
    DateTime? cutoffUtc,
  ) async {
    return await detectDirtyPreCutoffHistory(cutoffUtc) !=
        DirtyHistoryDetection.clean;
  }

  /// Daftar pesan lokal tak terbaca pra-cutoff saja untuk pembersihan
  /// manual C29: sentinel pasca-cutoff tidak pernah masuk daftar, dan
  /// [limit] diterapkan SESUDAH filter tak-terbaca+cutoff (paginasi
  /// batch sampai terkumpul [limit] atau baris habis), bukan memotong
  /// 5000 baris pertama apa pun isinya.
  Future<List<({String id, String roomId, DateTime? createdAt})>>
  listUnreadableLocalMessages({
    required DateTime cutoffUtc,
    int limit = 5000,
  }) async {
    final db = await database;
    final (cutoffWhere, cutoffArgs) = _instantWhere(
      'created_at',
      '<=',
      cutoffUtc,
    );
    final refs = <({String id, String roomId, DateTime? createdAt})>[];
    const batchSize = 1000;
    var offset = 0;
    while (refs.length < limit) {
      final rows = await db.query(
        _tableName,
        columns: [
          'id',
          'room_id',
          'content',
          'msg_type',
          'media_url',
          'created_at',
        ],
        where:
            'is_deleted = 0 AND is_silent_deleted = 0 AND '
            'is_control_event = 0 AND $cutoffWhere',
        whereArgs: cutoffArgs,
        orderBy: _instantOrderBy('created_at', descending: false),
        limit: batchSize,
        offset: offset,
      );
      if (rows.isEmpty) break;
      offset += rows.length;
      for (final row in rows) {
        final c = classifyLocalRowForCleanSlate(
          content: row['content'] as String?,
          msgType: row['msg_type'] as String?,
          mediaUrl: row['media_url'] as String?,
        );
        if (!c.unreadable) continue;
        final id = row['id'] as String? ?? '';
        final roomId = row['room_id'] as String? ?? '';
        if (id.isEmpty || roomId.isEmpty) continue;
        final tsRaw = row['created_at'] as String?;
        final createdAt = tsRaw != null
            ? DateTime.tryParse(tsRaw)?.toUtc()
            : null;
        // Pertahanan kedua di Dart: timestamp korup/pasca-cutoff yang
        // lolos ekspresi SQL tidak pernah masuk daftar manual.
        if (createdAt == null || createdAt.isAfter(cutoffUtc.toUtc())) {
          continue;
        }
        refs.add((id: id, roomId: roomId, createdAt: createdAt));
        if (refs.length >= limit) break;
      }
      if (rows.length < batchSize) break;
    }
    return refs;
  }

  /// Menghapus baris lokal berdasarkan ID persis (manual cleanup C29).
  Future<void> deleteLocalMessagesByIds(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      for (var i = 0; i < ids.length; i += _sqlInChunkSize) {
        final chunk = ids.sublist(
          i,
          (i + _sqlInChunkSize > ids.length) ? ids.length : i + _sqlInChunkSize,
        );
        final placeholders = List.filled(chunk.length, '?').join(',');
        if (_ftsAvailable) {
          await _deleteFtsByMessageIds(txn, chunk);
        }
        await txn.delete(
          _tableName,
          where: 'id IN ($placeholders)',
          whereArgs: chunk,
        );
      }
    });
  }

  /// Membersihkan pratinjau ringkasan room hanya bila pratinjau itu sendiri
  /// tak terbaca; unread/timestamp riwayat terbaca tidak disentuh (C29).
  Future<void> clearUnreadableRoomSummaryPreview(
    String roomId, {
    DateTime? cutoffUtc,
  }) async {
    try {
      final db = await database;
      final rows = await db.query(
        _roomsCacheTableName,
        columns: ['raw_json'],
        where: 'room_id = ?',
        whereArgs: [roomId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final raw = rows.first['raw_json'] as String?;
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final preview = (decoded['lastMessage'] as String? ?? '').trim();
      final unreadablePreview =
          preview.isNotEmpty &&
          (E2eeSentinelPresenter.isSentinel(preview) ||
              preview.contains('Pesan tidak dapat dibaca') ||
              preview.contains('Pesan tidak dapat dipulihkan') ||
              preview.contains('Memulihkan kunci pesan'));
      if (!unreadablePreview) return;
      if (cutoffUtc != null) {
        // Pratinjau sentinel pasca-cutoff adalah pesan baru jujur:
        // jangan dibersihkan manual cleanup (C29).
        final tsRaw = decoded['timestamp'] as String?;
        final ts = tsRaw != null ? DateTime.tryParse(tsRaw)?.toUtc() : null;
        if (ts == null || ts.isAfter(cutoffUtc.toUtc())) return;
      }
      decoded['lastMessage'] = '';
      decoded['last_message'] = '';
      await db.update(
        _roomsCacheTableName,
        {'raw_json': jsonEncode(decoded)},
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    } catch (e) {
      _logger.w('Gagal membersihkan pratinjau tak terbaca ($roomId): $e');
      rethrow;
    }
  }
}
