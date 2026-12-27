import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_room_privacy_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/custom_disappearing_picker_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

class _FakeChatRepo extends Fake implements ChatRepository {
  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;

  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => false;

  @override
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async =>
      null;

  @override
  Future<Map<String, dynamic>?> getGroupDetails(String roomId) async => {
        'room': {'id': roomId, 'name': 'Grup Uji'},
        'participants': [
          {'profile_id': 'user-admin', 'role': 'owner'},
        ],
      };
}

class _FakeAuthNotifier extends StateNotifier<AuthState> implements AuthNotifier {
  _FakeAuthNotifier()
      : super(
          AuthState(
            user: const User(
              id: 'user-admin',
              appMetadata: {},
              userMetadata: {},
              aud: 'authenticated',
              createdAt: '2026-01-01T00:00:00Z',
            ),
          ),
        );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Widget _wrapApp(Widget home, {required String roomId}) {
  return ProviderScope(
    overrides: [
      chatRepositoryProvider.overrideWithValue(_FakeChatRepo()),
      authProvider.overrideWith((ref) => _FakeAuthNotifier()),
      roomScreenProtectionProvider(roomId).overrideWith(
        (ref) => Stream.value(const RoomScreenProtection.failClosed()),
      ),
      roomForwardingProtectionProvider(roomId).overrideWith(
        (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
      ),
    ],
    child: MaterialApp(home: home),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Pengaturan Privasi Obrolan full screen & indikator sheet tunggal', () {
    testWidgets(
      'privasi_obrolan_full_screen_sheet_dalam_tunggal',
      (tester) async {
        const roomId = 'room-priv-fs-1';
        final origins = ['Ruang Obrolan', 'Info Kontak', 'Detail Grup'];

        for (final origin in origins) {
          await tester.pumpWidget(
            _wrapApp(
              Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () => ChatRoomPrivacySheet.show(
                        ctx,
                        roomId: roomId,
                        isGroup: origin == 'Detail Grup',
                      ),
                      child: Text('Buka dari $origin'),
                    ),
                  ),
                ),
              ),
              roomId: roomId,
            ),
          );

          await tester.tap(find.text('Buka dari $origin'));
          await tester.pumpAndSettle();

          // T1: Terbuka sebagai halaman full screen (MekaarScaffold + CustomAppBar), 0 drag handle
          expect(find.byType(MekaarScaffold), findsOneWidget);
          expect(find.byType(CustomAppBar), findsOneWidget);
          expect(find.text('Pengaturan Privasi Obrolan'), findsOneWidget);
          expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsNothing);

          // Kembali ke layar asal
          await tester.tap(find.byTooltip('Kembali'));
          await tester.pumpAndSettle();
          expect(find.text('Buka dari $origin'), findsOneWidget);
        }

        // Buka sekali lagi untuk menguji menu dalam (bottom sheet tunggal)
        await tester.tap(find.text('Buka dari Detail Grup'));
        await tester.pumpAndSettle();

        // 1. Pesan Menghilang -> tepat 1 drag handle & 1 tombol Tutup
        await tester.scrollUntilVisible(
          find.text('Pesan Menghilang'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('Pesan Menghilang'));
        await tester.pumpAndSettle();
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsOneWidget);
        expect(find.byTooltip('Tutup'), findsOneWidget);
        expect(find.text('Pesan Menghilang'), findsWidgets);

        // Tutup via tombol Tutup -> halaman full screen tetap utuh
        await tester.tap(find.byTooltip('Tutup'));
        await tester.pumpAndSettle();
        expect(find.byType(MekaarScaffold), findsOneWidget);
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsNothing);

        // 2. Pembersihan Terjadwal -> tepat 1 drag handle & 1 tombol Tutup
        await tester.tap(find.text('Pembersihan Terjadwal'));
        await tester.pumpAndSettle();
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsOneWidget);
        expect(find.byTooltip('Tutup'), findsOneWidget);
        expect(find.text('Pembersihan Terjadwal'), findsWidgets);

        // Tutup via tombol back sistem (maybePop) -> halaman full screen tetap utuh
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        await navigator.maybePop();
        await tester.pumpAndSettle();
        expect(find.byType(MekaarScaffold), findsOneWidget);
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsNothing);

        // 3. Kustom Pesan Menghilang -> tepat 1 drag handle & 1 tombol Tutup
        final ctx = tester.element(find.byType(ChatRoomPrivacySheet));
        CustomDisappearingPickerSheet.show(context: ctx, initialMinutes: 15);
        await tester.pumpAndSettle();
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsOneWidget);
        expect(find.byTooltip('Tutup'), findsOneWidget);
        await tester.tap(find.byTooltip('Tutup'));
        await tester.pumpAndSettle();
        expect(find.byType(MekaarScaffold), findsOneWidget);
      },
    );

    testWidgets(
      'MekaarBottomSheet.show mencegah pembungkus ganda bila builder mengembalikan MekaarBottomSheet',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => MekaarBottomSheet.show<void>(
                    context: ctx,
                    title: 'Judul Luar',
                    builder: (_) => const MekaarBottomSheet(
                      title: 'Judul Dalam',
                      child: Text('Konten'),
                    ),
                  ),
                  child: const Text('Buka Sheet'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Sheet'));
        await tester.pumpAndSettle();
        expect(find.byKey(MekaarBottomSheet.dragHandleKey), findsOneWidget);
        expect(find.byTooltip('Tutup'), findsOneWidget);
      },
    );

    test(
      'pemeriksaan struktural: tidak ada pemanggil MekaarBottomSheet.show yang mengembalikan MekaarBottomSheet di luar helper sentral',
      () {
        final libDir = Directory('lib');
        final offenders = <String>[];
        final showCallRegex = RegExp(r'MekaarBottomSheet\.show(?:<[^>]*>)?\(');
        final rawSheetRegex = RegExp(r'\brawSheet:\s*true\b');
        for (final entity in libDir.listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final normalized = entity.path.replaceAll('\\', '/');
          if (normalized.endsWith('lib/core/widgets/mekaar_bottom_sheet.dart')) {
            continue;
          }
          final content = entity.readAsStringSync();
          if (RegExp(r'\breturn\s+(const\s+)?MekaarBottomSheet\(')
              .hasMatch(content)) {
            final isCentralWidget = normalized.contains('lib/core/widgets/');
            final showMatches = showCallRegex.allMatches(content).toList();
            final rawMatches = rawSheetRegex.allMatches(content).length;
            final allShowsUseRawSheet =
                showMatches.isNotEmpty && rawMatches >= showMatches.length;
            if (isCentralWidget && allShowsUseRawSheet) {
              continue;
            }
            offenders.add(normalized);
          }
        }
        expect(offenders, isEmpty, reason: 'Ditemukan MekaarBottomSheet ganda: $offenders');
      },
    );
  });
}
