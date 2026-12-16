import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/animations.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pin_keypad.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/pin_screen.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockAuthNotifier extends AuthNotifier {
  _MockAuthNotifier() : super(FakeAuthRepository()) {
    state = AuthState(isLoading: false, isPinSet: true);
  }
}

class FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeSosNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  _FakeSosNotifier() : super(SOSState());

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeGuardiansNotifier extends StateNotifier<List<Guardian>>
    implements GuardiansNotifier {
  _FakeGuardiansNotifier(super.initial);

  void setGuardians(List<Guardian> list) => state = list;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSosFeatureEnabledNotifier extends StateNotifier<bool>
    implements SOSFeatureEnabledNotifier {
  _FakeSosFeatureEnabledNotifier(super.initial);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Guardian _activeGuardian() => Guardian(
      id: 'g-1',
      ownerId: 'u-1',
      guardianId: 'u-2',
      name: 'Penjaga',
      email: 'penjaga@example.com',
      permissions: const {'sos': true},
      storageOption: 'stream_only',
      status: 'active',
      createdAt: DateTime.utc(2026, 12, 1),
      updatedAt: DateTime.utc(2026, 12, 1),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PinScreen Keypad Tactile PressableScale Tests', () {
    testWidgets(
      'Tombol keypad PIN menggunakan PressableScale tanpa InkResponse/InkWell kotak dan mengecil saat ditekan',
      (tester) async {
        tester.view.physicalSize = const Size(540, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => _MockAuthNotifier()),
              sosProvider.overrideWith((ref) => _FakeSosNotifier()),
            ],
            child: const MaterialApp(
              home: PinScreen(isSetup: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Pastikan tidak ada InkResponse atau InkWell pada tombol numpad (bebas efek tekan kotak)
        expect(find.byType(InkResponse), findsNothing);

        // Setiap tombol angka (0-9), Lupa/empty, & backspace menggunakan PressableScale
        expect(find.byType(PressableScale), findsAtLeastNWidgets(11));

        final digit5Finder = find.text('5');
        expect(digit5Finder, findsOneWidget);

        // Tekan dan tahan tombol '5' -> AnimatedScale harus mengecil ke 0.92
        final pressableOf5 = find.ancestor(
          of: digit5Finder,
          matching: find.byType(PressableScale),
        );
        expect(pressableOf5, findsOneWidget);

        final gesture = await tester.startGesture(tester.getCenter(digit5Finder));
        await tester.pump(const Duration(milliseconds: 50));

        final animatedScaleDuringPress = tester.widget<AnimatedScale>(
          find.descendant(
            of: pressableOf5,
            matching: find.byType(AnimatedScale),
          ),
        );
        expect(animatedScaleDuringPress.scale, equals(0.92));

        // Lepas sentuhan -> skala kembali ke 1.0
        await gesture.up();
        await tester.pumpAndSettle();

        final animatedScaleAfterRelease = tester.widget<AnimatedScale>(
          find.descendant(
            of: pressableOf5,
            matching: find.byType(AnimatedScale),
          ),
        );
        expect(animatedScaleAfterRelease.scale, equals(1.0));
      },
    );

    testWidgets(
      'keypad PIN statis ada/tidak ada SOS (temuan lapangan 15 Des 2026)',
      (tester) async {
        tester.view.physicalSize = const Size(540, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // 1. Tanpa guardian -> SOS tidak tampil
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => _MockAuthNotifier()),
              sosProvider.overrideWith((ref) => _FakeSosNotifier()),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier(const <Guardian>[]),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => _FakeSosFeatureEnabledNotifier(true),
              ),
            ],
            child: const MaterialApp(home: PinScreen(isSetup: false)),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('pin_sos_fab')), findsNothing);
        final offsetWithoutSos = tester.getTopLeft(find.byType(MekaarPinKeypad));

        // 2. Dengan guardian aktif -> SOS tampil, offset keypad harus identik
        await tester.pumpWidget(
          ProviderScope(
            key: const ValueKey('scope-with-sos'),
            overrides: [
              authProvider.overrideWith((ref) => _MockAuthNotifier()),
              sosProvider.overrideWith((ref) => _FakeSosNotifier()),
              guardianProvider.overrideWith(
                (ref) => _FakeGuardiansNotifier(<Guardian>[_activeGuardian()]),
              ),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => _FakeSosFeatureEnabledNotifier(true),
              ),
            ],
            child: const MaterialApp(home: PinScreen(isSetup: false)),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('pin_sos_fab')), findsOneWidget);
        final offsetWithSos = tester.getTopLeft(find.byType(MekaarPinKeypad));
        expect(offsetWithSos, equals(offsetWithoutSos));
      },
    );

    testWidgets(
      'Interleaving: SOS muncul sesudah guardian termuat async di layar PIN -> keypad tidak bergeser',
      (tester) async {
        tester.view.physicalSize = const Size(540, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final guardiansNotifier = _FakeGuardiansNotifier(const <Guardian>[]);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => _MockAuthNotifier()),
              sosProvider.overrideWith((ref) => _FakeSosNotifier()),
              guardianProvider.overrideWith((ref) => guardiansNotifier),
              sosFeatureEnabledProvider.overrideWith(
                (ref) => _FakeSosFeatureEnabledNotifier(true),
              ),
            ],
            child: const MaterialApp(home: PinScreen(isSetup: false)),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('pin_sos_fab')), findsNothing);
        final beforeOffset = tester.getTopLeft(find.byType(MekaarPinKeypad));

        // Guardian termuat async setelah PinScreen tampil
        guardiansNotifier.setGuardians(<Guardian>[_activeGuardian()]);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('pin_sos_fab')), findsOneWidget);
        final afterOffset = tester.getTopLeft(find.byType(MekaarPinKeypad));
        expect(afterOffset, equals(beforeOffset));
      },
    );
  });
}
