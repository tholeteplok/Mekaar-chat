import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/app.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/core/widgets/screen_protection_widgets.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/pinned_rooms_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'user_wave2';
}

class _StubScreenProtectionRepository extends ScreenProtectionRepository {
  bool shouldFail;
  RoomScreenProtection nextState = const RoomScreenProtection(
    effective: false,
    callerEnabled: false,
    protectorCount: 0,
    participantCount: 2,
    lastChange: null,
  );

  _StubScreenProtectionRepository({
    this.shouldFail = false,
  }) : super(_FakeSupabaseService());

  @override
  Future<RoomScreenProtection> getRoomState(String roomId) async {
    if (shouldFail) {
      throw Exception('offline');
    }
    return nextState;
  }
}

class _SpyNativeScreenProtection extends Fake
    implements NativeScreenProtection {
  final List<bool> calls = [];

  @override
  Stream<bool> get captureState => const Stream<bool>.empty();

  @override
  Future<void> setEnabled(bool enabled) async {
    calls.add(enabled);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Gelombang 2 Kebocoran Platform Android & iOS (P-01, P-06)', () {
    testWidgets(
      'P-01: MekaarApp mengabaikan inactive (anti-flicker) dan menampilkan tirai blur polos tanpa kotak hijau saat paused/hidden',
      (tester) async {
        await tester.pumpWidget(const ProviderScope(child: MekaarApp()));
        await tester.pump();

        var overlay = tester.widget<ScreenCaptureProtectionOverlay>(
          find.byType(ScreenCaptureProtectionOverlay),
        );
        expect(overlay.visible, isFalse);

        // Transisi sesaat inactive (notifikasi/dialog) tidak boleh memicu tirai/flicker
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();

        overlay = tester.widget<ScreenCaptureProtectionOverlay>(
          find.byType(ScreenCaptureProtectionOverlay),
        );
        expect(overlay.visible, isFalse);
        expect(find.text('Privasi Terlindungi'), findsNothing);

        // Simulasikan pindah ke background (paused) -> tirai blur polos tampil tanpa kotak hijau
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();

        overlay = tester.widget<ScreenCaptureProtectionOverlay>(
          find.byType(ScreenCaptureProtectionOverlay),
        );
        expect(overlay.visible, isTrue);
        expect(overlay.isAppSwitcherMode, isTrue);
        expect(find.text('Privasi Terlindungi'), findsNothing);

        // Kembali ke foreground (resumed) -> tirai menghilang
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();

        overlay = tester.widget<ScreenCaptureProtectionOverlay>(
          find.byType(ScreenCaptureProtectionOverlay),
        );
        expect(overlay.visible, isFalse);
        expect(find.text('Privasi Terlindungi'), findsNothing);

        // Habiskan timer splash & auto-lock agar tidak ada pending timer assertion
        await tester.pump(const Duration(seconds: 3));
        await tester.pump(const Duration(minutes: 2));
      },
    );

    test(
      'P-06 (PinnedRoomsNotifier): menyimpan dengan kunci buram pr_v2_* dan memigrasi kunci _decoy legacy',
      () async {
        SharedPreferences.setMockInitialValues({
          'pinned_rooms_usr_1_decoy': ['room_a', 'room_b'],
        });

        final notifier = PinnedRoomsNotifier(userId: 'usr_1', isGuest: true);
        await notifier.loadFuture;

        expect(notifier.state, ['room_a', 'room_b']);

        final prefs = await SharedPreferences.getInstance();
        final opaqueKey = PinnedRoomsNotifier.opaqueStorageKey(
          userId: 'usr_1',
          isGuest: true,
        );
        expect(opaqueKey, startsWith('pr_v2_'));
        expect(opaqueKey, isNot(contains('decoy')));
        expect(opaqueKey, isNot(contains('master')));
        expect(opaqueKey, isNot(contains('usr_1')));

        expect(prefs.getStringList(opaqueKey), ['room_a', 'room_b']);
        expect(prefs.getStringList('pinned_rooms_usr_1_decoy'), isNull);

        await notifier.togglePin('room_c');
        expect(prefs.getStringList(opaqueKey), ['room_c', 'room_a', 'room_b']);
        expect(
          prefs.getKeys().where((k) => k.contains('decoy') || k.contains('master')),
          isEmpty,
        );

        notifier.dispose();
      },
    );

    test(
      'P-06 (ScreenProtectionController): menyimpan cache proteksi ruang ke secure storage dan menghapus kunci plaintext lama',
      () async {
        const roomId = 'room_secret_42';
        final legacyKey = 'screen_protection_room_$roomId';
        SharedPreferences.setMockInitialValues({
          legacyKey: false,
        });

        final repo = _StubScreenProtectionRepository(shouldFail: true);
        final native = _SpyNativeScreenProtection();
        final controller = ScreenProtectionController(
          repository: repo,
          native: native,
          secureStorage: MekaarSecureStorage.instance,
        );

        // Saat offline pertama kali: baca fallback legacy, migrasikan ke secure storage, hapus legacy plaintext
        await controller.refresh(roomId);
        expect(controller.stateFor(roomId).effective, isFalse);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey(legacyKey), isFalse);

        final opaqueKey = ScreenProtectionController.opaqueRoomCacheKey(roomId);
        expect(opaqueKey, startsWith('sp_room_'));
        expect(opaqueKey, isNot(contains(roomId)));
        expect(
          await MekaarSecureStorage.instance.read(key: opaqueKey),
          equals('0'),
        );

        // Saat online kembali dengan proteksi aktif -> tulis '1' ke secure storage tanpa menulis prefs plaintext
        repo.shouldFail = false;
        repo.nextState = const RoomScreenProtection(
          effective: true,
          callerEnabled: true,
          protectorCount: 1,
          participantCount: 2,
          lastChange: null,
        );
        await controller.refresh(roomId);

        expect(controller.stateFor(roomId).effective, isTrue);
        expect(prefs.containsKey(legacyKey), isFalse);
        expect(
          await MekaarSecureStorage.instance.read(key: opaqueKey),
          equals('1'),
        );

        await controller.dispose();
      },
    );
  });
}
