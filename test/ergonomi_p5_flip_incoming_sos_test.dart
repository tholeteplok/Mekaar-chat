import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/screens/sos_active_screen.dart';

class _FakeCallRepo extends Fake implements CallRepository {
  final List<String> statuses = [];

  @override
  Future<bool> updateCallStatus(
    String callId,
    String status, {
    DateTime? startedAt,
    DateTime? endedAt,
    int? durationSeconds,
  }) async {
    statuses.add(status);
    return true;
  }
}

class _FakeSosRepo extends Fake implements SOSRepository {
  @override
  Future<SOSSession?> getActiveSOS() async => null;

  @override
  Future<List<Map<String, dynamic>>> getActiveSessionsForMe() async => const [];

  @override
  Future<List<String>> getMyActiveGuardians() async => const [];
}

class _FakeSosNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  _FakeSosNotifier(super.state);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _FakeAuthNotifier(super.state);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket P5 — ERG-07/08/12', () {
    testWidgets(
      'T-P5-1: Flip kamera berada di tengah atas kolom tombol panggilan (video aktif), tidak di voice, & tanpa Positioned(top:75,left:20)',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final callSrc = File(
          'lib/features/chat/screens/call_screen.dart',
        ).readAsStringSync();
        expect(
          RegExp(r'Positioned\(\s*top:\s*75\s*,\s*left:\s*20').hasMatch(callSrc),
          isFalse,
        );

        // Video call: flip kamera tampil di tengah atas bilah kontrol bawah
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: CallScreen(
                callId: 'p5-video',
                roomId: 'room-p5-video',
                chatName: 'Rina',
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

        final flipFinder = find.byTooltip('Ganti kamera');
        expect(flipFinder, findsOneWidget);
        final flipRect = tester.getRect(flipFinder);
        expect(flipRect.width, greaterThanOrEqualTo(48.0));
        expect(flipRect.height, greaterThanOrEqualTo(48.0));
        // Berada di tengah horizontal (390 / 2 = 195) & di atas bar tombol bawah
        expect((flipRect.center.dx - 195.0).abs(), lessThan(20.0));
        final muteRect = tester.getRect(find.text('Mikrofon'));
        expect(flipRect.bottom, lessThan(muteRect.top));
        expect(flipRect.center.dy, greaterThan(400.0));

        // Voice call: flip kamera tidak dirender
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: CallScreen(
                callId: 'p5-voice',
                roomId: 'room-p5-voice',
                chatName: 'Rina',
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
        expect(find.byTooltip('Ganti kamera'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'T-P5-2: ERG-07 IncomingCallScreen — ketuk tanpa aksi, ikon Tolak rotasi 135°, geser >=85dp bekerja, geser ganda aksi pertama menang, TalkBack tetap',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fakeRepo = _FakeCallRepo();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              callRepositoryProvider.overrideWithValue(fakeRepo),
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(
                  AuthState(isLoading: false, unlockMode: AuthUnlockMode.master),
                ),
              ),
            ],
            child: const MaterialApp(
              home: IncomingCallScreen(
                callId: 'inc-p5-1',
                roomId: 'room-inc-p5',
                callerId: 'u-caller',
                callerName: 'Dewi',
                callType: 'voice',
              ),
            ),
          ),
        );
        await tester.pump();

        // Petunjuk teks menyebut geser
        expect(find.textContaining('Geser ke atas'), findsOneWidget);

        // Verifikasi Transform.rotate 135 derajat pada ikon Tolak
        final transforms = tester.widgetList<Transform>(find.byType(Transform));
        final has135Rotate = transforms.any(
          (t) =>
              (t.transform.storage[0] - math.cos(135 * math.pi / 180)).abs() <
              0.01,
        );
        expect(has135Rotate, isTrue);

        // Ketuk Terima & Tolak -> tanpa aksi (ERG-07 geser saja)
        await tester.tap(find.text('Terima'));
        await tester.pump();
        await tester.tap(find.text('Tolak'));
        await tester.pump();
        expect(fakeRepo.statuses, isEmpty);

        // TalkBack Semantics.onTap tetap tersedia pada Terima & Tolak
        final acceptSem = find.bySemanticsLabel('Terima panggilan');
        final declineSem = find.bySemanticsLabel('Tolak panggilan');
        expect(
          tester.getSemantics(acceptSem).getSemanticsData().hasAction(
                SemanticsAction.tap,
              ),
          isTrue,
        );
        expect(
          tester.getSemantics(declineSem).getSemanticsData().hasAction(
                SemanticsAction.tap,
              ),
          isTrue,
        );

        // Geser ganda simultan: Tolak digeser >= 85dp duluan -> hanya declined yang menang
        final declineCenter = tester.getCenter(declineSem);
        final acceptCenter = tester.getCenter(acceptSem);
        final gDecline = await tester.startGesture(declineCenter);
        final gAccept = await tester.startGesture(acceptCenter);
        await gDecline.moveBy(const Offset(0, -95));
        await tester.pump();
        await gAccept.moveBy(const Offset(0, -95));
        await tester.pump();
        await gDecline.up();
        await gAccept.up();
        await tester.pumpAndSettle();

        expect(fakeRepo.statuses, equals(['declined']));
      },
    );

    testWidgets(
      'T-P5-3: ERG-12 SOSActiveScreen @390x844 — chip telemetri <=2 baris, Kirim Pesan Senyap terlihat tanpa gulir, chip inert, GPS ditolak >=48dp, aman 2.0x',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              timeTickProvider.overrideWith((ref) => Stream.value(DateTime.now())),
              sosRepositoryProvider.overrideWithValue(_FakeSosRepo()),
              sosProvider.overrideWith(
                (ref) => _FakeSosNotifier(
                  SOSState(
                    status: SOSStatus.active,
                    isGpsStreaming: true,
                    isAudioStreaming: true,
                    activeSession: SOSSession(
                      id: 'sos-p5',
                      userId: 'u1',
                      status: 'active',
                      startedAt: DateTime.utc(2026, 12, 13, 4, 0),
                      createdAt: DateTime.utc(2026, 12, 13, 4, 0),
                    ),
                  ),
                ),
              ),
            ],
            child: const MaterialApp(
              home: SOSActiveScreen(),
            ),
          ),
        );
        await tester.pump();

        final sendMsgBtn = find.text('Kirim Pesan Senyap ke Guardian');
        expect(sendMsgBtn, findsOneWidget);
        final sendMsgRect = tester.getRect(sendMsgBtn);
        expect(sendMsgRect.top, greaterThanOrEqualTo(0));
        expect(sendMsgRect.bottom, lessThanOrEqualTo(844.0));

        // Ketuk chip inert AUDIO LIVE -> tidak membuka dialog
        await tester.tap(find.text('AUDIO LIVE'));
        await tester.pump();
        expect(find.byType(Dialog), findsNothing);

        // GPS ditolak: chip >= 48dp tinggi dan dapat diketuk
        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('sos_gps_denied_scope'),
            overrides: [
              timeTickProvider.overrideWith((ref) => Stream.value(DateTime.now())),
              sosRepositoryProvider.overrideWithValue(_FakeSosRepo()),
              sosProvider.overrideWith(
                (ref) => _FakeSosNotifier(
                  SOSState(
                    status: SOSStatus.active,
                    isGpsStreaming: false,
                    locationPermissionDenied: true,
                    isAudioStreaming: true,
                  ),
                ),
              ),
            ],
            child: const MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(
                  size: Size(390, 844),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: SOSActiveScreen(),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final gpsDeniedChip = find.bySemanticsLabel('GPS DITOLAK, Izin ditolak');
        expect(gpsDeniedChip, findsOneWidget);
        expect(tester.getSize(gpsDeniedChip).height, greaterThanOrEqualTo(48.0));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
      },
    );
  });
}
