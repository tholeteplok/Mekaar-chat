import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';

void main() {
  group('Temuan #30 — Eliminasi Balapan Buka-Vault pada Panggilan Masuk', () {
    test('T30-1: IncomingCallPresentationGuard menegakkan klaim satu-kali dan memblokir selama unlocking', () {
      final guard = IncomingCallPresentationGuard();

      // Klaim pertama berhasil
      expect(guard.tryClaim('call-vault-1', ownerToken: 'tok-1'), isTrue);
      expect(guard.isShowing('call-vault-1'), isTrue);

      // Penampil kedua untuk callId sama ditolak
      expect(guard.tryClaim('call-vault-1', ownerToken: 'tok-other'), isFalse);

      // Selama dialog buka-Vault aktif, call baru tidak boleh men-push rute di atas dialog
      guard.setUnlockingVault(true);
      expect(guard.tryClaim('call-other-2'), isFalse);

      guard.setUnlockingVault(false);
      // Release tanpa token atau dengan token salah ditolak (kontrak token §8)
      expect(guard.release('call-vault-1'), isFalse);
      expect(guard.release('call-vault-1', ownerToken: 'tok-wrong'), isFalse);
      expect(guard.isShowing('call-vault-1'), isTrue);

      expect(guard.release('call-vault-1', ownerToken: 'tok-1'), isTrue);
      expect(guard.isShowing('call-vault-1'), isFalse);
      expect(guard.tryClaim('call-vault-1', ownerToken: 'tok-2'), isTrue);
    });

    test('T30-1 Struktural: Kedua penampil merujuk incomingCallPresentationGuardProvider & tidak ada jalur push ke-3', () {
      final libDir = Directory('lib');
      final pushMatches = <String>[];

      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final content = entity.readAsStringSync();
        if (content.contains('IncomingCallScreen(') &&
            !normalized.endsWith('incoming_call_screen.dart')) {
          pushMatches.add(normalized);
          expect(
            content.contains('incomingCallPresentationGuardProvider'),
            isTrue,
            reason:
                '$normalized men-push IncomingCallScreen sehingga WAJIB memakai incomingCallPresentationGuardProvider',
          );
        }
      }

      expect(
        pushMatches,
        containsAll(<String>[
          'lib/features/chat/providers/call_invitation_listener.dart',
          'lib/main.dart',
        ]),
      );
      expect(pushMatches.length, 2);
    });

    test('T30-2: AutoLockController menunda penguncian selama buka-Vault panggilan masuk', () {
      final controller = AutoLockController();
      expect(controller.isIncomingCallVaultUnlocking, isFalse);
      expect(controller.hasDeferredLockRequest, isFalse);
      expect(controller.deferLockIfUnlockingVault(), isFalse);

      controller.setIncomingCallVaultUnlocking(true);
      expect(controller.isIncomingCallVaultUnlocking, isTrue);

      // Saat auto-lock memicu di tengah buka-Vault, permintaan ditunda (tidak menggeser dialog)
      expect(controller.deferLockIfUnlockingVault(), isTrue);
      expect(controller.hasDeferredLockRequest, isTrue);
      expect(controller.isLockScreenActive, isFalse);

      controller.setIncomingCallVaultUnlocking(false);
      expect(controller.consumeDeferredLockRequest(), isTrue);
      expect(controller.hasDeferredLockRequest, isFalse);
    });

    test('T30-3: Pengawas status menolak pop layar saat isUnlockingVault aktif', () {
      for (final status in ['missed', 'ended', 'failed', 'declined']) {
        expect(
          shouldPopIncomingCallOnTerminalStatus(
            status: status,
            isUnlockingVault: true,
          ),
          isFalse,
          reason: 'Status $status saat unlocking wajib ditahan (tidak pop)',
        );
        expect(
          shouldPopIncomingCallOnTerminalStatus(
            status: status,
            isUnlockingVault: false,
          ),
          isTrue,
          reason: 'Status $status tanpa unlocking langsung menutup layar',
        );
      }

      expect(
        shouldPopIncomingCallOnTerminalStatus(
          status: 'ringing',
          isUnlockingVault: false,
        ),
        isFalse,
      );
      expect(
        shouldPopIncomingCallOnTerminalStatus(
          status: 'calling',
          isUnlockingVault: false,
        ),
        isFalse,
      );
    });

    test('T30-4: Keputusan pasca-buka Vault mendeteksi akhir panggilan eksplisit atau lanjut jawab', () {
      expect(
        isCallTerminalAfterVaultUnlock(
          endedWhileUnlocking: true,
          latestDbStatus: 'ringing',
        ),
        isTrue,
      );
      for (final terminal in ['missed', 'ended', 'failed', 'declined']) {
        expect(
          isCallTerminalAfterVaultUnlock(
            endedWhileUnlocking: false,
            latestDbStatus: terminal,
          ),
          isTrue,
        );
      }
      expect(
        isCallTerminalAfterVaultUnlock(
          endedWhileUnlocking: false,
          latestDbStatus: 'ringing',
        ),
        isFalse,
      );
      expect(
        isCallTerminalAfterVaultUnlock(
          endedWhileUnlocking: false,
          latestDbStatus: 'calling',
        ),
        isFalse,
      );
    });
  });
}
