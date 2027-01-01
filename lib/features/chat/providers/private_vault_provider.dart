import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/models/contact_model.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/repositories/private_contact_repository.dart';
import '../../../data/services/push_notification_service.dart';
import 'chat_provider.dart';

/// State set slot vault mana saja yang saat ini sedang terbuka di sesi memori (RAM).
/// Nilai ini SELALU reset ke kosong saat aplikasi di-minimize / background.
final unlockedVaultSlotsProvider = StateProvider<Set<int>>((ref) => <int>{});

/// State boolean apakah Private Vault saat ini sedang terbuka di sesi memori (RAM).
/// Nilai ini SELALU reset ke false saat aplikasi di-minimize / background.
final privateVaultUnlockedProvider = StateProvider<bool>((ref) => false);

/// Notifier reaktif untuk daftar ID room obrolan yang disembunyikan
final hiddenRoomIdsProvider =
    StateNotifierProvider<HiddenRoomIdsNotifier, Set<String>>((ref) {
  final repo = ref.watch(privateContactRepositoryProvider);
  return HiddenRoomIdsNotifier(repo);
});

/// Notifier reaktif untuk daftar ID kontak (contactUserId) yang disembunyikan
final hiddenContactUserIdsProvider =
    StateNotifierProvider<HiddenContactUserIdsNotifier, Set<String>>((ref) {
  final repo = ref.watch(privateContactRepositoryProvider);
  return HiddenContactUserIdsNotifier(repo);
});

String? _lastSyncedVaultSignature;
String? _lastSyncedNameMapSignature;

/// Membangun peta nama notifikasi lokal yang mengecualikan 100% ruang & kontak
/// terselubung agar penampil native/background hanya memiliki nama non-vault.
({
  Map<String, String> roomNames,
  Map<String, bool> roomIsGroup,
  Map<String, String> senderNames,
})
buildNonCloakedNotificationNameMap({
  required List<Map<String, dynamic>> rooms,
  required List<ContactItem> contacts,
  required Set<String> cloakedRoomIds,
  required Set<String> cloakedContactIds,
}) {
  final roomNames = <String, String>{};
  final roomIsGroup = <String, bool>{};
  final senderNames = <String, String>{};

  for (final r in rooms) {
    final roomId = (r['id'] as String?)?.trim();
    if (roomId == null || roomId.isEmpty) continue;
    final otherUserId = (r['otherUserId'] as String?)?.trim();
    if (cloakedRoomIds.contains(roomId) ||
        (otherUserId != null &&
            otherUserId.isNotEmpty &&
            cloakedContactIds.contains(otherUserId))) {
      continue;
    }
    final name = (r['name'] as String?)?.trim();
    if (name != null && name.isNotEmpty) {
      roomNames[roomId] = name;
    }
    roomIsGroup[roomId] = r['isGroup'] == true;
  }

  for (final c in contacts) {
    if (cloakedContactIds.contains(c.contactUserId)) continue;
    final display = c.displayName?.trim() ?? '';
    final user = c.username.trim();
    final name = display.isNotEmpty ? display : user;
    if (name.isNotEmpty) {
      senderNames[c.contactUserId] = name;
    }
  }

  return (
    roomNames: roomNames,
    roomIsGroup: roomIsGroup,
    senderNames: senderNames,
  );
}

/// Membangun peta URL avatar lokal non-Vault (`room_<id>` / `sender_<id> -> url`)
/// yang mengecualikan 100% ruang & kontak terselubung.
Map<String, String> buildNonCloakedAvatarUrlMap({
  required List<Map<String, dynamic>> rooms,
  required List<ContactItem> contacts,
  required Set<String> cloakedRoomIds,
  required Set<String> cloakedContactIds,
}) {
  final avatarUrls = <String, String>{};

  bool isValidHttpUrl(String? raw) {
    if (raw == null) return false;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  for (final r in rooms) {
    final roomId = (r['id'] as String?)?.trim();
    if (roomId == null || roomId.isEmpty) continue;
    final otherUserId = (r['otherUserId'] as String?)?.trim();
    if (cloakedRoomIds.contains(roomId) ||
        (otherUserId != null &&
            otherUserId.isNotEmpty &&
            cloakedContactIds.contains(otherUserId))) {
      continue;
    }
    final url = (r['avatarUrl'] as String?)?.trim();
    if (isValidHttpUrl(url)) {
      avatarUrls['room_$roomId'] = url!;
    }
  }

  for (final c in contacts) {
    if (cloakedContactIds.contains(c.contactUserId)) continue;
    final url = c.avatarUrl?.trim();
    if (isValidHttpUrl(url)) {
      avatarUrls['sender_${c.contactUserId}'] = url!;
    }
  }

  return avatarUrls;
}

/// Membangun peta ruang terbisukan (`roomId -> mutedUntilEpochMs`).
/// `0` menandakan bisu permanen; `> 0` menandakan timestamp kedaluwarsa UTC (ms).
/// Menyertakan seluruh ruang (termasuk Vault) karena hanya menyimpan UUID buram
/// tanpa nama atau metadata pengirim.
Map<String, int> buildMutedRoomsMap({
  required List<Map<String, dynamic>> rooms,
  DateTime? now,
}) {
  final mutedRooms = <String, int>{};
  final nowUtc = (now ?? DateTime.now()).toUtc();

  for (final r in rooms) {
    if (r['isMuted'] != true) continue;
    final roomId = (r['id'] as String?)?.trim();
    if (roomId == null || roomId.isEmpty) continue;

    final rawUntil = r['mutedUntil'];
    DateTime? mutedUntilUtc;
    if (rawUntil is DateTime) {
      mutedUntilUtc = rawUntil.toUtc();
    } else if (rawUntil is String && rawUntil.trim().isNotEmpty) {
      mutedUntilUtc = DateTime.tryParse(rawUntil.trim())?.toUtc();
    }

    if (mutedUntilUtc == null) {
      mutedRooms[roomId] = 0;
    } else if (mutedUntilUtc.isAfter(nowUtc)) {
      mutedRooms[roomId] = mutedUntilUtc.millisecondsSinceEpoch;
    }
  }

  return mutedRooms;
}

void _syncNotificationNameMapIfChanged({
  required List<Map<String, dynamic>> rooms,
  required List<ContactItem> contacts,
  required Set<String> cloakedRoomIds,
  required Set<String> cloakedContactIds,
}) {
  final nameMap = buildNonCloakedNotificationNameMap(
    rooms: rooms,
    contacts: contacts,
    cloakedRoomIds: cloakedRoomIds,
    cloakedContactIds: cloakedContactIds,
  );
  final mutedRooms = buildMutedRoomsMap(rooms: rooms);
  final avatarUrls = buildNonCloakedAvatarUrlMap(
    rooms: rooms,
    contacts: contacts,
    cloakedRoomIds: cloakedRoomIds,
    cloakedContactIds: cloakedContactIds,
  );
  final roomEntries = nameMap.roomNames.entries
      .map((e) => '${e.key}=${e.value}:${nameMap.roomIsGroup[e.key] == true}')
      .toList()
    ..sort();
  final senderEntries = nameMap.senderNames.entries
      .map((e) => '${e.key}=${e.value}')
      .toList()
    ..sort();
  final mutedEntries = mutedRooms.entries
      .map((e) => '${e.key}=${e.value}')
      .toList()
    ..sort();
  final avatarEntries = avatarUrls.entries
      .map((e) => '${e.key}=${e.value}')
      .toList()
    ..sort();
  final sig =
      '${roomEntries.join('|')}#${senderEntries.join('|')}#${mutedEntries.join('|')}#${avatarEntries.join('|')}';
  if (_lastSyncedNameMapSignature == sig) return;
  unawaited(
    PushNotificationService.syncNotificationNameMap(
      roomNames: nameMap.roomNames,
      roomIsGroup: nameMap.roomIsGroup,
      senderNames: nameMap.senderNames,
      mutedRooms: mutedRooms,
      avatarUrls: avatarUrls,
    ).then((ok) {
      if (ok) {
        _lastSyncedNameMapSignature = sig;
      }
    }).catchError((_) {}),
  );
}

void _syncToNativeVaultIfChanged({
  required PrivateContactRepository repo,
  required bool isVaultUnlocked,
  List<String>? hiddenRoomIds,
  List<String>? hiddenContactUserIds,
}) {
  final sortedRooms = hiddenRoomIds == null
      ? ''
      : (List<String>.from(hiddenRoomIds)..sort()).join(',');
  final sortedContacts = hiddenContactUserIds == null
      ? ''
      : (List<String>.from(hiddenContactUserIds)..sort()).join(',');
  final sig =
      '$isVaultUnlocked|${hiddenRoomIds != null}:$sortedRooms|${hiddenContactUserIds != null}:$sortedContacts';
  if (_lastSyncedVaultSignature == sig) return;
  unawaited(
    repo
        .syncToNativeVault(
          isVaultUnlocked: isVaultUnlocked,
          hiddenRoomIds: hiddenRoomIds,
          hiddenContactUserIds: hiddenContactUserIds,
        )
        .then((ok) {
          if (ok) {
            _lastSyncedVaultSignature = sig;
          }
        })
        .catchError((_) {}),
  );
}

/// Mereset cache signature sinkronisasi native saat logout/ganti akun.
void resetNativeVaultSyncSignatures() {
  _lastSyncedVaultSignature = null;
  _lastSyncedNameMapSignature = null;
}

/// Topologi ringan (roomId -> otherUserId) agar `cloakedRoomIdsProvider`
/// tidak recompute saat pesan masuk atau read receipt berubah.
final _roomVaultTopologyProvider = Provider<String>((ref) {
  final rooms =
      ref.watch(chatRoomsProvider.select((a) => a.valueOrNull)) ??
          const <Map<String, dynamic>>[];
  if (rooms.isEmpty) return '';
  final entries = rooms
      .map((r) => '${r['id'] ?? ''}:${r['otherUserId'] ?? ''}')
      .toList()
    ..sort();
  return entries.join('|');
});

/// Set contactUserId yang saat ini sedang terkunci/terselubung (cloaked)
/// berdasarkan nomor slot masing-masing dan status unlockedVaultSlotsProvider.
final cloakedContactUserIdsProvider = Provider<Set<String>>((ref) {
  final unlockedSlots = ref.watch(unlockedVaultSlotsProvider);
  final hiddenIds = ref.watch(hiddenContactUserIdsProvider);
  final contactsAsync = ref.watch(userContactsProvider);
  final contacts = contactsAsync.valueOrNull ?? const <ContactItem>[];
  final contactMap = {for (final c in contacts) c.contactUserId: c};
  final cloaked = <String>{};

  // 1. Kontak yang terdaftar di userContacts: cek status isVaulted dan slotnya
  for (final c in contacts) {
    if (c.isVaulted) {
      if (!unlockedSlots.contains(c.vaultSlot)) {
        cloaked.add(c.contactUserId);
      }
    }
  }

  // 2. Kontak yang tercatat di hiddenContactUserIds lokal (fail-safe / legacy)
  // Tanpa slot nyata dari userContacts, kontak legacy TETAP terkunci walau slot lain dibuka.
  for (final hid in hiddenIds) {
    final contact = contactMap[hid];
    if (contact != null) {
      if (!unlockedSlots.contains(contact.vaultSlot)) {
        cloaked.add(hid);
      }
    } else {
      cloaked.add(hid);
    }
  }

  // Jangan sinkronkan parsial (tanpa hiddenRoomIds) ke native; sinkronisasi penuh
  // dilakukan di cloakedRoomIdsProvider saat cache vault, kontak, dan rooms lengkap.
  return cloaked;
});

/// Set ID room obrolan yang saat ini sedang terselubung (cloaked)
final cloakedRoomIdsProvider = Provider<Set<String>>((ref) {
  final cloakedUserIds = ref.watch(cloakedContactUserIdsProvider);
  final hiddenRooms = ref.watch(hiddenRoomIdsProvider);
  final unlockedSlots = ref.watch(unlockedVaultSlotsProvider);
  final isAnyUnlocked = unlockedSlots.isNotEmpty ||
      ref.watch(privateVaultUnlockedProvider);
  final contactsAsync = ref.watch(userContactsProvider);
  final contacts = contactsAsync.valueOrNull ?? const <ContactItem>[];
  final contactMap = {for (final c in contacts) c.contactUserId: c};
  final topology = ref.watch(_roomVaultTopologyProvider);

  final cloaked = <String>{};
  final unlockedHiddenRooms = <String>{};

  // 1. Room yang otherUserId-nya termasuk cloaked contact atau hidden dengan slot nyata
  if (topology.isNotEmpty) {
    for (final entry in topology.split('|')) {
      final sep = entry.indexOf(':');
      if (sep <= 0) continue;
      final roomId = entry.substring(0, sep);
      final otherUserId = entry.substring(sep + 1);
      if (otherUserId.isNotEmpty && cloakedUserIds.contains(otherUserId)) {
        cloaked.add(roomId);
      } else if (hiddenRooms.contains(roomId)) {
        final contact = otherUserId.isNotEmpty ? contactMap[otherUserId] : null;
        if (contact != null && unlockedSlots.contains(contact.vaultSlot)) {
          unlockedHiddenRooms.add(roomId);
        } else {
          cloaked.add(roomId);
        }
      }
    }
  }

  // 2. Hidden rooms legacy tanpa slot nyata: TETAP terkunci walau slot lain terbuka.
  for (final roomId in hiddenRooms) {
    if (!unlockedHiddenRooms.contains(roomId)) {
      cloaked.add(roomId);
    }
  }

  final repo = ref.read(privateContactRepositoryProvider);
  final roomsAsync = ref.watch(chatRoomsProvider);
  final contactsFresh = contactsAsync is AsyncData<List<ContactItem>> &&
      !contactsAsync.isLoading &&
      !contactsAsync.hasError;
  final roomsFresh = roomsAsync is AsyncData<List<Map<String, dynamic>>> &&
      !roomsAsync.isLoading &&
      !roomsAsync.hasError;
  final isVaultKnowledgeComplete =
      repo.isVaultCacheReady && contactsFresh && roomsFresh;

  if (isVaultKnowledgeComplete) {
    _syncToNativeVaultIfChanged(
      repo: repo,
      isVaultUnlocked: isAnyUnlocked,
      hiddenRoomIds: cloaked.toList(),
      hiddenContactUserIds: cloakedUserIds.toList(),
    );
    _syncNotificationNameMapIfChanged(
      rooms: roomsAsync.value,
      contacts: contactsAsync.value,
      cloakedRoomIds: cloaked,
      cloakedContactIds: cloakedUserIds,
    );
  }

  return cloaked;
});

/// Status vault tri-state nyata (fail-closed: `unknown` dimasker seperti vault).
enum CallVaultStatusState {
  knownVaulted,
  knownNotVaulted,
  unknown,
}

class CallVaultTriState {
  final CallVaultStatusState state;
  final bool isUnlockedForMaster;
  final int? vaultSlot;

  const CallVaultTriState({
    required this.state,
    this.isUnlockedForMaster = false,
    this.vaultSlot,
  });

  static const CallVaultTriState unknown = CallVaultTriState(
    state: CallVaultStatusState.unknown,
    isUnlockedForMaster: false,
  );

  bool get isKnown => state != CallVaultStatusState.unknown;
  bool get isVaulted => state == CallVaultStatusState.knownVaulted;
}

/// Helper terpusat untuk evaluasi isolasi status Private Vault (per-slot)
class VaultIsolationHelper {
  /// Mengevaluasi status vault tri-state nyata untuk panggilan, rute, notifikasi,
  /// dan callback riwayat. Hanya mengembalikan `knownNotVaulted` bila cache storage
  /// lokal selesai dimuat tanpa error DAN `userContactsProvider` memiliki nilai
  /// (ketika `otherUserId` diketahui).
  static CallVaultTriState evaluateCallVaultTriState(
    dynamic ref, {
    required String? roomId,
    String? otherUserId,
    int? knownSlot,
  }) {
    PrivateContactRepository? repo;
    Set<int> unlockedSlots = const <int>{};
    Set<String> hiddenRooms = const <String>{};
    Set<String> hiddenUsers = const <String>{};
    AsyncValue<List<ContactItem>>? contactsAsync;

    try {
      if (ref is WidgetRef) {
        repo = ref.read(privateContactRepositoryProvider);
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
        contactsAsync = ref.read(userContactsProvider);
      } else if (ref is Ref) {
        repo = ref.read(privateContactRepositoryProvider);
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
        contactsAsync = ref.read(userContactsProvider);
      } else if (ref is ProviderContainer) {
        repo = ref.read(privateContactRepositoryProvider);
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
        contactsAsync = ref.read(userContactsProvider);
      } else {
        return CallVaultTriState.unknown;
      }
    } catch (_) {
      return CallVaultTriState.unknown;
    }

    if (repo == null || contactsAsync == null) {
      return CallVaultTriState.unknown;
    }

    final cleanRoomId = roomId?.trim() ?? '';
    final cleanPeerId = otherUserId?.trim() ?? '';
    final contacts = contactsAsync.valueOrNull;

    if (cleanPeerId.isEmpty) {
      return CallVaultTriState.unknown;
    }

    ContactItem? matchedContact;
    if (contacts != null) {
      for (final c in contacts) {
        if (c.contactUserId == cleanPeerId) {
          matchedContact = c;
          break;
        }
      }
    }

    final int? resolvedSlot = matchedContact?.vaultSlot ?? knownSlot;
    final bool isSlotUnlocked =
        resolvedSlot != null && unlockedSlots.contains(resolvedSlot);

    if (cleanRoomId.isNotEmpty && hiddenRooms.contains(cleanRoomId)) {
      return CallVaultTriState(
        state: CallVaultStatusState.knownVaulted,
        isUnlockedForMaster: isSlotUnlocked,
        vaultSlot: resolvedSlot,
      );
    }

    if (hiddenUsers.contains(cleanPeerId)) {
      return CallVaultTriState(
        state: CallVaultStatusState.knownVaulted,
        isUnlockedForMaster: isSlotUnlocked,
        vaultSlot: resolvedSlot,
      );
    }

    if (matchedContact != null && matchedContact.isVaulted) {
      return CallVaultTriState(
        state: CallVaultStatusState.knownVaulted,
        isUnlockedForMaster: unlockedSlots.contains(matchedContact.vaultSlot),
        vaultSlot: matchedContact.vaultSlot,
      );
    }

    final cacheReady = repo.isVaultCacheReady;
    final nativeSynced = repo.isNativeVaultSynced;
    final contactsFresh = contactsAsync is AsyncData<List<ContactItem>> &&
        !contactsAsync.isLoading &&
        !contactsAsync.hasError;
    if (!cacheReady || !nativeSynced || !contactsFresh) {
      return CallVaultTriState.unknown;
    }

    return const CallVaultTriState(
      state: CallVaultStatusState.knownNotVaulted,
      isUnlockedForMaster: true,
    );
  }
  /// Menentukan apakah kontak tertentu saat ini sedang terselubung / terkunci (cloaked).
  /// Fail-closed: bila status kontak/ref tidak diketahui atau kontak hidden tanpa
  /// slot nyata, mengembalikan `true` (tetap terkunci walau slot lain terbuka).
  static bool isContactCloaked(
    dynamic ref,
    String contactUserId, {
    int? knownSlot,
  }) {
    final Set<int> unlockedSlots;
    final List<ContactItem>? contacts;
    final Set<String> hiddenUsers;

    try {
      if (ref is WidgetRef) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        contacts = ref.read(userContactsProvider).valueOrNull;
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      } else if (ref is Ref) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        contacts = ref.read(userContactsProvider).valueOrNull;
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      } else if (ref is ProviderContainer) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        contacts = ref.read(userContactsProvider).valueOrNull;
        hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      } else {
        return true;
      }
    } catch (_) {
      return true;
    }

    ContactItem? contact;
    if (contacts != null) {
      for (final c in contacts) {
        if (c.contactUserId == contactUserId) {
          contact = c;
          break;
        }
      }
    }

    final int? resolvedSlot = contact?.vaultSlot ?? knownSlot;

    // 1. Cek set hiddenContactUserIdsProvider terlebih dahulu (lokal / silent vault).
    // Tanpa slot nyata, tetap terkunci walau slot lain sedang terbuka.
    if (hiddenUsers.contains(contactUserId)) {
      return resolvedSlot == null || !unlockedSlots.contains(resolvedSlot);
    }

    if (contact != null && contact.isVaulted) {
      return !unlockedSlots.contains(contact.vaultSlot);
    }

    if (knownSlot != null) {
      return !unlockedSlots.contains(knownSlot);
    }

    // Bila daftar kontak belum tersedia (unknown), fail-closed (terkunci).
    if (contacts == null) {
      return true;
    }

    return false;
  }

  /// Mengetahui slot vault nyata milik seorang kontak (`null` bila tidak diketahui).
  /// Tidak pernah fallback ke slot 1 untuk menghindari pembukaan slot silang.
  static int? getContactVaultSlot(dynamic ref, String contactUserId) {
    final List<ContactItem>? contacts;
    try {
      if (ref is WidgetRef) {
        contacts = ref.read(userContactsProvider).valueOrNull;
      } else if (ref is Ref) {
        contacts = ref.read(userContactsProvider).valueOrNull;
      } else if (ref is ProviderContainer) {
        contacts = ref.read(userContactsProvider).valueOrNull;
      } else {
        contacts = null;
      }
    } catch (_) {
      return null;
    }

    if (contacts != null) {
      for (final c in contacts) {
        if (c.contactUserId == contactUserId) {
          return c.vaultSlot;
        }
      }
    }

    return null;
  }

  /// Menentukan apakah ruang obrolan (roomId) beserta lawan bicaranya sedang terselubung (cloaked).
  /// Fail-closed: hidden room tanpa slot nyata tetap terkunci walau slot lain terbuka.
  static bool isRoomCloaked(
    dynamic ref, {
    required String? roomId,
    String? otherUserId,
    int? knownSlot,
  }) {
    final Set<int> unlockedSlots;
    final Set<String> hiddenRooms;

    try {
      if (ref is WidgetRef) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
      } else if (ref is Ref) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
      } else if (ref is ProviderContainer) {
        unlockedSlots = ref.read(unlockedVaultSlotsProvider);
        hiddenRooms = ref.read(hiddenRoomIdsProvider);
      } else {
        return true;
      }
    } catch (_) {
      return true;
    }

    // 1. Cek apakah roomId ada di hiddenRoomIds (wajib cocok dengan slot nyata)
    if (roomId != null && hiddenRooms.contains(roomId)) {
      final int? resolvedSlot = knownSlot ??
          ((otherUserId != null && otherUserId.isNotEmpty)
              ? getContactVaultSlot(ref, otherUserId)
              : null);
      return resolvedSlot == null || !unlockedSlots.contains(resolvedSlot);
    }

    // 2. Cek apakah lawan bicara (otherUserId) terselubung
    if (otherUserId != null && otherUserId.isNotEmpty) {
      return isContactCloaked(ref, otherUserId, knownSlot: knownSlot);
    }

    // Bila roomId dan otherUserId keduanya tidak tersedia/unknown, fail-closed.
    return roomId == null || roomId.isEmpty;
  }

  /// Menentukan apakah room atau kontak berstatus vault (baik terkunci maupun terbuka),
  /// untuk mematuhi aturan non-vault pada panggil balik dari kartu riwayat panggilan.
  static bool isRoomOrContactVaulted(
    dynamic ref, {
    required String? roomId,
    String? otherUserId,
  }) {
    final Set<String> hiddenRooms;
    final Set<String> hiddenUsers;
    final List<ContactItem>? contacts;

    if (ref is WidgetRef) {
      hiddenRooms = ref.read(hiddenRoomIdsProvider);
      hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      contacts = ref.read(userContactsProvider).valueOrNull;
    } else if (ref is Ref) {
      hiddenRooms = ref.read(hiddenRoomIdsProvider);
      hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      contacts = ref.read(userContactsProvider).valueOrNull;
    } else if (ref is ProviderContainer) {
      hiddenRooms = ref.read(hiddenRoomIdsProvider);
      hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      contacts = ref.read(userContactsProvider).valueOrNull;
    } else {
      hiddenRooms = <String>{};
      hiddenUsers = <String>{};
      contacts = null;
    }

    if (roomId != null && hiddenRooms.contains(roomId)) {
      return true;
    }
    if (otherUserId != null && otherUserId.isNotEmpty) {
      if (hiddenUsers.contains(otherUserId)) return true;
      if (contacts != null) {
        for (final c in contacts) {
          if (c.contactUserId == otherUserId && c.isVaulted) {
            return true;
          }
        }
      }
    }
    return false;
  }
}

class HiddenContactUserIdsNotifier extends StateNotifier<Set<String>> {
  final PrivateContactRepository _repo;

  HiddenContactUserIdsNotifier(this._repo) : super(_repo.cachedHiddenContactUserIds) {
    _init();
  }

  Future<void> _init() async {
    await _repo.preloadCache();
    await loadHiddenContacts();
  }

  Future<void> loadHiddenContacts() async {
    final ids = await _repo.getHiddenContactUserIds();
    if (!mounted) return;
    state = ids;
  }

  Future<bool> toggleHide(String contactUserId) async {
    final isHidden = await _repo.toggleHideContact(contactUserId);
    final updated = Set<String>.from(state);
    if (isHidden) {
      updated.add(contactUserId);
    } else {
      updated.remove(contactUserId);
    }
    state = updated;
    return isHidden;
  }

  Future<void> hideContact(String contactUserId) async {
    await _repo.hideContact(contactUserId);
    if (!state.contains(contactUserId)) {
      final updated = Set<String>.from(state)..add(contactUserId);
      state = updated;
    }
  }

  Future<void> removeContact(String contactUserId) async {
    await _repo.removeHiddenContact(contactUserId);
    final updated = Set<String>.from(state);
    if (updated.remove(contactUserId)) {
      state = updated;
    }
  }

  bool isHidden(String contactUserId) {
    return state.contains(contactUserId);
  }
}

class HiddenRoomIdsNotifier extends StateNotifier<Set<String>> {
  final PrivateContactRepository _repo;

  HiddenRoomIdsNotifier(this._repo) : super(_repo.cachedHiddenRoomIds) {
    _init();
  }

  Future<void> _init() async {
    await _repo.preloadCache();
    await loadHiddenRooms();
  }

  Future<void> loadHiddenRooms() async {
    final ids = await _repo.getHiddenRoomIds();
    if (!mounted) return;
    state = ids;
  }

  Future<bool> toggleHide(String roomId) async {
    final isHidden = await _repo.toggleHideRoom(roomId);
    final updated = Set<String>.from(state);
    if (isHidden) {
      updated.add(roomId);
    } else {
      updated.remove(roomId);
    }
    state = updated;
    return isHidden;
  }

  bool isHidden(String roomId) {
    return state.contains(roomId);
  }
}
