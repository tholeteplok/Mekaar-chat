import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_audio_output_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Temuan #28 & #31 — Matriks Keputusan Proximity & Keep-Screen-On', () {
    test('Baris 1 (T31): Panggilan video di rute apa pun (termasuk earpiece) menonaktifkan proximity & mempertahankan keep-screen-on', () {
      for (final kind in [
        audioOutputEarpiece,
        audioOutputSpeaker,
        audioOutputBluetooth,
        audioOutputWiredHeadset,
      ]) {
        final policy = resolveCallScreenWakePolicy(
          isCallActive: true,
          isMinimized: false,
          isVideoCall: true,
          audioOutputKind: kind,
        );

        expect(
          policy.enableProximity,
          isFalse,
          reason: 'Proximity wajib nonaktif untuk panggilan video pada rute $kind',
        );
        expect(
          policy.keepScreenOn,
          isTrue,
          reason: 'Keep-screen-on wajib aktif untuk panggilan video pada rute $kind',
        );
      }
    });

    test('Baris 2: Panggilan suara dengan rute earpiece mengaktifkan proximity dan melepas keep-screen-on', () {
      final policy = resolveCallScreenWakePolicy(
        isCallActive: true,
        isMinimized: false,
        isVideoCall: false,
        audioOutputKind: audioOutputEarpiece,
      );

      expect(policy.enableProximity, isTrue);
      expect(policy.keepScreenOn, isFalse);
    });

    test('Baris 3: Panggilan suara dengan rute speaker/bluetooth/wired menonaktifkan proximity dan mengaktifkan keep-screen-on', () {
      for (final kind in [
        audioOutputSpeaker,
        audioOutputBluetooth,
        audioOutputWiredHeadset,
      ]) {
        final policy = resolveCallScreenWakePolicy(
          isCallActive: true,
          isMinimized: false,
          isVideoCall: false,
          audioOutputKind: kind,
        );

        expect(
          policy.enableProximity,
          isFalse,
          reason: 'Proximity wajib nonaktif untuk rute $kind',
        );
        expect(
          policy.keepScreenOn,
          isTrue,
          reason: 'Keep-screen-on wajib aktif untuk rute $kind',
        );
      }
    });

    test('Baris 4: Panggilan diminimalkan (PiP) melepas proximity dan keep-screen-on untuk suara & video', () {
      for (final isVideo in [false, true]) {
        for (final kind in [
          audioOutputEarpiece,
          audioOutputSpeaker,
          audioOutputBluetooth,
          audioOutputWiredHeadset,
        ]) {
          final policy = resolveCallScreenWakePolicy(
            isCallActive: true,
            isMinimized: true,
            isVideoCall: isVideo,
            audioOutputKind: kind,
          );

          expect(policy.enableProximity, isFalse);
          expect(policy.keepScreenOn, isFalse);
        }
      }
    });

    test('Baris 5: Panggilan tidak aktif / dispose melepas proximity dan keep-screen-on', () {
      for (final isVideo in [false, true]) {
        final policy = resolveCallScreenWakePolicy(
          isCallActive: false,
          isMinimized: false,
          isVideoCall: isVideo,
          audioOutputKind: audioOutputEarpiece,
        );

        expect(policy.enableProximity, isFalse);
        expect(policy.keepScreenOn, isFalse);
      }
    });
  });

  group('Temuan #29 (T29-1) — Gerbang Presentasi Notifikasi Saat Panggilan Aktif', () {
    test('Menekan presentasi notifikasi pesan saat hasActiveCallSession true', () {
      expect(
        shouldSuppressMessagePresentationDuringCall(
          hasActiveCallSession: true,
          activeCallId: null,
        ),
        isTrue,
      );
    });

    test('Menekan presentasi notifikasi pesan saat activeCallId terisi meski overlay session false', () {
      expect(
        shouldSuppressMessagePresentationDuringCall(
          hasActiveCallSession: false,
          activeCallId: 'call-123',
        ),
        isTrue,
      );
    });

    test('Mengizinkan presentasi notifikasi pesan saat tidak ada sesi maupun callId aktif', () {
      expect(
        shouldSuppressMessagePresentationDuringCall(
          hasActiveCallSession: false,
          activeCallId: null,
        ),
        isFalse,
      );
      expect(
        shouldSuppressMessagePresentationDuringCall(
          hasActiveCallSession: false,
          activeCallId: '   ',
        ),
        isFalse,
      );
    });

    test('ActiveCallOverlayController memperbarui hasActiveSession sepanjang siklus start/minimize/maximize/end', () {
      final controller = ActiveCallOverlayController();
      expect(controller.state.hasActiveSession, isFalse);

      controller.startSession(
        const ActiveCallSession(
          callId: 'c-1',
          roomId: 'r-1',
          chatName: 'Mika',
          callerId: 'u-1',
          receiverId: 'u-2',
          isCaller: true,
          callType: 'voice',
          sessionKey: 'sess-1',
        ),
      );
      expect(controller.state.hasActiveSession, isTrue);
      expect(controller.state.isMinimized, isFalse);

      controller.minimize();
      expect(controller.state.hasActiveSession, isTrue);
      expect(controller.state.isMinimized, isTrue);

      controller.maximize();
      expect(controller.state.hasActiveSession, isTrue);
      expect(controller.state.isMinimized, isFalse);

      controller.endSession(expectedSessionKey: 'sess-1');
      expect(controller.state.hasActiveSession, isFalse);
      controller.dispose();
    });
  });
}
