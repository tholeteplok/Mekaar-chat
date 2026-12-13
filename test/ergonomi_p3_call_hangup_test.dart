import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket P3 — ERG-05/06a Akhiri Panggilan', () {
    for (final isVideo in const [false, true]) {
      testWidgets(
        'T-P3-1: Mini PiP (${isVideo ? "video" : "suara"}) akhiri >=48x48dp, ketuk akhiri=hangup, ketuk permukaan=maximize, seret dari akhiri=pindah tanpa hangup',
        (tester) async {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          int hangupCalls = 0;
          int maximizeCalls = 0;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: CallFloatingPipView(
                  isVideoCall: isVideo,
                  chatName: 'Budi',
                  statusText: '00:42',
                  onMaximize: () => maximizeCalls++,
                  onHangup: () => hangupCalls++,
                ),
              ),
            ),
          );
          await tester.pump();

          final hangupFinder = find.bySemanticsLabel('Akhiri panggilan');
          expect(hangupFinder, findsOneWidget);
          final hangupRect = tester.getRect(hangupFinder);
          expect(hangupRect.width, greaterThanOrEqualTo(48.0));
          expect(hangupRect.height, greaterThanOrEqualTo(48.0));

          // 1. Seret mulai dari tombol akhiri -> PiP berpindah, tidak hangup/maximize
          final gesture = await tester.startGesture(hangupRect.center);
          await tester.pump();
          await gesture.moveBy(const Offset(-40, 30));
          await tester.pump();
          await gesture.moveBy(const Offset(-120, 90));
          await tester.pump();
          await gesture.up();
          await tester.pumpAndSettle();
          await tester.pumpAndSettle();
          expect(hangupCalls, equals(0));
          expect(maximizeCalls, equals(0));

          final movedHangupRect = tester.getRect(hangupFinder);
          expect(
            (movedHangupRect.center - hangupRect.center).distance,
            greaterThan(40.0),
          );

          // 2. Ketuk permukaan PiP (pada teks durasi) -> maximize
          await tester.tap(find.text('00:42'));
          await tester.pump();
          expect(maximizeCalls, equals(1));
          expect(hangupCalls, equals(0));

          // 3. Ketuk tombol akhiri -> hangup (tanpa konfirmasi), tidak maximize lagi
          await tester.tap(find.byIcon(MekaarIcons.callEnd));
          await tester.pump();
          expect(hangupCalls, equals(1));
          expect(maximizeCalls, equals(1));
        },
      );
    }

    testWidgets(
      'T-P3-2: Panggilan suara = 3 kolom (tanpa Kamera) & jarak pusat Mikrofon <-> Akhiri >= 96dp @360dp',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: CallScreen(
                callId: 'p3-voice',
                roomId: 'room-p3-voice',
                chatName: 'Ayu',
                callerId: 'u1',
                receiverId: 'u2',
                isCaller: true,
                callType: 'voice',
                isMinimized: false,
                onMinimize: () {},
                onMaximize: () {},
                onCallClosed: () {},
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Kamera'), findsNothing);
        expect(find.text('Kamera Mati'), findsNothing);

        final audioRect = tester.getRect(find.text('Earpiece'));
        final muteRect = tester.getRect(find.text('Mikrofon'));
        final hangupRect = tester.getRect(find.text('Akhiri'));

        expect(audioRect.center.dx, lessThan(muteRect.center.dx));
        expect(muteRect.center.dx, lessThan(hangupRect.center.dx));
        expect(
          (hangupRect.center.dx - muteRect.center.dx).abs(),
          greaterThanOrEqualTo(96.0),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'T-P3-2: Panggilan video = 4 kolom (Rute|Mikrofon|Kamera|Akhiri) jarak pusat Mikrofon <-> Akhiri >= 96dp @360dp',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: CallScreen(
                callId: 'p3-video',
                roomId: 'room-p3-video',
                chatName: 'Bima',
                callerId: 'u1',
                receiverId: 'u2',
                isCaller: true,
                callType: 'video',
                isMinimized: false,
                onMinimize: () {},
                onMaximize: () {},
                onCallClosed: () {},
              ),
            ),
          ),
        );
        await tester.pump();

        final speakerRect = tester.getRect(find.text('Speaker'));
        final muteRect = tester.getRect(find.text('Mikrofon'));
        final camRect = tester.getRect(find.text('Kamera'));
        final hangupRect = tester.getRect(find.text('Akhiri'));

        expect(speakerRect.center.dx, lessThan(muteRect.center.dx));
        expect(muteRect.center.dx, lessThan(camRect.center.dx));
        expect(camRect.center.dx, lessThan(hangupRect.center.dx));
        expect(
          (hangupRect.center.dx - muteRect.center.dx).abs(),
          greaterThanOrEqualTo(96.0),
        );

        // Interleaving: resolveCallControlsVisibility saat sembunyi/tampil & accessibleNavigation
        expect(
          resolveCallControlsVisibility(
            canHideControls: true,
            controlsVisible: false,
            accessibleNavigation: false,
          ),
          isFalse,
        );
        expect(
          resolveCallControlsVisibility(
            canHideControls: true,
            controlsVisible: true,
            accessibleNavigation: false,
          ),
          isTrue,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
