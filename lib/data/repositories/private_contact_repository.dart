import 'dart:async';
import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/storage/mekaar_secure_storage.dart';
import '../services/push_notification_service.dart';

final privateContactRepositoryProvider =
    Provider<PrivateContactRepository>((ref) {
  return PrivateContactRepository();
});

class PrivateContactRepository {
  final FlutterSecureStorage _secureStorage;

  static const String _legacyPasscodeKey = 'mekaar_private_vault_passcode_hash';
  static const String _legacySaltKey = 'mekaar_private_vault_salt';
  static const String _legacyFailedAttemptsKey = 'mekaar_vault_failed_attempts';
  static const String _legacyLockedUntilKey = 'mekaar_vault_locked_until';
  static const String _legacyPasscodeClearedFlag =
      'mekaar_legacy_vault_passcode_cleared_v1';
  static const String _hiddenRoomsKey = 'mekaar_private_vault_hidden_rooms';
  static const String _hiddenContactsKey = 'mekaar_private_vault_hidden_contacts';
  static const String _contactSlotsKey = 'mekaar_private_vault_contact_slots_v1';
  static const String legacyVaultedHarvestedPrefixV1 =
      'mekaar_is_vaulted_harvested_v1_';
  static const String _isVaultedHarvestedPrefix =
      'mekaar_is_vaulted_harvested_v2_';
  static const String _legacySlotNamePrefix = 'mekaar_vault_slot_name_';
  static const String _legacyActiveSlotsKey = 'mekaar_vault_active_slots_list';

  Set<String>? _cachedHiddenContactUserIds;
  Set<String>? _cachedHiddenRoomIds;
  bool _isHiddenRoomsLoaded = false;
  bool _isHiddenContactsLoaded = false;
  bool _roomsLoadError = false;
  bool _contactsLoadError = false;
  bool _isNativeVaultSynced = false;

  /// `true` hanya ketika daftar ruang DAN daftar kontak vault sama-sama selesai
  /// dimuat dari penyimpanan aman tanpa error.
  bool get isVaultCacheReady =>
      _isHiddenRoomsLoaded &&
      _isHiddenContactsLoaded &&
      !_roomsLoadError &&
      !_contactsLoadError;

  bool get hasStorageLoadError => _roomsLoadError || _contactsLoadError;

  /// `true` hanya sesudah sinkronisasi vault ke native berhasil dengan kedua
  /// daftar non-null pada sesi saat ini.
  bool get isNativeVaultSynced => _isNativeVaultSynced;

  PrivateContactRepository({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? MekaarSecureStorage.instance;

  /// Membersihkan kunci passcode vault lama sekali jalan agar tidak tertinggal.
  Future<void> clearLegacyPasscodeStorageOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_legacyPasscodeClearedFlag) == true) return;
      for (final key in [
        _legacyPasscodeKey,
        '${_legacyPasscodeKey}_2',
        '${_legacyPasscodeKey}_3',
        _legacySaltKey,
        '${_legacySaltKey}_2',
        '${_legacySaltKey}_3',
        _legacyFailedAttemptsKey,
        _legacyLockedUntilKey,
      ]) {
        await _secureStorage.delete(key: key);
      }
      for (int slot = 1; slot <= 3; slot++) {
        await prefs.remove('$_legacySlotNamePrefix$slot');
      }
      await prefs.remove(_legacyActiveSlotsKey);
      await prefs.setBool(_legacyPasscodeClearedFlag, true);
    } catch (_) {}
  }

  /// Memuat set tersembunyi ke memori untuk verifikasi instan O(1)
  Future<void> preloadCache() async {
    try {
      await clearLegacyPasscodeStorageOnce();
      _cachedHiddenContactUserIds = await getHiddenContactUserIds();
      _cachedHiddenRoomIds = await getHiddenRoomIds();
    } catch (_) {
      _roomsLoadError = true;
      _contactsLoadError = true;
    }
  }

  /// Getter sinkron untuk cache memori roomId yang disembunyikan (0ms latency, anti-flash)
  Set<String> get cachedHiddenRoomIds =>
      _cachedHiddenRoomIds != null
          ? Set<String>.from(_cachedHiddenRoomIds!)
          : <String>{};

  /// Dapatkan daftar seluruh ID ruang obrolan yang disembunyikan
  Future<Set<String>> getHiddenRoomIds() async {
    if (_cachedHiddenRoomIds != null &&
        _isHiddenRoomsLoaded &&
        !_roomsLoadError) {
      return Set<String>.from(_cachedHiddenRoomIds!);
    }
    try {
      final jsonStr = await _secureStorage.read(key: _hiddenRoomsKey);
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final list = jsonDecode(jsonStr) as List<dynamic>;
        final result = list.map((e) => e.toString()).toSet();
        _cachedHiddenRoomIds = result;
        _isHiddenRoomsLoaded = true;
        _roomsLoadError = false;
        return Set<String>.from(result);
      }
      _cachedHiddenRoomIds = <String>{};
      _isHiddenRoomsLoaded = true;
      _roomsLoadError = false;
      return <String>{};
    } catch (_) {
      _roomsLoadError = true;
      _isHiddenRoomsLoaded = false;
      return <String>{};
    }
  }

  /// Sembunyikan atau batalkan penyembunyian suatu room
  /// Mengembalikan true jika room sekarang tersembunyi, false jika ditampilkan.
  Future<bool> toggleHideRoom(String roomId) async {
    final currentSet = await getHiddenRoomIds();
    final isHidden = currentSet.contains(roomId);

    if (isHidden) {
      currentSet.remove(roomId);
    } else {
      currentSet.add(roomId);
    }

    _cachedHiddenRoomIds = Set<String>.from(currentSet);

    try {
      final jsonStr = jsonEncode(currentSet.toList());
      await _secureStorage.write(key: _hiddenRoomsKey, value: jsonStr);
    } catch (_) {}

    return !isHidden;
  }

  /// Periksa apakah sebuah room disembunyikan
  Future<bool> isRoomHidden(String roomId) async {
    final currentSet = await getHiddenRoomIds();
    return currentSet.contains(roomId);
  }

  /// Getter sinkron untuk cache memori contactUserId yang disembunyikan (0ms latency, anti-flash)
  Set<String> get cachedHiddenContactUserIds =>
      _cachedHiddenContactUserIds != null
          ? Set<String>.from(_cachedHiddenContactUserIds!)
          : <String>{};

  /// Dapatkan daftar seluruh contactUserId yang disembunyikan ke Private Vault
  Future<Set<String>> getHiddenContactUserIds() async {
    if (_cachedHiddenContactUserIds != null &&
        _isHiddenContactsLoaded &&
        !_contactsLoadError) {
      return Set<String>.from(_cachedHiddenContactUserIds!);
    }
    try {
      final jsonStr = await _secureStorage.read(key: _hiddenContactsKey);
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final list = jsonDecode(jsonStr) as List<dynamic>;
        final result = list.map((e) => e.toString()).toSet();
        _cachedHiddenContactUserIds = result;
        _isHiddenContactsLoaded = true;
        _contactsLoadError = false;
        return Set<String>.from(result);
      }
      _cachedHiddenContactUserIds = <String>{};
      _isHiddenContactsLoaded = true;
      _contactsLoadError = false;
      return <String>{};
    } catch (_) {
      _contactsLoadError = true;
      _isHiddenContactsLoaded = false;
      return <String>{};
    }
  }

  /// Sembunyikan atau batalkan penyembunyian suatu kontak (berbasis contactUserId)
  /// Mengembalikan true jika kontak sekarang tersembunyi, false jika ditampilkan.
  Future<bool> toggleHideContact(String contactUserId) async {
    final currentSet = await getHiddenContactUserIds();
    final isHidden = currentSet.contains(contactUserId);

    if (isHidden) {
      currentSet.remove(contactUserId);
    } else {
      currentSet.add(contactUserId);
    }

    _cachedHiddenContactUserIds = Set<String>.from(currentSet);

    try {
      final jsonStr = jsonEncode(currentSet.toList());
      await _secureStorage.write(key: _hiddenContactsKey, value: jsonStr);
    } catch (_) {}

    return !isHidden;
  }

  /// Memastikan contactUserId tersimpan ke daftar tersembunyi
  Future<void> hideContact(String contactUserId) async {
    final currentSet = await getHiddenContactUserIds();
    if (!currentSet.contains(contactUserId)) {
      currentSet.add(contactUserId);
      _cachedHiddenContactUserIds = Set<String>.from(currentSet);
      try {
        final jsonStr = jsonEncode(currentSet.toList());
        await _secureStorage.write(key: _hiddenContactsKey, value: jsonStr);
      } catch (_) {}
    }
  }

  /// Hapus contactUserId dari daftar tersembunyi (misal saat kontak dihapus permanen)
  Future<void> removeHiddenContact(String contactUserId) async {
    final currentSet = await getHiddenContactUserIds();
    if (currentSet.remove(contactUserId)) {
      _cachedHiddenContactUserIds = Set<String>.from(currentSet);
      try {
        final jsonStr = jsonEncode(currentSet.toList());
        await _secureStorage.write(key: _hiddenContactsKey, value: jsonStr);
      } catch (_) {}
    }
  }

  /// Periksa apakah seorang kontak disembunyikan
  Future<bool> isContactHidden(String contactUserId) async {
    final currentSet = await getHiddenContactUserIds();
    return currentSet.contains(contactUserId);
  }

  /// Migrasi transparan data legacy: jika ada roomId lama yang disembunyikan,
  /// petakan roomId ke contactUserId dan simpan ke hidden_contacts.
  Future<void> migrateLegacyHiddenRoomsToContacts(
    Map<String, String> roomToUserIdMap,
  ) async {
    if (roomToUserIdMap.isEmpty) return;
    try {
      final hiddenRooms = await getHiddenRoomIds();
      if (hiddenRooms.isEmpty) return;

      final hiddenContacts = await getHiddenContactUserIds();
      bool changed = false;

      for (final entry in roomToUserIdMap.entries) {
        if (hiddenRooms.contains(entry.key)) {
          if (!hiddenContacts.contains(entry.value)) {
            hiddenContacts.add(entry.value);
            changed = true;
          }
        }
      }

      if (changed) {
        _cachedHiddenContactUserIds = Set<String>.from(hiddenContacts);
        final jsonStr = jsonEncode(hiddenContacts.toList());
        await _secureStorage.write(key: _hiddenContactsKey, value: jsonStr);
      }
    } catch (_) {}
  }

  /// Mengambil peta `contactUserId -> vaultSlot` (1..3) dari penyimpanan aman lokal.
  Future<Map<String, int>> getContactVaultSlots() async {
    try {
      final raw = await _secureStorage.read(key: _contactSlotsKey);
      if (raw == null || raw.isEmpty) return <String, int>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, int>{};
      final result = <String, int>{};
      decoded.forEach((k, v) {
        final key = k.toString();
        final slot = v is int ? v : int.tryParse(v.toString()) ?? 1;
        result[key] = slot.clamp(1, 3);
      });
      return result;
    } catch (_) {
      return <String, int>{};
    }
  }

  Future<void> setContactVaultSlot(String contactUserId, int slot) async {
    final slots = await getContactVaultSlots();
    slots[contactUserId] = slot.clamp(1, 3);
    await _secureStorage.write(key: _contactSlotsKey, value: jsonEncode(slots));
  }

  Future<void> removeContactVaultSlot(String contactUserId) async {
    final slots = await getContactVaultSlots();
    if (slots.remove(contactUserId) != null) {
      await _secureStorage.write(key: _contactSlotsKey, value: jsonEncode(slots));
    }
  }

  Future<bool> isVaultedHarvested(String userId) async {
    if (userId.isEmpty) return false;
    try {
      final val = await _secureStorage.read(key: '$_isVaultedHarvestedPrefix$userId');
      return val == 'true';
    } catch (_) {
      return false;
    }
  }

  Future<void> markVaultedHarvested(String userId) async {
    if (userId.isEmpty) return;
    await _secureStorage.write(
      key: '$_isVaultedHarvestedPrefix$userId',
      value: 'true',
    );
  }

  /// Memanen bendera `is_vaulted` & `vault_slot` dari server ke penyimpanan aman
  /// lokal secara idempoten (union-merge: tidak pernah menghapus entri lokal).
  /// Penanda selesai hanya ditulis setelah seluruh entri tersimpan aman.
  Future<Set<String>> harvestCloudVaultFlags({
    required String userId,
    required List<({String contactUserId, bool isVaulted, int vaultSlot})>
        cloudEntries,
  }) async {
    if (userId.isEmpty) return const <String>{};
    final currentHidden = await getHiddenContactUserIds();
    final currentSlots = await getContactVaultSlots();
    final newlyHarvested = <String>{};

    bool hiddenChanged = false;
    bool slotsChanged = false;

    for (final entry in cloudEntries) {
      if (!entry.isVaulted) continue;
      if (!currentHidden.contains(entry.contactUserId)) {
        currentHidden.add(entry.contactUserId);
        newlyHarvested.add(entry.contactUserId);
        hiddenChanged = true;
      }
      final clampedSlot = entry.vaultSlot.clamp(1, 3);
      if (currentSlots[entry.contactUserId] != clampedSlot) {
        currentSlots[entry.contactUserId] = clampedSlot;
        slotsChanged = true;
      }
    }

    if (hiddenChanged) {
      _cachedHiddenContactUserIds = Set<String>.from(currentHidden);
      await _secureStorage.write(
        key: _hiddenContactsKey,
        value: jsonEncode(currentHidden.toList()),
      );
    }
    if (slotsChanged) {
      await _secureStorage.write(
        key: _contactSlotsKey,
        value: jsonEncode(currentSlots),
      );
    }

    await markVaultedHarvested(userId);
    return newlyHarvested;
  }

  /// Sinkronisasi daftar vault ke layer native Android untuk penyamaran push 0ms.
  /// Fail-closed: tidak mengirim/menandai tersinkron bila cache belum lengkap atau error.
  /// Mengembalikan `true` hanya sesudah seluruh daftar berhasil dikirim ke native.
  Future<bool> syncToNativeVault({
    bool isVaultUnlocked = false,
    List<String>? hiddenRoomIds,
    List<String>? hiddenContactUserIds,
  }) async {
    try {
      if (!isVaultCacheReady ||
          hiddenRoomIds == null ||
          hiddenContactUserIds == null) {
        return false;
      }
      final synced = await PushNotificationService.syncVaultState(
        hiddenRoomIds: hiddenRoomIds,
        hiddenContactUserIds: hiddenContactUserIds,
        isVaultUnlocked: isVaultUnlocked,
      );
      _isNativeVaultSynced = synced;
      return synced;
    } catch (_) {
      _isNativeVaultSynced = false;
      return false;
    }
  }

  /// Pembacaan ketat tri-state untuk pemanggil non-Riverpod (`main.dart` / push).
  /// Melempar bila storage gagal dibaca agar pemanggil memperlakukannya sebagai `unknown`.
  Future<({Set<String> hiddenRooms, Set<String> hiddenContacts})>
      readHiddenSetsStrict() async {
    final roomsRaw = await _secureStorage.read(key: _hiddenRoomsKey);
    final contactsRaw = await _secureStorage.read(key: _hiddenContactsKey);
    final rooms = <String>{};
    final contacts = <String>{};
    if (roomsRaw != null && roomsRaw.isNotEmpty) {
      final list = jsonDecode(roomsRaw) as List<dynamic>;
      rooms.addAll(list.map((e) => e.toString()));
    }
    if (contactsRaw != null && contactsRaw.isNotEmpty) {
      final list = jsonDecode(contactsRaw) as List<dynamic>;
      contacts.addAll(list.map((e) => e.toString()));
    }
    _cachedHiddenRoomIds = rooms;
    _cachedHiddenContactUserIds = contacts;
    _isHiddenRoomsLoaded = true;
    _isHiddenContactsLoaded = true;
    _roomsLoadError = false;
    _contactsLoadError = false;
    return (
      hiddenRooms: Set<String>.from(rooms),
      hiddenContacts: Set<String>.from(contacts),
    );
  }

  /// Menandai cache telah siap atau error untuk pengujian unit tri-state vault.
  void setCacheStateForTesting({
    Set<String> hiddenRooms = const <String>{},
    Set<String> hiddenContacts = const <String>{},
    bool ready = true,
    bool hasError = false,
    bool nativeSynced = true,
  }) {
    _cachedHiddenRoomIds = Set<String>.from(hiddenRooms);
    _cachedHiddenContactUserIds = Set<String>.from(hiddenContacts);
    _isHiddenRoomsLoaded = ready;
    _isHiddenContactsLoaded = ready;
    _roomsLoadError = hasError;
    _contactsLoadError = hasError;
    _isNativeVaultSynced = ready && !hasError && nativeSynced;
  }
}
