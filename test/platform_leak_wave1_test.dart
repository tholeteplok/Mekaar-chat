import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/vault_item.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/vault_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_e2ee_restore_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SpyNativeScreenProtection extends Fake
    implements NativeScreenProtection {
  final List<bool> screenProtectionCalls = [];

  @override
  Stream<bool> get captureState => const Stream<bool>.empty();

  @override
  Future<void> setEnabled(bool enabled) async {
    screenProtectionCalls.add(enabled);
  }
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'user_test_1';
}

class _FakeScreenProtectionRepository extends ScreenProtectionRepository {
  _FakeScreenProtectionRepository() : super(_FakeSupabaseService());
}

class _FakeVaultRepository extends Fake implements VaultRepository {
  @override
  Future<int> repairLegacyDecryptedItems({
    Future<Message?> Function(String messageId)? messageLookup,
  }) async =>
      0;

  @override
  Future<List<VaultItem>> getVaultItems({
    VaultFileType? filter,
    String? query,
  }) async =>
      const <VaultItem>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Gelombang 1 Kebocoran Platform Android (P-02, P-04, P-11)', () {
    testWidgets(
      'P-02: VaultScreen mendaftarkan permukaan wajib FLAG_SECURE saat dibuka & melepasnya saat ditutup',
      (tester) async {
        final spyNative = _SpyNativeScreenProtection();
        final fakeRepo = _FakeScreenProtectionRepository();
        late ScreenProtectionController controller;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              supabaseServiceProvider.overrideWithValue(_FakeSupabaseService()),
              screenProtectionControllerProvider.overrideWith((ref) {
                controller = ScreenProtectionController(
                  repository: fakeRepo,
                  native: spyNative,
                );
                ref.onDispose(controller.dispose);
                return controller;
              }),
              vaultRepositoryProvider.overrideWithValue(_FakeVaultRepository()),
            ],
            child: const MaterialApp(
              home: VaultScreen(),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(controller.hasProtectedSurface, isTrue);
        expect(spyNative.screenProtectionCalls, contains(true));

        // Tutup VaultScreen -> harus melepas permukaan wajib
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();

        expect(controller.hasProtectedSurface, isFalse);
        expect(spyNative.screenProtectionCalls.last, isFalse);
      },
    );

    test('P-04: Tidak ada pemanggilan raw print() di seluruh direktori lib/', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue);

      final rawPrintPattern = RegExp(r'(?<!debug)\bprint\s*\(');
      final violations = <String>[];

      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i].trimLeft();
          if (line.startsWith('//') || line.startsWith('///')) continue;
          if (rawPrintPattern.hasMatch(line)) {
            violations.add('${entity.path}:${i + 1}: $line');
          }
        }
      }

      expect(
        violations,
        isEmpty,
        reason: 'Semua log Dart harus via debugPrint atau Logger agar senyap di Release Mode.',
      );
    });

    testWidgets(
      'P-11: Kolom PIN pemulihan E2EE mematikan autocorrect & enableSuggestions secara eksplisit',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Center(
                    child: ElevatedButton(
                      onPressed: () {
                        ChatE2eeRestoreSheet.show(
                          context,
                          ref: ref,
                          roomId: 'room_1',
                          isGroup: false,
                        );
                      },
                      child: const Text('Buka Restore PIN'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Restore PIN'));
        await tester.pumpAndSettle();

        final pinField = tester.widget<TextField>(find.byType(TextField));
        expect(pinField.obscureText, isTrue);
        expect(pinField.autocorrect, isFalse);
        expect(pinField.enableSuggestions, isFalse);
      },
    );
  });
}
