import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/onboarding_tokens.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/location_payload.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/screens/pin_screen.dart';
import 'package:mekaar_chat/features/chat/providers/pinned_rooms_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_list_tile.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/map/screens/location_map_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {
  final bool _pinSet;
  _FakeAuthRepository({bool pinSet = false}) : _pinSet = pinSet;

  @override
  Future<bool> isPINSet() async => _pinSet;

  @override
  Future<bool> hasLegacyUnsaltedPinHash() async => false;
}

class _FakeAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _FakeAuthNotifier(super.state);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSosNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  _FakeSosNotifier() : super(SOSState());

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeGuardiansNotifier extends StateNotifier<List<Guardian>>
    implements GuardiansNotifier {
  _FakeGuardiansNotifier(super.state);

  @override
  Future<void> refreshGuardians() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('L1-1: PinnedRoomsNotifier & ChatListTile Pin', () {
    test('pins up to 3 rooms in MRU order, blocks 4th, and unpins cleanly', () async {
      final notifier = PinnedRoomsNotifier(userId: 'user_a', isGuest: false);
      await notifier.loadFuture;

      expect(await notifier.togglePin('room_1'), PinToggleResult.pinned);
      expect(await notifier.togglePin('room_2'), PinToggleResult.pinned);
      expect(await notifier.togglePin('room_3'), PinToggleResult.pinned);
      expect(notifier.state, ['room_3', 'room_2', 'room_1']);

      // Batas maks 3 tercapai
      expect(await notifier.togglePin('room_4'), PinToggleResult.limitReached);
      expect(notifier.state, ['room_3', 'room_2', 'room_1']);

      // Toggle item tersemat melepasnya dan membuka slot
      expect(await notifier.togglePin('room_2'), PinToggleResult.unpinned);
      expect(notifier.state, ['room_3', 'room_1']);
      expect(await notifier.togglePin('room_4'), PinToggleResult.pinned);
      expect(notifier.state, ['room_4', 'room_3', 'room_1']);

      // Persistensi bertahan setelah muat ulang
      final reloaded = PinnedRoomsNotifier(userId: 'user_a', isGuest: false);
      await reloaded.loadFuture;
      expect(reloaded.state, ['room_4', 'room_3', 'room_1']);
    });

    test('isolates Master and Decoy pinned rooms strictly', () async {
      final master = PinnedRoomsNotifier(userId: 'user_a', isGuest: false);
      await master.loadFuture;
      await master.togglePin('master_secret_room');

      final decoy = PinnedRoomsNotifier(userId: 'user_a', isGuest: true);
      await decoy.loadFuture;
      expect(decoy.state, isEmpty);

      await decoy.togglePin('decoy_room');
      final masterReloaded = PinnedRoomsNotifier(
        userId: 'user_a',
        isGuest: false,
      );
      await masterReloaded.loadFuture;
      expect(masterReloaded.state, ['master_secret_room']);
    });

    testWidgets('ChatListTile displays pin icon only when isPinned is true', (
      tester,
    ) async {
      final room = <String, dynamic>{
        'id': 'room-pin-1',
        'name': 'Keluarga Inti',
        'avatar': 'K',
        'lastMessage': 'Sudah sampai rumah',
        'timestamp': DateTime.utc(2026, 12, 1, 10, 0).toIso8601String(),
        'unreadCount': 2,
        'isGuardian': false,
        'isGroup': true,
        'isMuted': false,
      };

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ListView(
                children: [
                  ChatListTile(room: room, isPinned: true, onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat_tile_pin_room-pin-1')), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ListView(
                children: [
                  ChatListTile(room: room, isPinned: false, onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat_tile_pin_room-pin-1')), findsNothing);
    });
  });

  group('L1-3: Muted Chat Unread Badge Dimming', () {
    testWidgets('dims unread badge to muted gray when isMuted is true', (
      tester,
    ) async {
      Map<String, dynamic> buildRoom({required bool isMuted}) => {
        'id': isMuted ? 'room-muted' : 'room-active',
        'name': isMuted ? 'Grup Bisu' : 'Grup Aktif',
        'avatar': 'G',
        'lastMessage': 'Pesan baru',
        'timestamp': DateTime.utc(2026, 12, 1, 11, 0).toIso8601String(),
        'unreadCount': 4,
        'isGuardian': false,
        'isGroup': false,
        'isMuted': isMuted,
      };

      Color? resolveBadgeColor(WidgetTester tester, String countText) {
        final containerFinder = find.ancestor(
          of: find.text(countText),
          matching: find.byType(Container),
        );
        for (final element in containerFinder.evaluate()) {
          final widget = element.widget as Container;
          final deco = widget.decoration;
          if (deco is BoxDecoration && deco.borderRadius != null) {
            return deco.color;
          }
        }
        return null;
      }

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.light(),
            home: Scaffold(
              body: ListView(
                children: [
                  ChatListTile(room: buildRoom(isMuted: true), onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final mutedCtx = tester.element(find.text('4'));
      expect(resolveBadgeColor(tester, '4'), MekaarColors.textMutedOf(mutedCtx));

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.light(),
            home: Scaffold(
              body: ListView(
                children: [
                  ChatListTile(room: buildRoom(isMuted: false), onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final activeCtx = tester.element(find.text('4'));
      expect(resolveBadgeColor(tester, '4'), MekaarColors.accentOf(activeCtx));
    });
  });

  group('L8-1: Location Freshness & Stale Indicator', () {
    test('isTimestampStale and isStaleAt use 5-minute UTC threshold', () {
      final nowUtc = DateTime.utc(2026, 12, 1, 12, 10, 0);
      final freshAt = nowUtc.subtract(const Duration(minutes: 4, seconds: 59));
      final staleAt = nowUtc.subtract(const Duration(minutes: 5));

      expect(LocationPayload.isTimestampStale(null, nowUtc), isFalse);
      expect(LocationPayload.isTimestampStale(freshAt, nowUtc), isFalse);
      expect(LocationPayload.isTimestampStale(staleAt, nowUtc), isTrue);

      final liveStale = LocationPayload(
        latitude: -6.2,
        longitude: 106.8,
        isLive: true,
        expiresAtUtc: nowUtc.add(const Duration(minutes: 10)),
        lastUpdatedAtUtc: staleAt,
      );
      expect(liveStale.isStaleAt(nowUtc), isTrue);
    });

    testWidgets('LocationMapScreen shows stale warning when lastUpdatedAtUtc >= 5 minutes old', (
      tester,
    ) async {
      final staleUtc = DateTime.now().toUtc().subtract(
        const Duration(minutes: 12),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: LocationMapScreen(
              latitude: -6.2088,
              longitude: 106.8456,
              locationName: 'Lokasi Budi',
              isLive: false,
              lastUpdatedAtUtc: staleUtc,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Lokasi mungkin tidak akurat'), findsOneWidget);
      expect(
        find.textContaining('Lokasi mungkin tidak akurat • Diperbarui 12 mnt lalu'),
        findsNWidgets(2),
      );
    });
  });

  group('L7-2: Honest One-Device Copy in Onboarding & PIN Setup', () {
    testWidgets('Onboarding Slide 4 discloses one-device history limitation within 5 slides', (
      tester,
    ) async {
      expect(MekaarOnboardingTokens.defaultSlides.length, 4);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            routes: {
              AppRoutes.welcomeAnimation: (context) =>
                  const Scaffold(body: Text('Welcome')),
              AppRoutes.login: (context) => const Scaffold(body: Text('Login')),
            },
            home: const OnboardingScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('onboarding_dot_3')));
      await tester.pumpAndSettle();

      expect(find.text('Privasi Penuh di Tanganmu'), findsOneWidget);
      expect(
        find.textContaining('Satu akun untuk satu perangkat'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('onboarding_dot_4')), findsOneWidget);
    });

    testWidgets('PinScreen(isSetup: true) discloses one-device tradeoff and keeps SOS button', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(540, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('pin_setup_scope'),
          overrides: [
            authRepositoryProvider.overrideWithValue(_FakeAuthRepository()),
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(
                AuthState(
                  isLoading: false,
                  isPinSet: false,
                  unlockMode: AuthUnlockMode.master,
                ),
              ),
            ),
            sosProvider.overrideWith((ref) => _FakeSosNotifier()),
            sosFeatureEnabledProvider.overrideWith(
              (ref) => SOSFeatureEnabledNotifier(null, true),
            ),
            guardianProvider.overrideWith(
              (ref) => _FakeGuardiansNotifier([
                Guardian(
                  id: 'g-quickwin-active',
                  ownerId: 'u1',
                  guardianId: 'u2',
                  name: 'Siti Wali',
                  email: 'siti@mekaar.id',
                  permissions: const {'gps': true, 'mic': true, 'video': false},
                  storageOption: 'stream_only',
                  status: 'active',
                  createdAt: DateTime.utc(2026, 1, 1),
                  updatedAt: DateTime.utc(2026, 1, 1),
                ),
              ]),
            ),
            guardianLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
          ],
          child: const MaterialApp(
            home: PinScreen(isSetup: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Satu akun untuk satu perangkat'),
        findsOneWidget,
      );
      // Pada mode setup (_isSetupMode == true), SOS bar sengaja disembunyikan (Ergonomi P1).
      expect(find.byKey(const ValueKey('pin_sos_fab')), findsNothing);

      // Penjaga regresi Tahap 7/8 & Ergonomi P1: tombol darurat SOS tetap ada di layar PIN unlock
      // saat pengguna master memiliki guardian aktif.
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('pin_unlock_scope'),
          overrides: [
            authRepositoryProvider.overrideWithValue(
              _FakeAuthRepository(pinSet: true),
            ),
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(
                AuthState(
                  isLoading: false,
                  isPinSet: true,
                  unlockMode: AuthUnlockMode.master,
                ),
              ),
            ),
            sosProvider.overrideWith((ref) => _FakeSosNotifier()),
            sosFeatureEnabledProvider.overrideWith(
              (ref) => SOSFeatureEnabledNotifier(null, true),
            ),
            guardianProvider.overrideWith(
              (ref) => _FakeGuardiansNotifier([
                Guardian(
                  id: 'g-quickwin-active',
                  ownerId: 'u1',
                  guardianId: 'u2',
                  name: 'Siti Wali',
                  email: 'siti@mekaar.id',
                  permissions: const {'gps': true, 'mic': true, 'video': false},
                  storageOption: 'stream_only',
                  status: 'active',
                  createdAt: DateTime.utc(2026, 1, 1),
                  updatedAt: DateTime.utc(2026, 1, 1),
                ),
              ]),
            ),
            guardianLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
          ],
          child: const MaterialApp(
            home: PinScreen(isSetup: false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pin_sos_fab')), findsOneWidget);
    });
  });
}
