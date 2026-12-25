import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';

void main() {
  group('B8 — Optimasi UI Perangkat Kelas Bawah', () {
    test('formatCallDurationClock memformat detik secara deterministik', () {
      expect(formatCallDurationClock(-5), '00:00');
      expect(formatCallDurationClock(0), '00:00');
      expect(formatCallDurationClock(5), '00:05');
      expect(formatCallDurationClock(59), '00:59');
      expect(formatCallDurationClock(65), '01:05');
      expect(formatCallDurationClock(3661), '61:01');
    });

    testWidgets(
      'CallWeakConnectionChip merender tanpa BackdropFilter dan menjaga Semantics liveRegion',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: const Scaffold(
              body: Center(child: CallWeakConnectionChip()),
            ),
          ),
        );

        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.byKey(const Key('call_weak_connection_chip')), findsOneWidget);
        expect(find.text('Koneksi lemah'), findsOneWidget);
        final semantics = tester.getSemantics(
          find.byType(CallWeakConnectionChip),
        );
        expect(semantics.label, 'Koneksi lemah');
      },
    );

    testWidgets(
      'CallFloatingPipView memperbarui durasi via ValueListenable tanpa rebuild induk',
      (tester) async {
        final durationSeconds = ValueNotifier<int>(5);
        addTearDown(durationSeconds.dispose);
        var parentBuildCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  parentBuildCount++;
                  return CallFloatingPipView(
                    isVideoCall: false,
                    chatName: 'Budi',
                    statusText: '00:00',
                    durationSecondsListenable: durationSeconds,
                  );
                },
              ),
            ),
          ),
        );

        expect(parentBuildCount, 1);
        expect(find.text('00:05'), findsOneWidget);

        durationSeconds.value = 6;
        await tester.pump();

        expect(parentBuildCount, 1);
        expect(find.text('00:06'), findsOneWidget);
      },
    );

    test('Struktural: _startDurationTimer tanpa setState dan CallWeakConnectionChip tanpa BackdropFilter', () {
      final src = File(
        'lib/features/chat/screens/call_screen.dart',
      ).readAsStringSync();

      final timerStart = src.indexOf('void _startDurationTimer()');
      expect(timerStart, greaterThan(-1));
      final timerEnd = src.indexOf('void _sendCurrentMediaState()', timerStart);
      expect(timerEnd, greaterThan(timerStart));
      final timerBody = src.substring(timerStart, timerEnd);
      expect(timerBody.contains('setState('), isFalse);
      expect(timerBody.contains('_callDurationSeconds'), isTrue);

      final chipStart = src.indexOf('class CallWeakConnectionChip');
      expect(chipStart, greaterThan(-1));
      final chipEnd = src.indexOf('class CallRemoteVideoPlaceholder', chipStart);
      expect(chipEnd, greaterThan(chipStart));
      final chipBody = src.substring(chipStart, chipEnd);
      expect(chipBody.contains('BackdropFilter'), isFalse);
    });
  });
}
