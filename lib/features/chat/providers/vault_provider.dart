import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../../core/widgets/bubbles/bubble_media_helper.dart';
import '../../../data/models/message_model.dart';
import '../../../data/models/vault_item.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../data/services/aegis_stream_cipher_service.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/local_vault_database.dart';
import '../../auth/providers/auth_provider.dart';

final vaultRepositoryProvider = Provider<VaultRepository>((ref) {
  final space = ref.watch(authProvider.select((s) => s.vaultSpace));
  final userId = ref.watch(authProvider.select((s) => s.user?.id));
  return VaultRepository(
    LocalVaultDatabase.instance,
    space: space,
    userId: userId,
  );
});

final vaultFilterProvider = StateProvider<VaultFileType?>((ref) => null);

/// Mengelola status kunci PIN pada layar Brankas Berkas (default: aktif),
/// terscope penuh per-UID (T-E3-3).
class VaultPinLockNotifier extends StateNotifier<bool> {
  static const String prefKey = 'mekaar_vault_pin_lock_enabled';

  static String scopedPrefKey(String? userId) {
    final clean = userId?.trim();
    if (clean == null || clean.isEmpty) return prefKey;
    return '${prefKey}_$clean';
  }

  final SharedPreferences? _prefs;
  final String? _userId;
  bool Function()? _isPerSessionOnly;
  late final Future<void> initialized;

  void attachPerSessionGuard(bool Function() guard) {
    _isPerSessionOnly = guard;
  }

  VaultPinLockNotifier([this._prefs, String? userId])
      : _userId = userId,
        super(true) {
    final key = scopedPrefKey(_userId);
    if (_prefs != null) {
      state = _prefs.getBool(key) ?? true;
      initialized = Future.value();
    } else {
      initialized = _load();
    }
  }

  Future<void> reload() => _load();

  Future<void> _load() async {
    try {
      final prefs = _prefs ?? await SharedPreferences.getInstance();
      final saved = prefs.getBool(scopedPrefKey(_userId)) ?? true;
      if (mounted) state = saved;
    } catch (_) {}
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    if (_isPerSessionOnly?.call() ?? false) return;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setBool(scopedPrefKey(_userId), enabled);
  }
}

final vaultPinLockEnabledProvider =
    StateNotifierProvider<VaultPinLockNotifier, bool>((ref) {
  final userId = ref.watch(authProvider.select((s) => s.user?.id));
  return VaultPinLockNotifier(null, userId)
    ..attachPerSessionGuard(() => ref.read(authProvider).isDecoyActive);
});

final vaultItemsProvider =
    StateNotifierProvider<VaultNotifier, AsyncValue<List<VaultItem>>>((ref) {
  ref.watch(authProvider.select((s) => s.unlockMode));
  final repo = ref.watch(vaultRepositoryProvider);
  final filter = ref.watch(vaultFilterProvider);
  return VaultNotifier(repo, filter);
});

class VaultRepository {
  final LocalVaultDatabase _db;
  final Directory? _customVaultDir;
  final VaultSpace? _space;
  final String? _userId;

  VaultRepository(
    this._db, {
    Directory? vaultDir,
    VaultSpace? space,
    String? userId,
  })  : _customVaultDir = vaultDir,
        _space = space,
        _userId = userId;

  /// Mendapatkan direktori privat terisolasi untuk brankas berkas sesuai UID & ruang PIN.
  Future<Directory> _getVaultDirectory() async {
    final customDir = _customVaultDir;
    if (customDir != null) {
      if (!await customDir.exists()) {
        await customDir.create(recursive: true);
      }
      return customDir;
    }
    final appDocDir = await getApplicationDocumentsDirectory();
    final effectiveSpace = _space ?? _db.activeSpace;
    final vaultDir = Directory(
      LocalVaultDatabase.scopedVaultFilesPath(
        appDocDir.path,
        effectiveSpace,
        _userId ?? _db.activeUserId,
      ),
    );
    if (!await vaultDir.exists()) {
      await vaultDir.create(recursive: true);
    }
    return vaultDir;
  }

  /// Menyimpan berkas fisik ke direktori terisolasi brankas dengan enkripsi streaming (Aegis Vault).
  /// Jika kunci slot aktif tersedia, berkas dienkripsi per-chunk 64KB (XChaCha20-Poly1305) menjadi `.aegis`.
  /// Opsional memusnahkan berkas sumber secara forensik (`deleteSource: true`) jika berasal dari cache sementara.
  Future<VaultItem> saveMediaToVault({
    required File sourceFile,
    required String originalMessageId,
    String? customFileName,
    VaultFileType? fileType,
    String? senderName,
    String? senderId,
    String? roomId,
    String? mimeType,
    BigInt? keySlotId,
    bool deleteSource = false,
  }) async {
    if (!await sourceFile.exists()) {
      throw Exception('Berkas sumber tidak ditemukan pada perangkat.');
    }

    final vaultDir = await _getVaultDirectory();
    final rawName = customFileName ??
        sourceFile.path.split(RegExp(r'[/\\]')).last;
    final sanitizedName = rawName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final uniquePrefix = DateTime.now().millisecondsSinceEpoch;

    final effectiveSlotId = keySlotId ?? DatabaseKeyService.instance.activeVaultKeySlotId;
    if (effectiveSlotId == null) {
      throw StateError(
        'Kunci enkripsi brankas tidak aktif. Buka kembali brankas dengan PIN Anda.',
      );
    }

    // Modus Aman Aegis: Enkripsi Streaming per-chunk 64KB ke wadah biner .aegis
    final targetPath = '${vaultDir.path}/${uniquePrefix}_$sanitizedName.aegis';
    final encWritten = await AegisStreamCipherService.instance.encryptFileStream(
      srcPath: sourceFile.path,
      dstPath: targetPath,
      keySlotId: effectiveSlotId,
    );
    final size = encWritten.toInt();

    if (deleteSource) {
      try {
        await AegisShredderService.instance.shredFile(sourceFile.path);
      } catch (_) {}
    }

    final resolvedType = fileType ??
        VaultFileType.fromFileNameOrMime(sanitizedName, mimeType: mimeType);

    final item = VaultItem(
      id: const Uuid().v4(),
      originalMessageId: originalMessageId,
      fileName: sanitizedName,
      fileType: resolvedType,
      localPath: targetPath,
      fileSizeBytes: size,
      mimeType: mimeType,
      senderName: senderName,
      senderId: senderId,
      roomId: roomId,
      savedAt: DateTime.now(),
    );

    await _db.insertItem(item);
    return item;
  }

  /// Mendekripsi berkas brankas (.aegis) ke file sementara di sandbox cache untuk ditampilkan.
  /// Jika berkas tidak berakhiran .aegis (file legacy), langsung mengembalikan file fisik aslinya.
  Future<File> getDecryptedMedia(VaultItem item, {BigInt? keySlotId}) async {
    final file = File(item.localPath);
    if (!item.localPath.endsWith('.aegis')) {
      return file;
    }

    final effectiveSlotId = keySlotId ?? DatabaseKeyService.instance.activeVaultKeySlotId;
    if (effectiveSlotId == null) {
      throw StateError('Brankas terkunci: Kunci dekripsi tidak tersedia di memori RAM');
    }

    final hasExt = item.fileName.contains('.') && !item.fileName.endsWith('.');
    final ext = hasExt ? item.fileName.split('.').last : 'tmp';

    return await AegisStreamCipherService.instance.decryptToTempFile(
      encryptedPath: item.localPath,
      keySlotId: effectiveSlotId,
      fileExtension: ext,
      preferredFileName: item.fileName,
    );
  }

  /// Memperbaiki record brankas lama berawalan `decrypted_` secara malas (*lazy*)
  /// dengan menurunkan nama, tipe, dan MIME type dari pesan asal via [originalMessageId]
  /// tanpa menulis ulang berkas fisik `.aegis`.
  Future<int> repairLegacyDecryptedItems({
    Future<Message?> Function(String messageId)? messageLookup,
  }) async {
    final allItems = await _db.getItems();
    final lookup = messageLookup ?? LocalMessageDatabase.instance.getMessage;
    int repairedCount = 0;

    for (final item in allItems) {
      if (!item.fileName.startsWith('decrypted_')) continue;
      final originalMessageId = item.originalMessageId;
      if (originalMessageId == null || originalMessageId.isEmpty) continue;

      try {
        final originMessage = await lookup(originalMessageId);
        if (originMessage == null) continue;

        final resolved = resolveVaultMetadataForMessage(
          originMessage,
          senderName: item.senderName ?? '',
          savedAt: item.savedAt,
        );
        final updatedItem = item.copyWith(
          fileName: resolved.fileName,
          fileType: resolved.fileType,
          mimeType: resolved.mimeType,
        );
        await _db.insertItem(updatedItem);
        repairedCount++;
      } catch (_) {}
    }

    return repairedCount;
  }

  /// Mengambil daftar item brankas.
  Future<List<VaultItem>> getVaultItems({
    VaultFileType? filter,
    String? query,
  }) async {
    return await _db.getItems(filter: filter, query: query);
  }

  /// Menghapus item dari database dan menghapus berkas fisik dari storage.
  Future<bool> deleteVaultItem(String id) async {
    final item = await _db.getItemById(id);
    if (item != null) {
      try {
        await AegisShredderService.instance.shredFile(item.localPath);
      } catch (_) {}
    }
    final deletedCount = await _db.deleteItem(id);
    return deletedCount > 0;
  }

  /// Menghitung jumlah berkas di brankas.
  Future<int> countItems({VaultFileType? filter}) async {
    return await _db.countItems(filter: filter);
  }
}

class VaultNotifier extends StateNotifier<AsyncValue<List<VaultItem>>> {
  final VaultRepository _repo;
  final VaultFileType? _filter;
  String _searchQuery = '';
  bool _hasRunLegacyRepair = false;

  VaultNotifier(this._repo, this._filter) : super(const AsyncValue.loading()) {
    loadItems();
  }

  Future<void> loadItems({String? query}) async {
    if (query != null) _searchQuery = query;
    state = const AsyncValue.loading();
    try {
      if (!_hasRunLegacyRepair) {
        _hasRunLegacyRepair = true;
        try {
          await _repo.repairLegacyDecryptedItems();
        } catch (_) {}
      }
      final items = await _repo.getVaultItems(
        filter: _filter,
        query: _searchQuery,
      );
      state = AsyncValue.data(items);
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<bool> deleteItem(String id) async {
    final success = await _repo.deleteVaultItem(id);
    if (success) {
      state.whenData((items) {
        state = AsyncValue.data(items.where((i) => i.id != id).toList());
      });
    }
    return success;
  }

  Future<void> refresh() async {
    await loadItems();
  }
}
