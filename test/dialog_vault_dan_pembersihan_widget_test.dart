import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pin_keypad.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pin_verification_sheet.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/trip_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/private_vault_dialogs.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_list_screen.dart';
import 'package:mekaar_chat/features/guardian/widgets/start_hangout_sheet.dart';
import 'package:mekaar_chat/features/settings/providers/trip_provider.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeActiveSessionAuthNotifier extends AuthNotifier {
  _FakeActiveSessionAuthNotifier({
    required this.activeSessionPin,
    required this.otherSessionPin,
  }) : super(_FakeAuthRepository()) {
    state = AuthState(isLoading: false, isPinSet: true);
  }

  final String activeSessionPin;
  final String otherSessionPin;

  @override
  Future<bool> validatePIN(String pin, {bool allowDecoy = true}) async {
    return pin == activeSessionPin;
  }

  @override
  Future<bool> verifyActiveSessionPin(
    String pin, {
    String? userId,
  }) async {
    if (pin == otherSessionPin) return false;
    return pin == activeSessionPin;
  }
}

class _FakeGuardianNotifier extends StateNotifier<List<Guardian>>
    implements GuardiansNotifier {
  _FakeGuardianNotifier() : super(const []);

  @override
  Future<void> refreshGuardians({bool forceLoading = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeWhoAddedMeNotifier extends StateNotifier<List<Guardian>>
    implements WhoAddedMeNotifier {
  _FakeWhoAddedMeNotifier() : super(const []);

  @override
  Future<void> refresh() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSosNotifier extends StateNotifier<SOSState> implements SOSNotifier {
  _FakeSosNotifier() : super(SOSState());

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

List<File> _allLibDartFiles() {
  return Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    AppNavigator.currentRouteName = AppRoutes.home;
  });

  testWidgets('dialog_kode_vault_keyboard_tidak_muncul_lagi', (tester) async {
    // 1. Penjaga struktural: dialog kode vault lama & API slot passcode yatim nol di lib/
    final legacySymbols = [
      'showUnlockPasscodeDialog',
      'showSetPasscodeDialog',
      'showChangePasscodeDialog',
      '_SetPasscodeDialog',
      '_UnlockPasscodeDialog',
      'setSlotPasscode',
      'verifySlotPasscode',
      'deleteSlotPasscode',
    ];
    for (final file in _allLibDartFiles()) {
      final src = file.readAsStringSync();
      for (final sym in legacySymbols) {
        expect(
          src.contains(sym),
          isFalse,
          reason: 'Simbol lama $sym masih ditemukan di ${file.path}',
        );
      }
    }

    // 2. Verifikasi perilaku sheet PIN sesi aktif (keypad dalam aplikasi, tanpa keyboard sistem)
    final authNotifier = _FakeActiveSessionAuthNotifier(
      activeSessionPin: '123456',
      otherSessionPin: '654321',
    );
    bool? result;
    late WidgetRef capturedRef;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith((_) => authNotifier),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      result =
                          await PrivateVaultDialogs.verifyVaultAccessWithPin(
                        context,
                        ref,
                      );
                    },
                    child: const Text('Buka Vault'),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );

    // Batal tidak membuka vault
    await tester.tap(find.text('Buka Vault'));
    await tester.pumpAndSettle();
    expect(find.byType(MekaarPinVerificationSheet), findsOneWidget);
    expect(find.byType(MekaarPinKeypad), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(capturedRef.read(privateVaultUnlockedProvider), isFalse);

    // PIN sesi lain ('654321') ditolak
    await tester.tap(find.text('Buka Vault'));
    await tester.pumpAndSettle();
    for (final digit in ['6', '5', '4', '3', '2', '1']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 600)),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('PIN salah. Silakan coba lagi.'), findsOneWidget);
    expect(capturedRef.read(privateVaultUnlockedProvider), isFalse);

    // PIN sesi aktif ('123456') membuka vault
    for (final digit in ['1', '2', '3', '4', '5', '6']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    for (int i = 0;
        i < 20 && find.byType(MekaarPinVerificationSheet).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(capturedRef.read(privateVaultUnlockedProvider), isTrue);
    expect(capturedRef.read(unlockedVaultSlotsProvider), equals({1, 2, 3}));
  });

  testWidgets('pintu_masuk_hangout_terhubung_dan_widget_mati_dihapus', (
    tester,
  ) async {
    // 1. Penjaga struktural: kesembilan widget mati nol di lib/
    const deadWidgets = [
      'AnimatedCounter',
      'SettingsLogoutTile',
      'PrivateVaultActiveBanner',
      'ReconnectingBadge',
      'E2eePreparationBanner',
      'HoldToConfirmButton',
      'SettingsExpandableCard',
      'MekaarNotificationDot',
      'MekaarFrostedActionButton',
    ];
    for (final file in _allLibDartFiles()) {
      final src = file.readAsStringSync();
      for (final name in deadWidgets) {
        expect(
          RegExp('\\b$name\\b').hasMatch(src),
          isFalse,
          reason: 'Widget mati $name masih ditemukan di ${file.path}',
        );
      }
    }

    // 2. Pintu masuk StartHangoutSheet terpasang di GuardianListScreen saat trip aktif
    final guardianSrc = File(
      'lib/features/guardian/screens/guardian_list_screen.dart',
    ).readAsStringSync();
    expect(guardianSrc, contains('StartHangoutSheet.show(context)'));

    final activeTrip = UserTrip(
      id: 'trip-active-1',
      userId: 'user-1',
      title: 'Pulang ke Kampus',
      destinationZone: const TripZone(
        label: 'Kampus',
        latitude: -6.2,
        longitude: 106.8,
        radiusMeters: 200,
      ),
      guardians: const [],
      createdAt: DateTime.utc(2026, 12, 18, 1, 0),
      status: TripStatus.scheduled,
      isActive: true,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          guardianProvider.overrideWith((_) => _FakeGuardianNotifier()),
          whoAddedMeProvider.overrideWith((_) => _FakeWhoAddedMeNotifier()),
          sosProvider.overrideWith((_) => _FakeSosNotifier()),
          userTripsProvider.overrideWith((_) => [activeTrip]),
        ],
        child: const MaterialApp(
          home: GuardianListScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final hangoutButton = find.byTooltip('Mulai Sesi Hangout');
    final quickTripButton = find.byTooltip('Antar Aku Pulang');
    expect(hangoutButton, findsOneWidget);
    expect(quickTripButton, findsOneWidget);
    expect(
      tester.getSize(hangoutButton),
      equals(tester.getSize(quickTripButton)),
    );

    await tester.tap(hangoutButton);
    await tester.pumpAndSettle();
    expect(find.byType(StartHangoutSheet), findsOneWidget);
  });
}
