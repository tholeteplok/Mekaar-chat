import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/private_vault_dialogs.dart';
import 'package:mekaar_chat/main.dart' as app_main;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AppNavigator.currentRouteName = null;
    app_main.debugResetColdStartRoutes();
  });

  group('Vault Notification vs PIN Lock Guard Regression Tests', () {
    testWidgets(
      'AppNavigator.observer tidak menimpa AppRoutes.pin dengan null saat dialog anonim muncul',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: AppNavigator.navigatorKey,
            navigatorObservers: [AppNavigator.observer],
            initialRoute: AppRoutes.pin,
            onGenerateRoute: (settings) {
              if (settings.name == AppRoutes.pin) {
                return MaterialPageRoute<void>(
                  settings: settings,
                  builder: (context) => Scaffold(
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () {
                          showDialog<void>(
                            context: context,
                            builder: (_) => const AlertDialog(
                              title: Text('Dialog Anonim'),
                            ),
                          );
                        },
                        child: const Text('Buka Dialog'),
                      ),
                    ),
                  ),
                );
              }
              return null;
            },
          ),
        );

        expect(AppNavigator.currentRouteName, AppRoutes.pin);

        await tester.tap(find.text('Buka Dialog'));
        await tester.pumpAndSettle();

        expect(find.text('Dialog Anonim'), findsOneWidget);
        expect(AppNavigator.currentRouteName, AppRoutes.pin);

        Navigator.of(AppNavigator.currentContext!).pop();
        await tester.pumpAndSettle();

        expect(AppNavigator.currentRouteName, AppRoutes.pin);
      },
    );

    testWidgets(
      'showUnlockPasscodeDialog menolak muncul saat isLockScreenActive == true walau currentRouteName bukan pin',
      (tester) async {
        late AutoLockController autoLock;
        bool? dialogResult;

        await tester.pumpWidget(
          ProviderScope(
            child: Consumer(
              builder: (context, ref, _) {
                autoLock = ref.read(autoLockControllerProvider);
                return MaterialApp(
                  home: Scaffold(
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () async {
                          dialogResult =
                              await PrivateVaultDialogs.verifyVaultAccessWithPin(
                            context,
                            ref,
                          );
                        },
                        child: const Text('Coba Buka Vault'),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );

        AppNavigator.currentRouteName = AppRoutes.home;
        autoLock.markPinScreenActive(true);

        await tester.tap(find.text('Coba Buka Vault'));
        await tester.pumpAndSettle();

        expect(dialogResult, isFalse);
        expect(find.text('Buka Kontak Tersembunyi'), findsNothing);
      },
    );

    testWidgets(
      'showUnlockPasscodeDialog menolak muncul saat AppNavigator.currentRouteName == AppRoutes.pin',
      (tester) async {
        bool? dialogResult;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () async {
                        dialogResult =
                            await PrivateVaultDialogs.verifyVaultAccessWithPin(
                          context,
                        );
                      },
                      child: const Text('Coba Buka Vault'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        AppNavigator.currentRouteName = AppRoutes.pin;

        await tester.tap(find.text('Coba Buka Vault'));
        await tester.pumpAndSettle();

        expect(dialogResult, isFalse);
        expect(find.text('Buka Kontak Tersembunyi'), findsNothing);
      },
    );

    testWidgets(
      'handleNotificationRoute menahan rute ke pendingNotificationRoutes dan tidak membocorkan dialog Vault saat isLockScreenActive == true',
      (tester) async {
        late AutoLockController autoLock;

        await tester.pumpWidget(
          ProviderScope(
            child: Consumer(
              builder: (context, ref, _) {
                autoLock = ref.read(autoLockControllerProvider);
                return MaterialApp(
                  navigatorKey: AppNavigator.navigatorKey,
                  navigatorObservers: [AppNavigator.observer],
                  initialRoute: AppRoutes.home,
                  onGenerateRoute: (settings) => MaterialPageRoute<void>(
                    settings: settings,
                    builder: (_) => const Scaffold(body: Text('Layar Utama')),
                  ),
                );
              },
            ),
          ),
        );

        autoLock.markPinScreenActive(true);

        const vaultRoute = NotificationRoute(
          type: NotificationRouteType.message,
          roomId: 'room-vault-1',
          chatName: 'Kontak Vault',
          otherUserId: 'user-vault-1',
        );

        // Baik normal tap maupun skenario race condition bypassLockCheck: true
        app_main.handleNotificationRoute(vaultRoute);
        app_main.handleNotificationRoute(vaultRoute, bypassLockCheck: true);
        await tester.pumpAndSettle();

        expect(autoLock.pendingNotificationRoutes.length, 1);
        expect(autoLock.pendingNotificationRoutes.first.roomId, 'room-vault-1');
        expect(find.text('Buka Kontak Tersembunyi'), findsNothing);
      },
    );
  });
}
