import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/utils/error_resolver.dart';
import '../../core/widgets/mekaar_dialog.dart' show ContactHistoryDeleteMode;
import '../models/contact_model.dart';
import '../services/supabase_service.dart';
import 'chat_repository.dart';
import 'private_contact_repository.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/chat/providers/chat_provider.dart';
import '../../features/chat/providers/private_vault_provider.dart';

export '../../core/widgets/mekaar_dialog.dart' show ContactHistoryDeleteMode;

final contactRepositoryProvider = Provider<ContactRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  final privateContactRepo = ref.watch(privateContactRepositoryProvider);
  final chatRepository = ref.watch(chatRepositoryProvider);
  return ContactRepository(
    supabaseService,
    privateContactRepo: privateContactRepo,
    chatRepository: chatRepository,
  );
});

class DeleteContactResult {
  final bool deleted;
  final ContactHistoryDeleteMode historyMode;
  final List<String> deletedRoomIds;
  final List<String> clearedRoomIds;
  final List<String> preservedGuardianRoomIds;
  final List<String> preservedLegalHoldRoomIds;

  const DeleteContactResult({
    required this.deleted,
    required this.historyMode,
    this.deletedRoomIds = const [],
    this.clearedRoomIds = const [],
    this.preservedGuardianRoomIds = const [],
    this.preservedLegalHoldRoomIds = const [],
  });

  /// Daftar room bilateral yang harus dibersihkan dari cache/RAM/SQLite lokal.
  /// Room Guardian aktif (`preservedGuardianRoomIds`), room dalam penahanan
  /// bukti hukum (`preservedLegalHoldRoomIds`), dan grup tidak pernah masuk.
  List<String> get localCleanupRoomIds => <String>{
        ...deletedRoomIds,
        ...clearedRoomIds,
      }.toList(growable: false);

  factory DeleteContactResult.fromRpcResponse(
    Object? raw, {
    required ContactHistoryDeleteMode fallbackMode,
  }) {
    if (raw is! Map) {
      throw StateError('Respons penghapusan kontak dari server tidak valid.');
    }
    List<String> parseIdList(Object? value) {
      if (value is! List) return const [];
      return value
          .map((e) => e?.toString().trim() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet()
          .toList(growable: false);
    }

    final modeStr = raw['history_mode']?.toString().trim();
    final mode = ContactHistoryDeleteMode.values.firstWhere(
      (m) => m.rpcValue == modeStr,
      orElse: () => fallbackMode,
    );

    return DeleteContactResult(
      deleted: raw['deleted'] == true,
      historyMode: mode,
      deletedRoomIds: parseIdList(raw['deleted_room_ids']),
      clearedRoomIds: parseIdList(raw['cleared_room_ids']),
      preservedGuardianRoomIds: parseIdList(raw['preserved_guardian_room_ids']),
      preservedLegalHoldRoomIds:
          parseIdList(raw['preserved_legal_hold_room_ids']),
    );
  }
}

class ContactHarvestFetchResult {
  final List<ContactItem> items;
  final bool verifiedFromViewWithVaultColumn;

  const ContactHarvestFetchResult({
    required this.items,
    required this.verifiedFromViewWithVaultColumn,
  });
}

class ContactRepository {
  final SupabaseService _supabaseService;
  final PrivateContactRepository _privateContactRepo;
  final ChatRepository? _chatRepository;
  final Future<Object?> Function(
    String contactUserId,
    ContactHistoryDeleteMode historyMode,
  )? _deleteContactRpcOverride;
  final Future<void> Function(String roomId)? _purgeRoomLocalOverride;

  ContactRepository(
    this._supabaseService, {
    PrivateContactRepository? privateContactRepo,
    ChatRepository? chatRepository,
    @visibleForTesting
    Future<Object?> Function(
      String contactUserId,
      ContactHistoryDeleteMode historyMode,
    )? deleteContactRpcOverride,
    @visibleForTesting
    Future<void> Function(String roomId)? purgeRoomLocalOverride,
  })  : _privateContactRepo = privateContactRepo ?? PrivateContactRepository(),
        _chatRepository = chatRepository,
        _deleteContactRpcOverride = deleteContactRpcOverride,
        _purgeRoomLocalOverride = purgeRoomLocalOverride;

  String? get currentUserId => _supabaseService.currentUserId;
  PrivateContactRepository get privateContactRepo => _privateContactRepo;

  /// Mengubah error penghapusan kontak menjadi pesan ramah tanpa membocorkan
  /// siapa pihak yang sedang berada di bawah penahanan bukti hukum (Legal Hold).
  static String formatDeleteContactError(Object error) {
    if (ChatRepository.isLegalHoldBlockedError(error)) {
      return 'Penghapusan kontak tidak dapat dilakukan saat ini karena sedang berada dalam penahanan bukti hukum (Legal Hold).';
    }
    return ErrorResolver.resolve(error);
  }

  /// Mengambil daftar kontak langsung dari `user_contacts_view` dengan daftar
  /// kolom eksplisit yang menyebut `is_vaulted` dan `vault_slot`, tanpa menelan error.
  /// Query sukses membuktikan kedua kolom ada di view (termasuk saat hasil kosong).
  Future<ContactHarvestFetchResult> fetchContactsStrictForHarvest() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw StateError('Pengguna belum masuk.');
    }

    final response = await _supabaseService.client
        .from('user_contacts_view')
        .select(
          'id, user_id, contact_user_id, alias_name, is_vaulted, vault_slot, '
          'created_at, username, full_name, display_name, avatar_url, bio, is_guardian',
        )
        .eq('user_id', userId)
        .order('created_at', ascending: false);

    final List<dynamic> data = response as List<dynamic>;
    final items = data
        .map(
          (item) => ContactItem.fromJson(
            item as Map<String, dynamic>,
            isGuardian: item['is_guardian'] as bool? ?? false,
          ),
        )
        .toList();

    return ContactHarvestFetchResult(
      items: items,
      verifiedFromViewWithVaultColumn: true,
    );
  }

  /// Mengambil daftar kontak langsung dari `user_contacts_view` skema terkini
  /// (pasca migrasi 161, tanpa kolom `is_vaulted` / `vault_slot`).
  Future<List<ContactItem>> fetchContactsFromCurrentView() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw StateError('Pengguna belum masuk.');
    }

    final response = await _supabaseService.client
        .from('user_contacts_view')
        .select(
          'id, user_id, contact_user_id, alias_name, '
          'created_at, username, full_name, display_name, avatar_url, bio, is_guardian',
        )
        .eq('user_id', userId)
        .order('created_at', ascending: false);

    final List<dynamic> data = response as List<dynamic>;
    return data
        .map(
          (item) => ContactItem.fromJson(
            item as Map<String, dynamic>,
            isGuardian: item['is_guardian'] as bool? ?? false,
          ),
        )
        .toList();
  }

  /// Mengambil daftar kontak milik pengguna saat ini (1 query view terkini,
  /// fallback batch tanpa N+1; melempar error bila keduanya gagal agar state
  /// lama tidak tertimpa daftar kosong).
  Future<List<ContactItem>> getContacts() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    try {
      return await fetchContactsFromCurrentView();
    } catch (_) {
      // Fallback: jika view bermasalah, query user_contacts + 1 query batch public_profiles.
      final fallback = await _supabaseService.client
          .from('user_contacts')
          .select('id, contact_user_id, alias_name, created_at')
          .eq('user_id', userId)
          .order('created_at', ascending: false);

      final rows = fallback as List<dynamic>;
      if (rows.isEmpty) return [];

      final contactIds = rows
          .map((r) => r['contact_user_id'] as String?)
          .whereType<String>()
          .toSet()
          .toList(growable: false);

      final profilesById = <String, Map<String, dynamic>>{};
      if (contactIds.isNotEmpty) {
        final profiles = await _supabaseService.client
            .from('public_profiles')
            .select('id, username, full_name, display_name, avatar_url, bio')
            .inFilter('id', contactIds);
        for (final p in profiles as List<dynamic>) {
          final map = p as Map<String, dynamic>;
          final pid = map['id'] as String?;
          if (pid != null) {
            profilesById[pid] = map;
          }
        }
      }

      final items = <ContactItem>[];
      for (final row in rows) {
        final map = row as Map<String, dynamic>;
        final contactId = map['contact_user_id'] as String?;
        if (contactId == null) continue;
        final profile = profilesById[contactId];
        if (profile != null) {
          items.add(ContactItem(
            id: map['id'] as String? ?? '',
            contactUserId: contactId,
            username: profile['username'] as String? ?? '',
            fullName: profile['full_name'] as String?,
            displayName: profile['display_name'] as String?,
            avatarUrl: profile['avatar_url'] as String?,
            bio: profile['bio'] as String?,
            aliasName: map['alias_name'] as String?,
            isVaulted: false,
            createdAt: map['created_at'] != null
                ? DateTime.parse(map['created_at'] as String)
                : DateTime.now(),
          ));
        }
      }
      return items;
    }
  }

  /// Menghapus kontak melalui RPC `delete_contact_and_chat` dengan pilihan
  /// perlakuan riwayat privat (`selfOnly` atau `bothSides`).
  ///
  /// Tidak ada fallback manual dan tidak ada pencarian room tanpa filter;
  /// seluruh error (termasuk `LEGAL_HOLD_BLOCKED` dari server lama) diteruskan
  /// ke pemanggil.
  Future<DeleteContactResult> deleteContact(
    String contactUserId, {
    ContactHistoryDeleteMode historyMode = ContactHistoryDeleteMode.selfOnly,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (_deleteContactRpcOverride == null && userId == null) {
      throw StateError('Pengguna belum masuk.');
    }

    final Object? rawResponse;
    if (_deleteContactRpcOverride != null) {
      rawResponse = await _deleteContactRpcOverride(contactUserId, historyMode);
    } else {
      rawResponse = await _supabaseService.client.rpc(
        'delete_contact_and_chat',
        params: {
          'p_contact_user_id': contactUserId,
          'p_history_mode': historyMode.rpcValue,
        },
      );
    }

    final result = DeleteContactResult.fromRpcResponse(
      rawResponse,
      fallbackMode: historyMode,
    );

    final roomIdsToClean = result.localCleanupRoomIds;
    if (roomIdsToClean.isNotEmpty) {
      if (_purgeRoomLocalOverride == null && _chatRepository == null) {
        throw StateError(
          'ChatRepository belum terpasang untuk pembersihan lokal room.',
        );
      }
      for (final roomId in roomIdsToClean) {
        if (_purgeRoomLocalOverride != null) {
          await _purgeRoomLocalOverride(roomId);
        } else {
          await _chatRepository!.purgeRoomLocalState(roomId);
        }
      }
    }

    return result;
  }

  /// Menambahkan pengguna lain ke buku kontak
  Future<void> addContact(String contactUserId, {String? aliasName}) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null || userId == contactUserId) return;

    await _supabaseService.client.from('user_contacts').upsert({
      'user_id': userId,
      'contact_user_id': contactUserId,
      if (aliasName != null && aliasName.trim().isNotEmpty)
        'alias_name': aliasName.trim(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// Memperbarui status vault & slot kontak secara lokal-saja (pensiun `is_vaulted` cloud).
  Future<void> updateContactVaultStatus(
    String contactUserId,
    bool isVaulted, {
    int vaultSlot = 1,
  }) async {
    if (isVaulted) {
      await _privateContactRepo.hideContact(contactUserId);
      await _privateContactRepo.setContactVaultSlot(contactUserId, vaultSlot);
    } else {
      await _privateContactRepo.removeHiddenContact(contactUserId);
      await _privateContactRepo.removeContactVaultSlot(contactUserId);
    }
  }

  /// Menghapus slot vault terpilih secara lokal-saja (tanpa menulis ke cloud).
  Future<void> deleteVaultSlot(int vaultSlot) async {
    final slots = await _privateContactRepo.getContactVaultSlots();
    for (final entry in slots.entries) {
      if (entry.value == vaultSlot) {
        await _privateContactRepo.removeHiddenContact(entry.key);
        await _privateContactRepo.removeContactVaultSlot(entry.key);
      }
    }
  }
}

/// Provider StateNotifier untuk mengelola daftar kontak
class ContactsNotifier extends StateNotifier<AsyncValue<List<ContactItem>>> {
  final ContactRepository _repo;
  final Ref _ref;

  ContactsNotifier(this._repo, this._ref) : super(const AsyncValue.loading()) {
    refreshContacts();
  }

  Future<void> refreshContacts({bool forceLoading = false}) async {
    if (forceLoading || !state.hasValue) {
      state = const AsyncValue.loading();
    }
    try {
      final privateRepo = _repo.privateContactRepo;
      final userId = _repo.currentUserId ?? '';
      final hiddenNotifier = _ref.read(hiddenContactUserIdsProvider.notifier);

      List<ContactItem> serverItems;
      // (a) Panen satu kali HANYA dari query view yang terbukti sukses dan memuat kolom `is_vaulted`.
      //     Kegagalan jaringan/view atau fallback tidak pernah menulis penanda selesai.
      if (userId.isNotEmpty && !(await privateRepo.isVaultedHarvested(userId))) {
        try {
          final harvestFetch = await _repo.fetchContactsStrictForHarvest();
          serverItems = harvestFetch.items;
          if (harvestFetch.verifiedFromViewWithVaultColumn) {
            final newlyHarvested = await privateRepo.harvestCloudVaultFlags(
              userId: userId,
              cloudEntries: serverItems
                  .map(
                    (c) => (
                      contactUserId: c.contactUserId,
                      isVaulted: c.isVaulted,
                      vaultSlot: c.vaultSlot,
                    ),
                  )
                  .toList(growable: false),
            );
            for (final cid in newlyHarvested) {
              if (!hiddenNotifier.isHidden(cid)) {
                await hiddenNotifier.hideContact(cid);
              }
            }
          }
        } catch (e) {
          // Pasca migrasi 161, kolom `is_vaulted`/`vault_slot` sudah pensiun (42703).
          // Tandai panen selesai secara lokal agar refresh berikutnya langsung memakai
          // query view bersih tanpa mengulang query gagal.
          final msg = e.toString();
          if (msg.contains('42703') ||
              msg.contains('is_vaulted') ||
              msg.contains('vault_slot')) {
            try {
              await privateRepo.harvestCloudVaultFlags(
                userId: userId,
                cloudEntries: const [],
              );
            } catch (_) {}
          }
          // Jaringan/view gagal -> fallback ke getContacts() untuk UI.
          serverItems = await _repo.getContacts();
        }
      } else {
        serverItems = await _repo.getContacts();
      }

      // Hydrate status vault & slot murni dari penyimpanan lokal (tanpa anti-orphan wipe).
      final localHidden = await privateRepo.getHiddenContactUserIds();
      final localSlots = await privateRepo.getContactVaultSlots();
      final hydrated = serverItems.map((item) {
        final isLocalHidden =
            localHidden.contains(item.contactUserId) ||
            hiddenNotifier.isHidden(item.contactUserId);
        final localSlot = localSlots[item.contactUserId] ?? item.vaultSlot;
        return item.copyWith(
          isVaulted: isLocalHidden,
          vaultSlot: localSlot,
        );
      }).toList();

      state = AsyncValue.data(hydrated);
    } catch (e, st) {
      if (!state.hasValue) {
        state = AsyncValue.error(e, st);
      }
    }
  }

  /// Menambahkan pengguna lain ke buku kontak dan menyegarkan state secara instan
  Future<void> addContact(String contactUserId, {String? aliasName}) async {
    try {
      await _repo.addContact(contactUserId, aliasName: aliasName);
    } catch (_) {}
    await refreshContacts(forceLoading: false);
  }

  /// Memperbarui status vault kontak secara optimistik di state lokal dan cloud
  Future<void> updateVaultStatus(
    String contactUserId,
    bool isVaulted, {
    int vaultSlot = 1,
  }) async {
    state = state.whenData((list) => list.map((item) {
      if (item.contactUserId == contactUserId) {
        return item.copyWith(isVaulted: isVaulted, vaultSlot: vaultSlot);
      }
      return item;
    }).toList());

    await _repo.updateContactVaultStatus(
      contactUserId,
      isVaulted,
      vaultSlot: vaultSlot,
    );
  }

  /// Menghapus kontak dan otomatis merefresh state kontak serta kamar chat.
  /// Error diteruskan ke pemanggil sebelum melepas penanda vault atau mengklaim sukses.
  Future<DeleteContactResult> deleteContact(
    String contactUserId, {
    ContactHistoryDeleteMode historyMode = ContactHistoryDeleteMode.selfOnly,
  }) async {
    final result = await _repo.deleteContact(
      contactUserId,
      historyMode: historyMode,
    );
    // Hapus dari set private vault jika kontak tersembunyi untuk mencegah orphan data
    try {
      await _ref
          .read(hiddenContactUserIdsProvider.notifier)
          .removeContact(contactUserId);
    } catch (_) {}
    // Refresh daftar kontak
    await refreshContacts(forceLoading: false);
    // Refresh juga chat rooms agar chat yang dibersihkan langsung hilang dari layar pesan
    _ref.invalidate(chatRoomsProvider);
    return result;
  }
}

final userContactsProvider =
    StateNotifierProvider<ContactsNotifier, AsyncValue<List<ContactItem>>>((ref) {
  final repo = ref.watch(contactRepositoryProvider);
  return ContactsNotifier(repo, ref);
});
