import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';

class FakeAuthRepository extends Fake implements AuthRepository {
  final String primaryPin;
  final String decoyPin;

  FakeAuthRepository({
    this.primaryPin = '123456',
    this.decoyPin = '654321',
  });

  @override
  Future<bool> validatePIN(String pin) async => pin == primaryPin;

  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == decoyPin;

  @override
  Future<void> clearPinLockout() async {}

  @override
  Future<void> saveUnlockMode(String mode) async {}

  @override
  Future<DateTime> getServerTime() async => DateTime.now().toUtc();

  @override
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {}
}

void main() {
  group('P0-4: Strict Rejection PIN Tamu saat Deaktivasi SOS (Duress dihapus)', () {
    late ProviderContainer container;
    late FakeAuthRepository fakeRepo;

    setUp(() {
      fakeRepo = FakeAuthRepository(primaryPin: '123456', decoyPin: '654321');
      container = ProviderContainer(
        overrides: [
          authRepositoryProvider.overrideWithValue(fakeRepo),
        ],
      );
    });

    tearDown(() {
      container.dispose();
    });

    test('allowDecoy: false (mode SOS) menolak PIN Tamu', () async {
      final authNotifier = container.read(authProvider.notifier);

      final result = await authNotifier.validatePIN('654321', allowDecoy: false);

      expect(result, isFalse, reason: 'PIN Tamu dilarang mematikan sesi darurat SOS');
    });

    test('allowDecoy: false (mode SOS) tetap menerima Primary PIN asli', () async {
      final authNotifier = container.read(authProvider.notifier);

      final result = await authNotifier.validatePIN('123456', allowDecoy: false);

      expect(result, isTrue, reason: 'Hanya PIN Utama asli yang dapat menonaktifkan SOS');
    });
  });
}
