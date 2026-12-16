import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mekaar_chat/data/services/push_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Opsi 2 — Kebijakan Notifikasi Mode Duress vs Mode Tamu (Decoy)', () {
    test('Mode Duress senyap total 100% kecuali device_command', () {
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'message',
          isVaultRestricted: false,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'message',
          isVaultRestricted: true,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'call',
          isVaultRestricted: false,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'call',
          isVaultRestricted: true,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'sos',
          isVaultRestricted: false,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'device_command',
          isVaultRestricted: false,
        ),
        isFalse,
      );
    });

    test('Mode Tamu (decoy) membungkam Vault & semua panggilan, namun chat non-Vault & SOS normal', () {
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'message',
          isVaultRestricted: true,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'message',
          isVaultRestricted: false,
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'call',
          isVaultRestricted: false,
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'call',
          isVaultRestricted: true,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'sos',
          isVaultRestricted: false,
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'device_command',
          isVaultRestricted: false,
        ),
        isFalse,
      );
    });

    test('Mode Master mengizinkan seluruh notifikasi berjalan normal', () {
      for (final type in ['message', 'call', 'sos', 'device_command']) {
        for (final isVault in [false, true]) {
          expect(
            PushNotificationService.shouldSuppressNotificationForSessionMode(
              sessionMode: 'master',
              type: type,
              isVaultRestricted: isVault,
            ),
            isFalse,
          );
        }
      }
    });

    test('syncSessionUnlockMode & getSessionUnlockMode menormalisasi dan menyimpan state', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await PushNotificationService.getSessionUnlockMode(), 'master');

      await PushNotificationService.syncSessionUnlockMode('duress');
      expect(await PushNotificationService.getSessionUnlockMode(), 'duress');

      await PushNotificationService.syncSessionUnlockMode('decoy');
      expect(await PushNotificationService.getSessionUnlockMode(), 'decoy');

      await PushNotificationService.syncSessionUnlockMode('unknown_mode');
      expect(await PushNotificationService.getSessionUnlockMode(), 'master');
    });
  });
}
