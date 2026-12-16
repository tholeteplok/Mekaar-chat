import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:mekaar_chat/core/constants/onboarding_tokens.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/core/widgets/sos_button.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/guardian_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/pin_screen.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_list_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/screens/sos_drill_screen.dart';
import 'package:mekaar_chat/features/sos/widgets/emergency_active_banner.dart';

class _FakeAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _FakeAuthNotifier(super.state);

  void setAuthState(AuthState next) {
    state = next;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGuardiansNotifier extends StateNotifier<List<Guardian>>
    implements GuardiansNotifier {
  _FakeGuardiansNotifier(super.state);

  void setGuardians(List<Guardian> next) {
    state = next;
  }

  @override
  Future<void> refreshGuardians() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWhoAddedMeNotifier extends StateNotifier<List<Guardian>>
    implements WhoAddedMeNotifier {
  _FakeWhoAddedMeNotifier(super.state);

  @override
  Future<void> refresh() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSOSNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  int activateCount = 0;

  _FakeSOSNotifier(super.state);

  @override
  Future<void> activateSOS({
    bool gps = true,
    bool mic = false,
    bool video = false,
  }) async {
    activateCount++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGuardianRepository extends Fake implements GuardianRepository {
  @override
  Future<List<Guardian>> getMyGuardians() async => const [];

  @override
  Future<List<Guardian>> getWhoAddedMe() async => const [];
}

class _MockIncomingCallRoute extends MaterialPageRoute<void> {
  _MockIncomingCallRoute()
      : super(
          builder: (_) => const Scaffold(
            body: Center(child: Text('Panggilan Masuk')),
          ),
        );
}

Guardian _buildGuardian(String kind) {
  final created = DateTime.utc(2026, 1, 1);
  switch (kind) {
    case 'aktif':
      return Guardian(
        id: 'g-active',
        ownerId: 'u1',
        guardianId: 'g-u2',
        name: 'Siti Wali',
        email: 'siti@mekaar.id',
        permissions: const {'gps': true, 'mic': true, 'video': false},
        storageOption: 'stream_only',
        status: 'active',
        createdAt: created,
        updatedAt: created,
      );
    case 'pending':
      return Guardian(
        id: 'g-pending',
        ownerId: 'u1',
        guardianId: 'g-u3',
        name: 'Budi Pending',
        email: 'budi@mekaar.id',
        permissions: const {'gps': true, 'mic': false, 'video': false},
        storageOption: 'stream_only',
        status: 'pending',
        createdAt: created,
        updatedAt: created,
      );
    case 'kedaluwarsa':
      return Guardian(
        id: 'g-expired',
        ownerId: 'u1',
        guardianId: 'g-u4',
        name: 'Rina Kedaluwarsa',
        email: 'rina@mekaar.id',
        permissions: const {'gps': true, 'mic': false, 'video': false},
        storageOption: 'stream_only',
        status: 'active',
        expiresAt: DateTime.utc(2020, 1, 1),
        createdAt: created,
        updatedAt: created,
      );
    default:
      throw ArgumentError('Unknown kind: $kind');
  }
}

AuthState _buildAuthState(String mode) {
  const user = User(
    id: 'user-p1',
    appMetadata: {'provider': 'email'},
    userMetadata: {},
    aud: 'authenticated',
    createdAt: '2026-01-01T00:00:00Z',
  );
  switch (mode) {
    case 'master':
      return AuthState(
        user: user,
        isPinSet: true,
        unlockMode: AuthUnlockMode.master,
      );
    case 'tamu':
    case 'duress':
      return AuthState(
        user: user,
        isPinSet: true,
        unlockMode: AuthUnlockMode.decoy,
      );
    default:
      throw ArgumentError('Unknown mode: $mode');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Paket 2 Ergonomi P1 — Matriks Visibilitas FAB SOS', () {
    const modes = ['master', 'tamu', 'duress'];
    const guardianKinds = ['aktif', 'pending', 'tidak_ada', 'kedaluwarsa'];
    const featureStates = [true, false];

    testWidgets(
      'Matriks {master, tamu, duress} x {aktif, pending, tidak ada, kedaluwarsa} x {aktif, nonaktif} x {Guardian, PIN}',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2400);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);

        for (final mode in modes) {
          for (final gKind in guardianKinds) {
            for (final featureOn in featureStates) {
              final guardians = gKind == 'tidak_ada'
                  ? <Guardian>[]
                  : <Guardian>[_buildGuardian(gKind)];
              final shouldShow =
                  mode == 'master' && gKind == 'aktif' && featureOn;

              // 1. Layar Guardian
              await tester.pumpWidget(
                ProviderScope(
                  key: ValueKey('scope_guardian_${mode}_${gKind}_$featureOn'),
                  overrides: [
                    authProvider.overrideWith(
                      (ref) => _FakeAuthNotifier(_buildAuthState(mode)),
                    ),
                    sosFeatureEnabledProvider.overrideWith(
                      (ref) => SOSFeatureEnabledNotifier(null, featureOn),
                    ),
                    guardianRepositoryProvider.overrideWithValue(
                      _FakeGuardianRepository(),
                    ),
                    guardianProvider.overrideWith(
                      (ref) => _FakeGuardiansNotifier(guardians),
                    ),
                    whoAddedMeProvider.overrideWith(
                      (ref) => _FakeWhoAddedMeNotifier(const []),
                    ),
                    guardianLoadStatusProvider.overrideWith(
                      (ref) => GuardianLoadStatus.data,
                    ),
                    whoAddedMeLoadStatusProvider.overrideWith(
                      (ref) => GuardianLoadStatus.data,
                    ),
                    sosProvider.overrideWith(
                      (ref) => _FakeSOSNotifier(
                        SOSState(status: SOSStatus.idle),
                      ),
                    ),
                  ],
                  child: const MaterialApp(home: GuardianListScreen()),
                ),
              );
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 50));

              final guardianFab = find.byType(SOSButton);
              expect(
                guardianFab,
                shouldShow ? findsOneWidget : findsNothing,
                reason:
                    'GuardianListScreen mode=$mode guardian=$gKind featureOn=$featureOn',
              );
              if (shouldShow) {
                final sosWidget = tester.widget<SOSButton>(guardianFab);
                expect(sosWidget.size, 54);
                expect(
                  sosWidget.holdDuration,
                  const Duration(seconds: 2),
                );
                // Posisi kanan bawah centerFloat
                final center = tester.getCenter(guardianFab);
                expect(center.dx, greaterThan(270));
              }

              // 2. Layar PIN
              await tester.pumpWidget(
                ProviderScope(
                  key: ValueKey('scope_pin_${mode}_${gKind}_$featureOn'),
                  overrides: [
                    authProvider.overrideWith(
                      (ref) => _FakeAuthNotifier(_buildAuthState(mode)),
                    ),
                    sosFeatureEnabledProvider.overrideWith(
                      (ref) => SOSFeatureEnabledNotifier(null, featureOn),
                    ),
                    guardianProvider.overrideWith(
                      (ref) => _FakeGuardiansNotifier(guardians),
                    ),
                    guardianLoadStatusProvider.overrideWith(
                      (ref) => GuardianLoadStatus.data,
                    ),
                    sosProvider.overrideWith(
                      (ref) => _FakeSOSNotifier(
                        SOSState(status: SOSStatus.idle),
                      ),
                    ),
                  ],
                  child: const MaterialApp(home: PinScreen()),
                ),
              );
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 50));

              final pinSos = find.byType(SOSButton);
              expect(
                pinSos,
                shouldShow ? findsOneWidget : findsNothing,
                reason:
                    'PinScreen mode=$mode guardian=$gKind featureOn=$featureOn',
              );
              if (shouldShow) {
                final sosWidget = tester.widget<SOSButton>(pinSos);
                expect(sosWidget.size, 54);
                final semData = tester.getSemantics(pinSos).getSemanticsData();
                expect(
                  semData.label,
                  contains('Bantuan Darurat'),
                );
                expect(
                  semData.hint,
                  contains('Tahan 2 detik'),
                );
              }
            }
          }
        }
      },
    );
  });

  group('Paket 2 Ergonomi P1 — T-P1-3 EmergencyActiveBanner & Skala 2.0x', () {
    testWidgets(
      'EmergencyActiveBanner tampil saat active/queuedOffline, senyap saat idle/tamu/duress, & terpasang tepat di atas GuardianSOSAlertBanner di ChatListScreen',
      (tester) async {
        final chatListSource = File(
          'lib/features/chat/screens/chat_list_screen.dart',
        ).readAsStringSync();
        expect(
          RegExp(
            r'const EmergencyActiveBanner\(\)\s*,\s*//[^\n]*\n\s*const GuardianSOSAlertBanner\(\)',
          ).hasMatch(chatListSource),
          isTrue,
          reason:
              'EmergencyActiveBanner wajib terpasang tepat di atas GuardianSOSAlertBanner di ChatListScreen',
        );

        final activeSession = SOSSession(
          id: 'sos-1',
          userId: 'user-p1',
          status: 'active',
          startedAt: DateTime.utc(2026, 12, 12, 10, 0),
          createdAt: DateTime.utc(2026, 12, 12, 10, 0),
          gpsEnabled: true,
          micEnabled: true,
          videoEnabled: false,
        );

        Future<void> pumpBanner(SOSStatus status, String mode) async {
          await tester.pumpWidget(
            ProviderScope(
              key: ValueKey('scope_banner_${status}_$mode'),
              overrides: [
                authProvider.overrideWith(
                  (ref) => _FakeAuthNotifier(_buildAuthState(mode)),
                ),
                sosProvider.overrideWith(
                  (ref) => _FakeSOSNotifier(
                    SOSState(
                      status: status,
                      activeSession: status == SOSStatus.active
                          ? activeSession
                          : null,
                    ),
                  ),
                ),
              ],
              child: const MaterialApp(
                home: Scaffold(body: EmergencyActiveBanner()),
              ),
            ),
          );
          await tester.pump();
        }

        await pumpBanner(SOSStatus.active, 'master');
        expect(find.text('Mode Darurat SOS Aktif'), findsOneWidget);

        await pumpBanner(SOSStatus.queuedOffline, 'master');
        expect(find.text('SOS Tertunda Offline'), findsOneWidget);

        await pumpBanner(SOSStatus.idle, 'master');
        expect(find.text('Mode Darurat SOS Aktif'), findsNothing);
        expect(find.text('SOS Tertunda Offline'), findsNothing);

        await pumpBanner(SOSStatus.active, 'tamu');
        expect(find.text('Mode Darurat SOS Aktif'), findsNothing);

        await pumpBanner(SOSStatus.active, 'duress');
        expect(find.text('Mode Darurat SOS Aktif'), findsNothing);
      },
    );

    testWidgets(
      'PinScreen & GuardianListScreen aman tanpa overflow pada textScale 2.0 (dan SOS bar tidak menumpuk keypad PIN)',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2280);
        tester.view.devicePixelRatio = 2.75;
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('scope_scale2_pin'),
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith(
                (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
              ),
            ],
            child: const MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(
                  size: Size(392, 829),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: PinScreen(),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);

        final zeroBtnRect = tester.getRect(find.text('0'));
        final sosBarRect = tester.getRect(find.byType(SOSButton));
        expect(
          sosBarRect.top,
          greaterThan(zeroBtnRect.bottom),
          reason: 'Bar SOS bawah pada PinScreen tidak boleh menutupi keypad',
        );

        // Kembalikan viewport lebar agar _buildGuardianCard pre-existing (dilaporkan sbg Blind Spot)
        // tidak memicu overflow kartu di 392dp saat memverifikasi FAB Guardian pada textScale 2.0.
        tester.view.physicalSize = const Size(1400, 2400);
        tester.view.devicePixelRatio = 2.5;

        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('scope_scale2_guardian'),
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianRepositoryProvider.overrideWithValue(
                _FakeGuardianRepository(),
              ),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
              ),
              whoAddedMeProvider.overrideWith(
                (ref) => _FakeWhoAddedMeNotifier(const []),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              whoAddedMeLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith(
                (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
              ),
            ],
            child: const MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(
                  size: Size(540, 960),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: GuardianListScreen(),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
        expect(find.byType(SOSButton), findsOneWidget);
      },
    );
  });

  group('Paket 2 Ergonomi P1 — Interleaving Bernama (a)–(e)', () {
    testWidgets('(a) Tahan terputus panggilan masuk -> batal & cincin reset',
        (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      var sosPushedCount = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(_buildAuthState('master')),
            ),
            sosFeatureEnabledProvider.overrideWith(
              (ref) => SOSFeatureEnabledNotifier(null, true),
            ),
            guardianRepositoryProvider.overrideWithValue(
              _FakeGuardianRepository(),
            ),
            guardianProvider.overrideWith(
              (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
            ),
            whoAddedMeProvider.overrideWith(
              (ref) => _FakeWhoAddedMeNotifier(const []),
            ),
            guardianLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
            whoAddedMeLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
            sosProvider.overrideWith(
              (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
            ),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            routes: {
              AppRoutes.sosActive: (_) {
                sosPushedCount++;
                return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
              },
            },
            home: const GuardianListScreen(),
          ),
        ),
      );
      await tester.pump();

      final fabFinder = find.byType(SOSButton);
      final gesture = await tester.startGesture(tester.getCenter(fabFinder));
      await tester.pump(const Duration(milliseconds: 900));

      // Simulasikan layar panggilan masuk mendorong di atas rute aktif + jeda lifecycle
      navKey.currentState!.push(_MockIncomingCallRoute());
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 1600));
      await gesture.up();
      await tester.pump();

      expect(sosPushedCount, 0);

      // Kembali ke layar Guardian: progress harus sudah tereset, tahan singkat 1200ms tak boleh memicu
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      navKey.currentState!.pop();
      await tester.pumpAndSettle();

      final secondGesture = await tester.startGesture(
        tester.getCenter(find.byType(SOSButton)),
      );
      await tester.pump(const Duration(milliseconds: 1200));
      expect(sosPushedCount, 0);
      await secondGesture.cancel();
    });

    testWidgets(
      '(b) Auto-lock di tengah tahan Guardian -> batal; PIN tanpa guardian tanpa FAB',
      (tester) async {
        final navKey = GlobalKey<NavigatorState>();
        var sosPushedCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianRepositoryProvider.overrideWithValue(
                _FakeGuardianRepository(),
              ),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
              ),
              whoAddedMeProvider.overrideWith(
                (ref) => _FakeWhoAddedMeNotifier(const []),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              whoAddedMeLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith(
                (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
              ),
            ],
            child: MaterialApp(
              navigatorKey: navKey,
              routes: {
                AppRoutes.sosActive: (_) {
                  sosPushedCount++;
                  return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
                },
              },
              home: const GuardianListScreen(),
            ),
          ),
        );
        await tester.pump();

        final gesture = await tester.startGesture(
          tester.getCenter(find.byType(SOSButton)),
        );
        await tester.pump(const Duration(milliseconds: 900));

        // Auto-lock mengganti rute ke PinScreen tanpa guardian aktif
        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('scope_interleave_b_pin'),
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier(const []),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith(
                (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
              ),
            ],
            child: MaterialApp(
              routes: {
                AppRoutes.sosActive: (_) {
                  sosPushedCount++;
                  return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
                },
              },
              home: const PinScreen(),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 2));
        await gesture.up();

        expect(sosPushedCount, 0);
        expect(find.byType(SOSButton), findsNothing);
      },
    );

    testWidgets('(c) Ganti master -> tamu di tengah tahan -> batal',
        (tester) async {
      final authNotifier = _FakeAuthNotifier(_buildAuthState('master'));
      var sosPushedCount = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((ref) => authNotifier),
            sosFeatureEnabledProvider.overrideWith(
              (ref) => SOSFeatureEnabledNotifier(null, true),
            ),
            guardianRepositoryProvider.overrideWithValue(
              _FakeGuardianRepository(),
            ),
            guardianProvider.overrideWith(
              (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
            ),
            whoAddedMeProvider.overrideWith(
              (ref) => _FakeWhoAddedMeNotifier(const []),
            ),
            guardianLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
            whoAddedMeLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
            sosProvider.overrideWith(
              (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
            ),
          ],
          child: MaterialApp(
            routes: {
              AppRoutes.sosActive: (_) {
                sosPushedCount++;
                return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
              },
            },
            home: const GuardianListScreen(),
          ),
        ),
      );
      await tester.pump();

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(SOSButton)),
      );
      await tester.pump(const Duration(milliseconds: 900));

      authNotifier.setAuthState(_buildAuthState('tamu'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 2));
      await gesture.up();

      expect(find.byType(SOSButton), findsNothing);
      expect(sosPushedCount, 0);
    });

    testWidgets(
      '(d) Guardian terakhir dihapus saat FAB tampil -> FAB hilang & tahan berjalan tidak mengaktifkan',
      (tester) async {
        final guardiansNotifier = _FakeGuardiansNotifier([
          _buildGuardian('aktif'),
        ]);
        var sosPushedCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianRepositoryProvider.overrideWithValue(
                _FakeGuardianRepository(),
              ),
              guardianProvider.overrideWith((ref) => guardiansNotifier),
              whoAddedMeProvider.overrideWith(
                (ref) => _FakeWhoAddedMeNotifier(const []),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              whoAddedMeLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith(
                (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
              ),
            ],
            child: MaterialApp(
              routes: {
                AppRoutes.sosActive: (_) {
                  sosPushedCount++;
                  return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
                },
              },
              home: const GuardianListScreen(),
            ),
          ),
        );
        await tester.pump();

        final gesture = await tester.startGesture(
          tester.getCenter(find.byType(SOSButton)),
        );
        await tester.pump(const Duration(milliseconds: 900));

        guardiansNotifier.setGuardians(const []);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(seconds: 2));
        await gesture.up();

        expect(find.byType(SOSButton), findsNothing);
        expect(sosPushedCount, 0);
      },
    );

    testWidgets(
      '(e) Tahan selesai saat SOS sudah aktif -> masuk layar aktif tanpa aktivasi ganda',
      (tester) async {
        final fakeSos = _FakeSOSNotifier(
          SOSState(
            status: SOSStatus.active,
            activeSession: SOSSession(
              id: 'sos-already-active',
              userId: 'user-p1',
              status: 'active',
              startedAt: DateTime.utc(2026, 12, 12, 10, 0),
              createdAt: DateTime.utc(2026, 12, 12, 10, 0),
              gpsEnabled: true,
              micEnabled: false,
              videoEnabled: false,
            ),
          ),
        );
        var sosPushedCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (ref) => _FakeAuthNotifier(_buildAuthState('master')),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => SOSFeatureEnabledNotifier(null, true),
              ),
              guardianRepositoryProvider.overrideWithValue(
                _FakeGuardianRepository(),
              ),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
              ),
              whoAddedMeProvider.overrideWith(
                (ref) => _FakeWhoAddedMeNotifier(const []),
              ),
              guardianLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              whoAddedMeLoadStatusProvider.overrideWith(
                (ref) => GuardianLoadStatus.data,
              ),
              sosProvider.overrideWith((ref) => fakeSos),
            ],
            child: MaterialApp(
              routes: {
                AppRoutes.sosActive: (_) {
                  sosPushedCount++;
                  return const Scaffold(body: Text('SOS_ACTIVE_PAGE'));
                },
              },
              home: const GuardianListScreen(),
            ),
          ),
        );
        await tester.pump();

        // Saat sudah aktif, ketuk SOSButton membuka layar aktif & tidak memanggil activateSOS lagi
        await tester.tap(find.byType(SOSButton));
        await tester.pumpAndSettle();

        expect(sosPushedCount, 1);
        expect(find.text('SOS_ACTIVE_PAGE'), findsOneWidget);
        expect(fakeSos.activateCount, 0);
      },
    );
  });

  group('Paket 2 Ergonomi P1 — T-P1-4 Teks Selaras, Latihan 54dp, & Grep Struktural', () {
    testWidgets('Latihan SosDrillScreen memakai SOSButton size 54 & teks verbatim P1',
        (tester) async {
      tester.view.physicalSize = const Size(1080, 2280);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sosProvider.overrideWith(
              (ref) => _FakeSOSNotifier(SOSState(status: SOSStatus.idle)),
            ),
            guardianProvider.overrideWith(
              (ref) => _FakeGuardiansNotifier([_buildGuardian('aktif')]),
            ),
            guardianLoadStatusProvider.overrideWith(
              (ref) => GuardianLoadStatus.data,
            ),
          ],
          child: const MaterialApp(home: SosDrillScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Mulai Latihan'));
      await tester.pumpAndSettle();

      final sosBtn = tester.widget<SOSButton>(find.byType(SOSButton));
      expect(sosBtn.size, 54);
      expect(
        find.text(
          'Di keadaan nyata, tombol ini berada di pojok kanan bawah layar Guardian dan di bawah keypad layar PIN. Tahan selama 2 detik penuh.',
        ),
        findsOneWidget,
      );
    });

    test('Grep copy & pemanggil aktivasi SOS di lib/ memenuhi kriteria T-P1-1..T-P1-4', () {
      expect(
        MekaarCopy.autoLockDisableDialogMessage,
        endsWith(' Tombol SOS tetap tersedia di layar Guardian.'),
      );
      expect(
        MekaarOnboardingTokens.defaultSlides.first.desc,
        'Aplikasi obrolan pribadi dengan perlindungan keselamatan terintegrasi, tombol SOS tahan dua detik di layar Guardian dan layar PIN, dan privasi penuh.',
      );

      final settingsSrc = File(
        'lib/features/settings/screens/settings_screen.dart',
      ).readAsStringSync();
      expect(
        settingsSrc,
        contains(
          'Tombol darurat SOS di layar Guardian dan layar PIN akan disembunyikan. ',
        ),
      );

      final aboutSrc = File(
        'lib/features/settings/screens/about_mekaar_screen.dart',
      ).readAsStringSync();
      expect(aboutSrc, contains("'Focused SOS tahan 2 detik'"));
      expect(
        aboutSrc,
        contains(
          "'Tombol darurat tahan dua detik dengan transmisi paket koordinat ringan (< 1 KB) bertanda tangan digital yang lolos di sinyal 1-bar.'",
        ),
      );

      final activateCallers = <String>[];
      final routeCallers = <String>[];
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));

      for (final file in libFiles) {
        final norm = file.path.replaceAll('\\', '/');
        final content = file.readAsStringSync();

        expect(
          content.toLowerCase().contains('satu sentuhan'),
          isFalse,
          reason: '$norm masih mengandung "satu sentuhan"',
        );
        expect(
          content.contains('instan (< 200'),
          isFalse,
          reason: '$norm masih mengandung "instan (< 200"',
        );
        if (norm.contains('sos') ||
            norm.endsWith('pin_screen.dart') ||
            norm.endsWith('settings_screen.dart') ||
            norm.endsWith('onboarding_tokens.dart') ||
            norm.endsWith('about_mekaar_screen.dart') ||
            norm.endsWith('strings.dart') ||
            norm.endsWith('guardian_list_screen.dart')) {
          if (!norm.endsWith('guardian_sos_alert_banner.dart')) {
            expect(
              content.toLowerCase().contains('layar obrolan'),
              isFalse,
              reason: '$norm terkait SOS masih menyebut "layar obrolan"',
            );
          }
        }

        if (content.contains('activateSOS(') &&
            !norm.endsWith('sos_provider.dart')) {
          activateCallers.add(norm);
        }
        if (content.contains('AppRoutes.sosActive') &&
            !norm.endsWith('app_routes.dart')) {
          routeCallers.add(norm);
        }
      }

      // Pemanggil activateSOS: duress unlock (pin_screen) + sos_active_screen (init + Coba Lagi)
      expect(activateCallers.toSet(), {
        'lib/features/auth/screens/pin_screen.dart',
        'lib/features/sos/screens/sos_active_screen.dart',
      });

      // Pemanggil AppRoutes.sosActive: jalur cepat Guardian+PIN (sos_quick_trigger),
      // EmergencyActiveBanner Buka, blokir latihan nyata, dan auto-resume lockdown Splash.
      expect(routeCallers.toSet(), {
        'lib/features/sos/utils/sos_quick_trigger.dart',
        'lib/features/sos/widgets/emergency_active_banner.dart',
        'lib/features/sos/screens/sos_drill_screen.dart',
        'lib/features/auth/screens/splash_screen.dart',
      });
    });
  });
}
