import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../data/models/guardian_model.dart';
import '../../../data/repositories/guardian_repository.dart';
import '../../auth/providers/auth_provider.dart';

enum GuardianLoadStatus { loading, data, error }

bool isGuardianActive(Guardian guardian, {DateTime? now}) {
  if (guardian.status != 'active') return false;
  final expiresAt = guardian.expiresAt;
  return expiresAt == null || expiresAt.isAfter(now ?? DateTime.now());
}

List<Guardian> activeGuardiansOf(
  Iterable<Guardian> guardians, {
  DateTime? now,
}) {
  return guardians
      .where((guardian) => isGuardianActive(guardian, now: now))
      .toList(growable: false);
}

final guardianLoadStatusProvider = StateProvider<GuardianLoadStatus>(
  (ref) => GuardianLoadStatus.loading,
);
final whoAddedMeLoadStatusProvider = StateProvider<GuardianLoadStatus>(
  (ref) => GuardianLoadStatus.loading,
);

// Repository Provider
final guardianRepositoryProvider = Provider<GuardianRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  return GuardianRepository(supabaseService);
});

// Guardians State Notifier (My added guardians)
class GuardiansNotifier extends StateNotifier<List<Guardian>> {
  final GuardianRepository _guardianRepository;
  final Ref _ref;

  GuardiansNotifier(this._guardianRepository, this._ref) : super([]) {
    refreshGuardians();
  }

  Future<void> refreshGuardians() async {
    _ref.read(guardianLoadStatusProvider.notifier).state =
        GuardianLoadStatus.loading;
    try {
      final list = await _guardianRepository.getMyGuardians();
      state = list;
      _ref.read(guardianLoadStatusProvider.notifier).state =
          GuardianLoadStatus.data;
    } catch (_) {
      _ref.read(guardianLoadStatusProvider.notifier).state =
          GuardianLoadStatus.error;
    }
  }

  Future<void> inviteGuardian(
    String usernameOrEmail,
    Map<String, bool> permissions,
  ) async {
    await _guardianRepository.addGuardian(usernameOrEmail, permissions);
    await refreshGuardians();
  }

  Future<void> removeGuardian(String guardianRelationId) async {
    await _guardianRepository.deleteGuardian(guardianRelationId);
    await refreshGuardians();
  }

  Future<void> updateGuardianPermissions(
    String guardianRelationId,
    Map<String, bool> permissions,
    String storageOption,
  ) async {
    await _guardianRepository.updatePermissions(
      guardianRelationId,
      permissions: permissions,
      storageOption: storageOption,
    );
    await refreshGuardians();
  }

  Future<void> updateGuardianDuration(
    String guardianRelationId, {
    required DateTime? expiresAt,
    bool reactivateIfExpired = false,
  }) async {
    await _guardianRepository.updateGuardianDuration(
      guardianRelationId,
      expiresAt: expiresAt,
      reactivateIfExpired: reactivateIfExpired,
    );
    await refreshGuardians();
  }

  Future<void> initiateRoleSwap(
    String guardianRelationId, {
    Map<String, dynamic>? newPermissions,
  }) async {
    await _guardianRepository.initiateSwap(
      guardianRelationId,
      newPermissions: newPermissions,
    );
    await refreshGuardians();
    await _ref.read(whoAddedMeProvider.notifier).refresh();
  }

  Future<void> breakGuardian(String guardianRelationId) async {
    await _guardianRepository.breakGuardian(guardianRelationId);
    await refreshGuardians();
  }
}

// Global Provider for my Guardians
final guardianProvider =
    StateNotifierProvider<GuardiansNotifier, List<Guardian>>((ref) {
      final repo = ref.watch(guardianRepositoryProvider);
      return GuardiansNotifier(repo, ref);
    });

// Who Added Me Notifier
class WhoAddedMeNotifier extends StateNotifier<List<Guardian>> {
  final GuardianRepository _guardianRepository;
  final Ref _ref;

  WhoAddedMeNotifier(this._guardianRepository, this._ref) : super([]) {
    refresh();
  }

  Future<void> refresh() async {
    _ref.read(whoAddedMeLoadStatusProvider.notifier).state =
        GuardianLoadStatus.loading;
    try {
      final list = await _guardianRepository.getWhoAddedMe();
      state = list;
      _ref.read(whoAddedMeLoadStatusProvider.notifier).state =
          GuardianLoadStatus.data;
    } catch (_) {
      _ref.read(whoAddedMeLoadStatusProvider.notifier).state =
          GuardianLoadStatus.error;
    }
  }

  Future<void> accept(String relationId) async {
    await _guardianRepository.acceptInvitation(relationId);
    await refresh();
    await _ref.read(guardianProvider.notifier).refreshGuardians();
  }

  Future<void> reject(String relationId) async {
    await _guardianRepository.deleteGuardian(relationId);
    await refresh();
  }
}

final whoAddedMeProvider =
    StateNotifierProvider<WhoAddedMeNotifier, List<Guardian>>((ref) {
      final repo = ref.watch(guardianRepositoryProvider);
      return WhoAddedMeNotifier(repo, ref);
    });

/// Mengambil ID user lawan dari relasi Guardian secara konsisten.
String guardianPeerUserId(Guardian guardian, String? currentUserId) {
  if (guardian.guardianId.isNotEmpty && guardian.guardianId != currentUserId) {
    return guardian.guardianId;
  }
  if (guardian.ownerId.isNotEmpty && guardian.ownerId != currentUserId) {
    return guardian.ownerId;
  }
  return guardian.guardianId;
}

List<Guardian> _filterGuardiansForActiveMode(Ref ref, List<Guardian> guardians) {
  final gate = ref.watch(sessionVisibilityGateProvider);
  final currentUserId = ref.watch(authProvider.select((s) => s.user?.id));
  return gate.filterGuardians(guardians, currentUserId: currentUserId);
}

/// Daftar Guardian saya yang tersaring sesuai jalur sesi aktif:
/// - Master: tampil penuh
/// - Tamu: Guardian non-vault tampil normal; Guardian dalam Private Vault tersaring keluar
/// - Duress: kosong total
final visibleMyGuardiansProvider = Provider<List<Guardian>>((ref) {
  final guardians = ref.watch(guardianProvider);
  return _filterGuardiansForActiveMode(ref, guardians);
});

/// Daftar relasi "Siapa yang Menambahkan Saya" yang tersaring sesuai jalur sesi aktif.
final visibleWhoAddedMeProvider = Provider<List<Guardian>>((ref) {
  final list = ref.watch(whoAddedMeProvider);
  return _filterGuardiansForActiveMode(ref, list);
});

/// Provider jumlah undangan guardian masuk yang masih menunggu persetujuan (pending & !isExpired).
final pendingIncomingGuardianCountProvider = Provider<int>((ref) {
  if (ref.watch(authProvider).isDuressActive) return 0;
  final visibleWhoAddedMe = ref.watch(visibleWhoAddedMeProvider);
  return visibleWhoAddedMe
      .where((g) => g.status == 'pending' && !g.isExpired)
      .length;
});

/// Provider boolean helper untuk menampilkan indikator dot pada AppBar dan Tab Menjaga Siapa.
final hasPendingIncomingGuardiansProvider = Provider<bool>((ref) {
  return ref.watch(pendingIncomingGuardianCountProvider) > 0;
});

/// Menentukan apakah Tab Guardian pada Bottom Navigation wajib ditampilkan.
///
/// Berdasarkan prinsip kestabilan memori spasial navigasi bawah (P1-1),
/// Bottom Navigation mempertahankan 4 tab secara stabil. Provider ini
/// selalu mengembalikan true untuk kompatibilitas.
final shouldShowGuardianTabProvider = Provider<bool>((ref) {
  return true;
});

