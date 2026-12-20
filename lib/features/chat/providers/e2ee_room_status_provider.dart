import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/protocol_v2_service.dart';

enum E2eeRoomStatus {
  preparing,
  negotiating,
  ready,
  peerMissingKey,
  groupServerEncrypted,
  groupE2eeReady,
  v2Ready,
  v2DowngradeBlocked;

  bool get isE2ee =>
      this == E2eeRoomStatus.ready ||
      this == E2eeRoomStatus.groupE2eeReady ||
      this == E2eeRoomStatus.v2Ready;
}

class E2eeRoomStatusNotifier extends StateNotifier<E2eeRoomStatus> {
  final String _roomId;

  E2eeRoomStatusNotifier(this._roomId) : super(E2eeRoomStatus.preparing) {
    initializeRoomSecurity();
  }

  void configureForRoom({required bool isGroup, int encryptionVersion = 0}) {
    if (!mounted) return;
    if (isGroup) {
      if (encryptionVersion >= 1) {
        state = E2eeRoomStatus.groupE2eeReady;
      } else {
        state = E2eeRoomStatus.groupServerEncrypted;
      }
    } else if (ProtocolV2Service.instance.isEnabled && encryptionVersion >= 2) {
      state = ProtocolV2Service.instance.isEngineReady
          ? E2eeRoomStatus.v2Ready
          : E2eeRoomStatus.v2DowngradeBlocked;
    } else if (state == E2eeRoomStatus.groupServerEncrypted ||
        state == E2eeRoomStatus.groupE2eeReady ||
        state == E2eeRoomStatus.v2Ready ||
        state == E2eeRoomStatus.v2DowngradeBlocked ||
        state == E2eeRoomStatus.preparing) {
      initializeRoomSecurity(encryptionVersion: encryptionVersion);
    }
  }

  Future<void> initializeRoomSecurity({bool isGroup = false, int encryptionVersion = 0}) async {
    if (!mounted) return;
    if (isGroup) {
      if (encryptionVersion >= 1) {
        state = E2eeRoomStatus.groupE2eeReady;
        unawaited(E2eeService.instance.ensureIdentity());
      } else {
        state = E2eeRoomStatus.groupServerEncrypted;
      }
      return;
    }

    // Protokol v2 (D-8 A): bila room sudah v2, jangan pernah downgrade diam-diam ke v1.
    if (ProtocolV2Service.instance.isEnabled && encryptionVersion >= 2) {
      state = ProtocolV2Service.instance.isEngineReady
          ? E2eeRoomStatus.v2Ready
          : E2eeRoomStatus.v2DowngradeBlocked;
      return;
    }

    state = E2eeRoomStatus.preparing;

    // Jeda singkat tahap 1 agar banner animasi terlihat tenang oleh pengguna
    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;

    // 1. Pastikan identitas lokal E2EE sudah siap
    await E2eeService.instance.ensureIdentity();
    if (!mounted) return;

    state = E2eeRoomStatus.negotiating;
    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;

    // 2. Tes derivasi enkripsi kamar
    try {
      final testResult = await E2eeService.instance.encryptForRoom(_roomId, 'test-handshake');
      if (!mounted) return;
      if (testResult == null) {
        state = E2eeRoomStatus.peerMissingKey;
        return;
      }
    } catch (_) {
      // Network error atau peer key belum tersedia — jangan crash,
      // biarkan user retry via tombol di UI.
      if (!mounted) return;
      state = E2eeRoomStatus.peerMissingKey;
      return;
    }

    // Tahap 3: Selesai, percakapan aman sudah siap
    state = E2eeRoomStatus.ready;
  }

  void retry({bool isGroup = false}) {
    initializeRoomSecurity(isGroup: isGroup);
  }
}

final e2eeRoomStatusProvider = StateNotifierProvider.autoDispose.family<
    E2eeRoomStatusNotifier, E2eeRoomStatus, String>((ref, roomId) {
  return E2eeRoomStatusNotifier(roomId);
});
