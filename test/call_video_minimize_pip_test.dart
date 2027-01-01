import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/core/widgets/active_call_overlay.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';

class _KnownVaultRepo extends Fake implements PrivateContactRepository {
  @override
  bool get isVaultCacheReady => true;
  @override
  bool get isNativeVaultSynced => true;
  @override
  Set<String> get cachedHiddenRoomIds => const <String>{};
  @override
  Set<String> get cachedHiddenContactUserIds => const <String>{};
  @override
  Future<void> preloadCache() async {}
  @override
  Future<Set<String>> getHiddenContactUserIds() async => const <String>{};
  @override
  Future<Set<String>> getHiddenRoomIds() async => const <String>{};
}

class _EmptyContacts extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _EmptyContacts() : super(const AsyncValue.data(<ContactItem>[]));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnlockedAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _UnlockedAuthNotifier() : super(AuthState());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AppNavigator.currentRouteName = null;
  });

  group('ActiveCallOverlayController & PiP Position Helper', () {
    test('startSession, minimize, maximize, dan endSession bekerja konsisten', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final controller = container.read(activeCallOverlayProvider.notifier);
      expect(container.read(activeCallOverlayProvider).hasActiveSession, isFalse);

      const session = ActiveCallSession(
        callId: 'call-1',
        roomId: 'room-1',
        chatName: 'Budi',
        callerId: 'u1',
        receiverId: 'u2',
        isCaller: true,
        callType: 'video',
        sessionKey: 's1',
      );

      controller.startSession(session);
      var state = container.read(activeCallOverlayProvider);
      expect(state.hasActiveSession, isTrue);
      expect(state.isMinimized, isFalse);
      expect(state.session?.sessionKey, 's1');

      controller.minimize();
      state = container.read(activeCallOverlayProvider);
      expect(state.isMinimized, isTrue);

      // Re-trigger sesi yang sama saat minimized langsung maximize tanpa reset sessionKey
      controller.startSession(
        const ActiveCallSession(
          callId: 'call-1',
          roomId: 'room-1',
          chatName: 'Budi',
          callerId: 'u1',
          receiverId: 'u2',
          isCaller: true,
          callType: 'video',
          sessionKey: 's2-ignored',
        ),
      );
      state = container.read(activeCallOverlayProvider);
      expect(state.isMinimized, isFalse);
      expect(state.session?.sessionKey, 's1');

      controller.minimize();
      controller.maximize();
      expect(container.read(activeCallOverlayProvider).isMinimized, isFalse);

      controller.endSession(expectedSessionKey: 's1');
      state = container.read(activeCallOverlayProvider);
      expect(state.hasActiveSession, isFalse);
      expect(state.isMinimized, isFalse);
    });

    test('clampAndSnapPipOffset menjepit SafeArea Y dan menempel ke tepi kiri/kanan terdekat', () {
      const screen = Size(400, 800);
      const padding = EdgeInsets.only(top: 40, bottom: 24);
      const pipSize = Size(124, 176);

      // Dekat tepi kiri & melebihi batas atas
      final topLeft = clampAndSnapPipOffset(
        offset: const Offset(40, -10),
        screenSize: screen,
        padding: padding,
        pipSize: pipSize,
      );
      expect(topLeft.dx, 12);
      expect(topLeft.dy, 52); // 40 + 12

      // Dekat tepi kanan & melebihi batas bawah
      final bottomRight = clampAndSnapPipOffset(
        offset: const Offset(250, 750),
        screenSize: screen,
        padding: padding,
        pipSize: pipSize,
      );
      expect(bottomRight.dx, 400 - 124 - 12);
      expect(bottomRight.dy, 800 - 24 - 176 - 12);
    });
  });

  group('CallFloatingPipView & Privacy Guard Widget Tests', () {
    testWidgets('Kartu PiP video dapat diketuk untuk maximize, akhiri panggilan, dan tidak memblokir layar di belakang', (tester) async {
      var maximized = 0;
      var hungUp = 0;
      var chatTapped = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: ElevatedButton(
                    onPressed: () => chatTapped++,
                    child: const Text('Kirim Pesan Chat'),
                  ),
                ),
                CallFloatingPipView(
                  isVideoCall: true,
                  chatName: 'Siti',
                  statusText: '01:24',
                  onMaximize: () => maximized++,
                  onHangup: () => hungUp++,
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.text('01:24'), findsOneWidget);

      // Area di belakang overlay tetap dapat disentuh (hit-test pass-through)
      await tester.tap(find.text('Kirim Pesan Chat'));
      await tester.pump();
      expect(chatTapped, 1);

      // Ketuk tombol akhiri panggilan di PiP
      await tester.tap(find.byIcon(MekaarIcons.callEnd));
      await tester.pump();
      expect(hungUp, 1);

      // Ketuk kartu PiP untuk maximize
      await tester.tap(find.text('01:24'));
      await tester.pump();
      expect(maximized, 1);
    });

    testWidgets('Pil PiP panggilan suara menampilkan nama & status, dan CallScreen bersembunyi saat PIN screen aktif', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CallFloatingPipView(
              isVideoCall: false,
              chatName: 'Guardian',
              statusText: '00:45',
              onMaximize: () {},
              onHangup: () {},
            ),
          ),
        ),
      );

      expect(find.text('Guardian'), findsOneWidget);
      expect(find.text('00:45'), findsOneWidget);

      // Saat hideMiniOverlay atau AppRoutes.pin aktif, CallScreen mode minimized tidak merender PiP
      AppNavigator.currentRouteName = AppRoutes.pin;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: CallScreen(
              roomId: 'room-pin',
              chatName: 'Rahasia',
              callerId: 'u1',
              receiverId: 'u2',
              isCaller: true,
              callType: 'video',
              isMinimized: true,
              hideMiniOverlay: true,
              onMinimize: () {},
              onMaximize: () {},
              onCallClosed: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.bySemanticsLabel('Panggilan video diminimalkan, ketuk untuk memperbesar'),
        findsNothing,
      );
    });
  });

  group('Keyboard Auto-Dismiss & PiP Hangup Call History Refresh', () {
    testWidgets(
      'ActiveCallOverlay menutup keyboard saat memulai & memaksimalkan sesi serta me-refresh chatCallsProvider saat akhiri lewat PiP',
      (tester) async {
        final textInputMethods = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          (call) async {
            textInputMethods.add(call.method);
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.textInput,
            null,
          );
        });

        final focusNode = FocusNode();
        addTearDown(focusNode.dispose);

        var streamBuildCount = 0;
        late WidgetRef capturedRef;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatCallsProvider('room-pip-refresh').overrideWith((ref) {
                streamBuildCount++;
                return Stream<List<CallModel>>.value(const []);
              }),
            ],
            child: MaterialApp(
              navigatorKey: AppNavigator.navigatorKey,
              builder: (context, child) => ActiveCallOverlay(child: child!),
              home: Consumer(
                builder: (context, ref, _) {
                  capturedRef = ref;
                  ref.watch(chatCallsProvider('room-pip-refresh'));
                  return Scaffold(
                    body: TextField(
                      focusNode: focusNode,
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();
        expect(streamBuildCount, 1);

        // Buka keyboard / fokuskan TextField di ChatScreen
        focusNode.requestFocus();
        await tester.pump();
        expect(focusNode.hasFocus, isTrue);

        // 1. Mulai sesi panggilan via ActiveCallOverlay -> keyboard wajib tertutup otomatis
        textInputMethods.clear();
        capturedRef.read(activeCallOverlayProvider.notifier).startSession(
          const ActiveCallSession(
            callId: 'call-kb-1',
            roomId: 'room-pip-refresh',
            chatName: 'Budi',
            callerId: 'u1',
            receiverId: 'u2',
            isCaller: true,
            callType: 'video',
            sessionKey: 'kb-s1',
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(focusNode.hasFocus, isFalse);
        expect(textInputMethods, contains('TextInput.hide'));

        // 2. Minimize ke PiP -> fokuskan lagi TextField untuk mengetik chat
        capturedRef.read(activeCallOverlayProvider.notifier).minimize();
        await tester.pump();
        focusNode.requestFocus();
        await tester.pump();
        expect(focusNode.hasFocus, isTrue);

        // Maximize dari PiP -> keyboard harus tertutup otomatis lagi
        textInputMethods.clear();
        capturedRef.read(activeCallOverlayProvider.notifier).maximize();
        await tester.pump();
        expect(focusNode.hasFocus, isFalse);
        expect(textInputMethods, contains('TextInput.hide'));

        // 3. Minimize lalu akhiri panggilan lewat tombol hangup di PiP -> chatCallsProvider ter-invalidate
        capturedRef.read(activeCallOverlayProvider.notifier).minimize();
        await tester.pump();

        await tester.tap(find.byIcon(MekaarIcons.callEnd));
        await tester.pump();
        await tester.pump();

        expect(
          capturedRef.read(activeCallOverlayProvider).hasActiveSession,
          isFalse,
        );
        expect(streamBuildCount, greaterThanOrEqualTo(2));
      },
    );

    testWidgets(
      'IncomingCallScreen otomatis menutup keyboard saat layar panggilan masuk dibuka',
      (tester) async {
        final textInputMethods = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          (call) async {
            textInputMethods.add(call.method);
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.textInput,
            null,
          );
        });

        final focusNode = FocusNode();
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: TextField(focusNode: focusNode),
              ),
            ),
          ),
        );
        focusNode.requestFocus();
        await tester.pump();
        expect(focusNode.hasFocus, isTrue);

        textInputMethods.clear();
        unawaited(
          Navigator.of(tester.element(find.byType(TextField))).push(
            MaterialPageRoute<void>(
              builder: (_) => const IncomingCallScreen(
                callId: 'call-inc-kb',
                roomId: 'room-inc-kb',
                callerId: 'u-caller',
                callerName: 'Ani',
                callType: 'voice',
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(focusNode.hasFocus, isFalse);
        expect(textInputMethods, contains('TextInput.hide'));
      },
    );
  });

  group('CallScreen Fullscreen Stack Layout Regression', () {
    for (final callType in const ['voice', 'video']) {
      testWidgets(
        'CallScreen($callType, isMinimized: false) merender Stack penuh layar & tombol kontrol terlihat',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(390, 844));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                privateContactRepositoryProvider.overrideWithValue(_KnownVaultRepo()),
                userContactsProvider.overrideWith((ref) => _EmptyContacts()),
                authProvider.overrideWith((ref) => _UnlockedAuthNotifier()),
                autoLockControllerProvider.overrideWith((ref) => AutoLockController()),
              ],
              child: MaterialApp(
                home: CallScreen(
                  callId: 'call-full-$callType',
                  roomId: 'room-full-$callType',
                  chatName: 'Siti Aisyah',
                  callerId: 'u1',
                  receiverId: 'u2',
                  isCaller: true,
                  callType: callType,
                  isMinimized: false,
                  isVaultStatusKnown: true,
                  isRoomOrPeerVaulted: false,
                  isVaultUnlockedForMaster: true,
                  isVaultMasked: false,
                  onMinimize: () {},
                  onMaximize: () {},
                  onCallClosed: () {},
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          final stackFinder = find.descendant(
            of: find.descendant(
              of: find.byType(CallScreen),
              matching: find.byType(Scaffold),
            ),
            matching: find.byType(Stack),
          ).first;
          final stackRect = tester.getRect(stackFinder);
          expect(stackRect.width, greaterThanOrEqualTo(300));
          expect(stackRect.height, greaterThanOrEqualTo(500));

          expect(find.text('Siti Aisyah'), findsOneWidget);
          expect(find.text('Akhiri'), findsOneWidget);
          expect(find.text('Mikrofon'), findsOneWidget);
          if (callType == 'video') {
            expect(find.text('Kamera'), findsOneWidget);
          } else {
            expect(find.text('Kamera'), findsNothing);
          }
          expect(
            find.text(callType == 'video' ? 'Speaker' : 'Earpiece'),
            findsOneWidget,
          );

          for (final label in [
            'Siti Aisyah',
            'Akhiri',
            'Mikrofon',
            if (callType == 'video') 'Kamera',
          ]) {
            final rect = tester.getRect(find.text(label));
            expect(rect.width, greaterThan(0));
            expect(rect.height, greaterThan(0));
            expect(rect.bottom, lessThanOrEqualTo(844));
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
      );
    }
  });

  group('Regresi: Minimize Video Call Tidak Hilang & Ongoing Call Bridge', () {
    testWidgets(
      'Z-order: mini-PiP tetap terlihat dan dapat diketuk di atas rute baru hasil Navigator.push',
      (tester) async {
        late WidgetRef capturedRef;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatCallsProvider('room-zorder-1').overrideWith(
                (ref) => Stream<List<CallModel>>.value(const []),
              ),
            ],
            child: MaterialApp(
              navigatorKey: AppNavigator.navigatorKey,
              navigatorObservers: [AppNavigator.observer],
              builder: (context, child) => ActiveCallOverlay(child: child!),
              initialRoute: AppRoutes.chat,
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                settings: const RouteSettings(name: AppRoutes.chat),
                builder: (_) => Consumer(
                  builder: (context, ref, _) {
                    capturedRef = ref;
                    return const Scaffold(
                      body: Center(child: Text('Halaman Awal')),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        capturedRef.read(activeCallOverlayProvider.notifier).startSession(
              const ActiveCallSession(
                callId: 'call-zorder-1',
                roomId: 'room-zorder-1',
                chatName: 'Budi',
                callerId: 'u1',
                receiverId: 'u2',
                isCaller: true,
                callType: 'video',
                sessionKey: 'zorder-s1',
              ),
            );
        await tester.pump();
        await tester.pump();

        // Minimize panggilan
        capturedRef.read(activeCallOverlayProvider.notifier).minimize();
        await tester.pump();
        expect(find.byType(CallFloatingPipView), findsOneWidget);

        // Dorong rute baru buram (mis. buka obrolan lain atau kembali ke Home)
        AppNavigator.navigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: AppRoutes.home),
            builder: (_) => const Scaffold(
              body: Center(child: Text('Halaman Baru')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Halaman Baru'), findsOneWidget);
        expect(find.byType(CallFloatingPipView), findsOneWidget);

        // Ketuk kartu mini-PiP (bukan tengah layar yang tembus sentuhan) → maximize kembali
        await tester.tap(
          find.descendant(
            of: find.byType(CallFloatingPipView),
            matching: find.byType(Material),
          ).first,
        );
        await tester.pump();
        expect(
          capturedRef.read(activeCallOverlayProvider).isMinimized,
          isFalse,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'Ongoing call bridge: onReturnToActiveCall maximize dan onHangupOngoingCall mengakhiri sesi',
      (tester) async {
        late WidgetRef capturedRef;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatCallsProvider('room-bridge-1').overrideWith(
                (ref) => Stream<List<CallModel>>.value(const []),
              ),
            ],
            child: MaterialApp(
              navigatorKey: AppNavigator.navigatorKey,
              builder: (context, child) => ActiveCallOverlay(child: child!),
              home: Consumer(
                builder: (context, ref, _) {
                  capturedRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        capturedRef.read(activeCallOverlayProvider.notifier).startSession(
              const ActiveCallSession(
                callId: 'call-bridge-1',
                roomId: 'room-bridge-1',
                chatName: 'Siti',
                callerId: 'u1',
                receiverId: 'u2',
                isCaller: true,
                callType: 'video',
                sessionKey: 'bridge-s1',
              ),
            );
        await tester.pump();
        await tester.pump();

        capturedRef.read(activeCallOverlayProvider.notifier).minimize();
        await tester.pump();
        expect(capturedRef.read(activeCallOverlayProvider).isMinimized, isTrue);

        // Simulasi ketuk notifikasi panel panggilan berlangsung → maximize
        PushNotificationService.onReturnToActiveCall?.call();
        await tester.pump();
        expect(capturedRef.read(activeCallOverlayProvider).isMinimized, isFalse);

        // Simulasi ketuk tombol "Akhiri" pada notifikasi panel → CallScreen hangup & sesi berakhir
        PushNotificationService.onHangupOngoingCall?.call();
        await tester.pump();
        await tester.pump();
        expect(
          capturedRef.read(activeCallOverlayProvider).hasActiveSession,
          isFalse,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('Regresi: Cermin Kamera Lokal Panggilan Video', () {
    test('kamera depan dicerminkan, kamera belakang tidak dicerminkan', () {
      expect(shouldMirrorLocalCameraPreview(isFrontCamera: true), isTrue);
      expect(shouldMirrorLocalCameraPreview(isFrontCamera: false), isFalse);
    });

    test('call_screen.dart tidak lagi meng-hardcode mirror: true', () {
      final source =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(source.contains('mirror: true'), isFalse);
      expect(
        source.contains('shouldMirrorLocalCameraPreview('),
        isTrue,
      );
    });
  });
}
