import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';

class FakeDualPinAuthRepository extends Fake implements AuthRepository {
  String primaryPin;
  String? duressPin;
  String? decoyPin;
  String lastSavedUnlockMode = 'master';

  FakeDualPinAuthRepository({
    this.primaryPin = '111111',
    this.duressPin = '999999',
    this.decoyPin = '888888',
  });

  @override
  Future<bool> validatePIN(String pin) async => pin == primaryPin;

  @override
  Future<bool> validateDuressPIN(String pin) async => pin == duressPin;

  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == decoyPin;

  @override
  Future<void> clearPinLockout() async {}

  @override
  Future<void> saveUnlockMode(String mode) async {
    lastSavedUnlockMode = mode;
  }

  @override
  Future<void> saveDuressUnlockStatus(bool status) async {
    lastSavedUnlockMode = status ? 'duress' : 'master';
  }

  @override
  Future<DateTime> getServerTime() async => DateTime.now();

  @override
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {}

  @override
  Future<void> setPIN(String pin) async {
    primaryPin = pin;
  }

  @override
  Future<void> setDuressPIN(String pin) async {
    duressPin = pin;
  }

  @override
  Future<void> setDecoyPIN(String pin) async {
    decoyPin = pin;
  }

  @override
  Future<bool> isDecoyEnabled() async => decoyPin != null && decoyPin!.isNotEmpty;

  @override
  Future<void> disableDecoyPIN() async {
    decoyPin = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Arsitektur 2-Slot PIN (Master & Guest/Decoy)', () {
    late ProviderContainer container;
    late FakeDualPinAuthRepository fakeRepo;

    setUp(() {
      fakeRepo = FakeDualPinAuthRepository(
        primaryPin: '111111',
        decoyPin: '222222',
      );
      container = ProviderContainer(
        overrides: [
          authRepositoryProvider.overrideWithValue(fakeRepo),
        ],
      );
    });

    tearDown(() {
      container.dispose();
    });

    test('1. Validasi Master PIN membuka AuthUnlockMode.master (Normal, Non-Decoy)', () async {
      final authNotifier = container.read(authProvider.notifier);

      final result = await authNotifier.validatePIN('111111');

      expect(result, isTrue);
      final state = container.read(authProvider);
      expect(state.unlockMode, equals(AuthUnlockMode.master));
      expect(state.isDecoyActive, isFalse);
      expect(fakeRepo.lastSavedUnlockMode, equals('master'));
    });

    test('2. Validasi Guest/Decoy PIN membuka AuthUnlockMode.decoy (Decoy Aktif, Tanpa SOS)', () async {
      final authNotifier = container.read(authProvider.notifier);

      final result = await authNotifier.validatePIN('222222');

      expect(result, isTrue);
      final state = container.read(authProvider);
      expect(state.unlockMode, equals(AuthUnlockMode.decoy));
      expect(state.isDecoyActive, isTrue);
      expect(fakeRepo.lastSavedUnlockMode, equals('decoy'));
    });

    test('3. allowDecoy: false menolak Decoy PIN (mis. proteksi aksi sensitif di dalam sheet)', () async {
      final authNotifier = container.read(authProvider.notifier);

      final result = await authNotifier.validatePIN('222222', allowDecoy: false);

      expect(result, isFalse);
    });

    test('4. Pencegahan bentrok PIN (Collision Prevention antar-slot PIN)', () async {
      final authNotifier = container.read(authProvider.notifier);

      // Decoy PIN tidak boleh sama dengan Master PIN
      expect(
        () => authNotifier.setupDecoyPIN('111111'),
        throwsA(isA<Exception>()),
      );
    });
  });
}
