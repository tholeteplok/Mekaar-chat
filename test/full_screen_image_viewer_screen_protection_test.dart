import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/bubbles/full_screen_image_viewer.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';

class _FakeNativeScreenProtection extends NativeScreenProtection {
  bool currentEnabled = false;
  final List<bool> calls = <bool>[];

  @override
  Future<void> setEnabled(bool enabled) async {
    currentEnabled = enabled;
    calls.add(enabled);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 1x1 transparent PNG
  final pngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
  );

  testWidgets(
    'FullScreenImageViewer memakai enterMandatorySurface ref-counted dan tidak mematikan surface lain',
    (tester) async {
      final fakeNative = _FakeNativeScreenProtection();
      final controller = ScreenProtectionController(
        repository: ScreenProtectionRepository(SupabaseService()),
        native: fakeNative,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenProtectionControllerProvider.overrideWithValue(controller),
          ],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(ctx).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => FullScreenImageViewer(
                            imageProvider: MemoryImage(pngBytes),
                          ),
                        ),
                      );
                    },
                    child: const Text('Buka Foto'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Buka FullScreenImageViewer -> FLAG_SECURE aktif
      await tester.tap(find.text('Buka Foto'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fakeNative.currentEnabled, isTrue);

      // Tutup -> FLAG_SECURE dilepas karena tidak ada surface lain
      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fakeNative.currentEnabled, isFalse);

      // Jika surface lain (mis. vault_screen) aktif, tutup FullScreenImageViewer tetap menjaganya aktif
      await controller.enterMandatorySurface('vault_screen');
      expect(fakeNative.currentEnabled, isTrue);

      await tester.tap(find.text('Buka Foto'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fakeNative.currentEnabled, isTrue);

      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fakeNative.currentEnabled, isTrue);
    },
  );
}
