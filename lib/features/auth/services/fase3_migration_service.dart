import '../../../data/repositories/auth_repository.dart';
import '../providers/auto_lock_provider.dart';

enum LegacyMigrationGroup {
  /// Kelompok 1: Master + Guest PIN sudah ada.
  masterAndGuest,

  /// Kelompok 2: Hanya Master PIN yang ada (belum ada PIN kedua).
  masterOnly,

  /// Kelompok 3: Belum memiliki PIN sama sekali.
  noPin,
}

class Fase3MigrationOutcome {
  final LegacyMigrationGroup group;
  final bool duressRemovedNotice;
  final bool autoLockClampedNotice;
  final bool requiresSecondPinGate;

  const Fase3MigrationOutcome({
    required this.group,
    this.duressRemovedNotice = false,
    this.autoLockClampedNotice = false,
    this.requiresSecondPinGate = false,
  });
}

/// Orkestrator migrasi pengguna lama Fase 3 (idempoten, kontak tidak berpindah).
///
/// - Kelompok 1 (master + guest): PIN lama tetap (termasuk yang lemah),
///   membuka pembaruan pertama dengan PIN guest sah, duress dihapus ber-pemberitahuan,
///   auto-lock `off`/`>1800s` di-clamp ke 30 menit ber-pemberitahuan.
/// - Kelompok 2 (hanya master): wajib menetapkan PIN kedua sekali di sesi master
///   melalui layar memblokir penuh (`GuestPinSetupGateScreen`, Keputusan #2 = A).
/// - Kelompok 3 (tanpa PIN): masuk registrasi dua PIN wajib + auto-lock bawaan 1 menit.
class Fase3MigrationService {
  Fase3MigrationService._();
  static final Fase3MigrationService instance = Fase3MigrationService._();

  Future<LegacyMigrationGroup> classifyAccount(AuthRepository authRepo) async {
    final hasMaster = await authRepo.isPINSet();
    if (!hasMaster) {
      return LegacyMigrationGroup.noPin;
    }
    final hasGuest = await authRepo.isDecoyEnabled();
    return hasGuest
        ? LegacyMigrationGroup.masterAndGuest
        : LegacyMigrationGroup.masterOnly;
  }

  Future<Fase3MigrationOutcome> runPostUnlockMigration({
    required AuthRepository authRepo,
    required AutoLockTimeoutNotifier autoLockNotifier,
    required bool isGuestSession,
    String? userId,
  }) async {
    final removedDuressNow =
        await authRepo.migrateAndDestroyDuressSlot(userId: userId);
    final duressNotice = removedDuressNow ||
        await authRepo.consumeDuressRemovedNotice(userId: userId);
    final autoLockNotice = await autoLockNotifier.consumeClampedNotice();

    final group = await classifyAccount(authRepo);
    if (group == LegacyMigrationGroup.noPin) {
      await autoLockNotifier.setTimeout(AutoLockTimeout.oneMinute);
    }

    return Fase3MigrationOutcome(
      group: group,
      duressRemovedNotice: duressNotice,
      autoLockClampedNotice: autoLockNotice,
      requiresSecondPinGate:
          !isGuestSession && group == LegacyMigrationGroup.masterOnly,
    );
  }
}
