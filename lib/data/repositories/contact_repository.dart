import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/contact_model.dart';
import '../services/local_message_database.dart';
import '../services/supabase_service.dart';
import 'private_contact_repository.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/chat/providers/chat_provider.dart';
import '../../features/chat/providers/private_vault_provider.dart';

final contactRepositoryProvider = Provider<ContactRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  final privateContactRepo = ref.watch(privateContactRepositoryProvider);
  return ContactRepository(
    supabaseService,
    privateContactRepo: privateContactRepo,
  );
});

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

  ContactRepository(
    this._supabaseService, {
    PrivateContactRepository? privateContactRepo,
  }) : _privateContactRepo = privateContactRepo ?? PrivateContactRepository();

  String? get currentUserId => _supabaseService.currentUserId;
  PrivateContactRepository get privateContactRepo => _privateContactRepo;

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

  /// Mengambil daftar kontak milik pengguna saat ini (dengan fallback toleran-error untuk UI).
  Future<List<ContactItem>> getContacts() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    try {
      final strict = await fetchContactsStrictForHarvest();
      return strict.items;
    } catch (_) {
      // Fallback: Jika view belum termigrasi di database, query langsung dari user_contacts & public_profiles
      try {
        final fallback = await _supabaseService.client
            .from('user_contacts')
            .select('id, contact_user_id, alias_name, created_at')
            .eq('user_id', userId)
            .order('created_at', ascending: false);

        final items = <ContactItem>[];
        for (final row in fallback as List) {
          final contactId = row['contact_user_id'] as String;
          final profile = await _supabaseService.client
              .from('public_profiles')
              .select('id, username, full_name, display_name, avatar_url, bio')
              .eq('id', contactId)
              .maybeSingle();

          if (profile != null) {
            items.add(ContactItem(
              id: row['id'] as String? ?? '',
              contactUserId: contactId,
              username: profile['username'] as String? ?? '',
              fullName: profile['full_name'] as String?,
              displayName: profile['display_name'] as String?,
              avatarUrl: profile['avatar_url'] as String?,
              bio: profile['bio'] as String?,
              aliasName: row['alias_name'] as String?,
              isVaulted: false,
              createdAt: row['created_at'] != null
                  ? DateTime.parse(row['created_at'] as String)
                  : DateTime.now(),
            ));
          }
        }
        return items;
      } catch (_) {
        return [];
      }
    }
  }

  /// Menghapus kontak sekaligus membersihkan riwayat percakapan bilateral.
  Future<void> deleteContact(String contactUserId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;

    // 1. Panggil RPC di database
    try {
      await _supabaseService.client.rpc(
        'delete_contact_and_chat',
        params: {'p_contact_user_id': contactUserId},
      );
    } catch (_) {
      // Fallback manual jika RPC belum diaplikasikan
      await _supabaseService.client
          .from('user_contacts')
          .delete()
          .eq('user_id', userId)
          .eq('contact_user_id', contactUserId);
    }

    // 2. Bersihkan cache lokal jika ada pesan tersimpan & cache panggilan
    try {
      final directRoom = await _supabaseService.client
          .from('room_participants')
          .select('room_id')
          .eq('profile_id', contactUserId)
          .maybeSingle();

      if (directRoom != null && directRoom['room_id'] != null) {
        final roomId = directRoom['room_id'] as String;
        unawaited(LocalMessageDatabase.instance.deleteRoomMessages(roomId));
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove('hidden_call_ids_$roomId');
        } catch (_) {}
      }
    } catch (_) {}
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
        } catch (_) {
          // Jaringan/view gagal -> fallback ke getContacts() untuk UI tanpa menandai panen selesai.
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

  /// Menghapus kontak dan otomatis merefresh state kontak serta kamar chat
  Future<void> deleteContact(String contactUserId) async {
    await _repo.deleteContact(contactUserId);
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
  }
}

final userContactsProvider =
    StateNotifierProvider<ContactsNotifier, AsyncValue<List<ContactItem>>>((ref) {
  final repo = ref.watch(contactRepositoryProvider);
  return ContactsNotifier(repo, ref);
});
