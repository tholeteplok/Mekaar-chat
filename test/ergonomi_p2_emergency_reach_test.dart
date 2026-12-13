import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/features/guardian/widgets/guardian_sos_alert_banner.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/screens/video_emergency_screen.dart';

class _FakeSosRepo extends Fake implements SOSRepository {
  final List<Map<String, dynamic>> _guardedSessions;
  _FakeSosRepo([this._guardedSessions = const []]);

  @override
  Future<List<Map<String, dynamic>>> getActiveSessionsForMe() async =>
      _guardedSessions;

  @override
  Future<List<String>> getMyActiveGuardians() async => const ['guardian-1'];
}

class _FakeSosNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  int ackCalls = 0;

  _FakeSosNotifier(super.state);

  @override
  void acknowledgeInactivity() {
    ackCalls++;
    state = state.copyWith(needsInactivityAck: false);
  }

  @override
  Future<void> pauseAudioBroadcastForVideo() async {}

  @override
  Future<void> resumeAudioBroadcastAfterVideo() async {}

  @override
  void toggleVideo(bool enabled) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket P2 — ERG-03/04/06b Darurat Terjangkau', () {
    testWidgets(
      'T-P2-1: Prompt "Apakah Anda Aman?" tampil di bawah & di atas overlay Kunci, tombol >=56dp dapat diketuk 1x',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final notifier = _FakeSosNotifier(
          SOSState(status: SOSStatus.active, needsInactivityAck: true),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sosProvider.overrideWith((ref) => notifier),
            ],
            child: const MaterialApp(
              home: VideoEmergencyScreen(),
            ),
          ),
        );
        await tester.pump();

        // Aktifkan pocket-lock via tombol Kunci
        await tester.tap(find.text('Kunci'));
        await tester.pump();

        // Overlay Kunci aktif
        expect(find.text('Kamera & Mic Tetap Merekam'), findsOneWidget);

        // Prompt tetap terlihat di atas overlay Kunci dengan teks verbatim
        expect(find.text('Apakah Anda Aman?'), findsOneWidget);
        expect(
          find.text('Tekan tombol di bawah untuk melanjutkan siaran.'),
          findsOneWidget,
        );

        final btnFinder = find.widgetWithText(
          ElevatedButton,
          'Saya Masih Butuh Rekaman Ini',
        );
        expect(btnFinder, findsOneWidget);
        final btnRect = tester.getRect(btnFinder);
        expect(btnRect.height, greaterThanOrEqualTo(56.0));
        expect(btnRect.width, greaterThanOrEqualTo(280.0));
        // Berada di separuh bawah layar agar terjangkau satu tangan
        expect(btnRect.center.dy, greaterThan(400.0));

        // Interleaving: rebuild saat Kunci + prompt aktif tidak menghilangkan prompt
        await tester.pump(const Duration(seconds: 1));
        expect(btnFinder, findsOneWidget);

        // Ketuk 1x langsung tanpa double-tap buka kunci -> berhasil ack
        await tester.tap(btnFinder);
        await tester.pump();
        expect(notifier.ackCalls, equals(1));
        expect(find.text('Apakah Anda Aman?'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'T-P2-3: Timer keluar dari bar bawah; jarak pusat Kunci <-> Stop >= 96dp @360dp & Stop kanan-bawah',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final notifier = _FakeSosNotifier(SOSState(status: SOSStatus.active));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sosProvider.overrideWith((ref) => notifier),
            ],
            child: const MaterialApp(
              home: VideoEmergencyScreen(),
            ),
          ),
        );
        await tester.pump();

        // Timer tidak lagi di bar kontrol bawah
        expect(find.text('Timer'), findsNothing);
        expect(
          find.bySemanticsLabel('Atur timer berhenti otomatis'),
          findsOneWidget,
        );

        final kameraRect = tester.getRect(find.text('Kamera'));
        final kunciRect = tester.getRect(find.text('Kunci'));
        final stopRect = tester.getRect(find.text('Stop'));

        expect(stopRect.center.dx, greaterThan(kunciRect.center.dx));
        expect(kunciRect.center.dx, greaterThan(kameraRect.center.dx));
        expect(stopRect.center.dy, greaterThan(400.0));
        expect(
          (stopRect.center.dx - kunciRect.center.dx).abs(),
          greaterThanOrEqualTo(96.0),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'T-P2-2: Ketuk badan GuardianSOSAlertBanner menavigasi ke sosViewer; ketuk Bisukan 48x48 tidak menavigasi',
      (tester) async {
        final mockRepo = _FakeSosRepo([
          {
            'id': 'sess-p2',
            'user_id': 'victim-p2',
            'user_name': 'Siti',
            'message': '',
          },
        ]);
        final pushedRoutes = <String?>[];

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              timeTickProvider.overrideWith((ref) => Stream.value(DateTime.now())),
              sosRepositoryProvider.overrideWithValue(mockRepo),
              activeGuardedSessionsProvider.overrideWith(
                (ref) => Future.value(mockRepo._guardedSessions),
              ),
            ],
            child: MaterialApp(
              onGenerateRoute: (settings) {
                pushedRoutes.add(settings.name);
                return MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: SizedBox()),
                );
              },
              home: const Scaffold(
                body: GuardianSOSAlertBanner(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final muteFinder = find.byTooltip('Bisukan alarm');
        expect(muteFinder, findsOneWidget);
        final muteSize = tester.getSize(muteFinder);
        expect(muteSize.width, greaterThanOrEqualTo(48.0));
        expect(muteSize.height, greaterThanOrEqualTo(48.0));

        // Ketuk Bisukan -> tidak memicu navigasi ke sosViewer
        await tester.tap(muteFinder);
        await tester.pumpAndSettle();
        expect(pushedRoutes, isEmpty);

        // Ketuk badan banner -> memicu navigasi ke AppRoutes.sosViewer
        await tester.tap(find.text('🚨 DARURAT: Siti butuh bantuan!'));
        await tester.pumpAndSettle();
        expect(pushedRoutes, equals([AppRoutes.sosViewer]));
      },
    );

    testWidgets(
      'Blind Spot Fix: Timer durasi rekaman tetap berjalan saat kunci saku aktif',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final notifier = _FakeSosNotifier(SOSState(status: SOSStatus.active));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sosProvider.overrideWith((ref) => notifier),
            ],
            child: const MaterialApp(
              home: VideoEmergencyScreen(),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('00:00'), findsOneWidget);

        // Aktifkan kunci saku
        await tester.tap(find.text('Kunci'));
        await tester.pump();
        expect(find.text('Kamera & Mic Tetap Merekam'), findsOneWidget);

        // Majukan waktu 3 detik saat terkunci saku
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(seconds: 1));
        }

        // Buka kunci saku (ketuk 2x pada overlay kunci)
        final lockOverlay = find.text('Kamera & Mic Tetap Merekam');
        await tester.tap(lockOverlay);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(lockOverlay);
        await tester.pump();

        expect(find.text('Kamera & Mic Tetap Merekam'), findsNothing);
        expect(find.text('00:03'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
      },
    );
  });
}
