import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/bubbles/location_bubble_card.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/data/models/location_payload.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChatRepository extends Fake implements ChatRepository {
  String? updatedMessageId;
  String? updatedContent;

  @override
  void clearSessionCaches() {}

  @override
  Future<void> updateMessageContent(String messageId, String newContent) async {
    updatedMessageId = messageId;
    updatedContent = newContent;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LK-05: Status stale LocationBubbleCard & cleanup sesi live yatim', () {
    testWidgets(
      'LocationBubbleCard menampilkan status TERHENTI dan menyembunyikan LIVE saat pembaruan melewati 5 menit',
      (tester) async {
        final nowUtc = DateTime.now().toUtc();
        final payload = LocationPayload(
          latitude: -6.2088,
          longitude: 106.8456,
          isLive: true,
          expiresAtUtc: nowUtc.add(const Duration(minutes: 15)),
          lastUpdatedAtUtc: nowUtc.subtract(const Duration(minutes: 6)),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LocationBubbleCard(
                payload: payload,
                isMe: true,
                textColor: Colors.white,
                senderName: 'Budi',
                onTap: () {},
                onStopLive: () {},
              ),
            ),
          ),
        );

        expect(find.text('TERHENTI'), findsOneWidget);
        expect(find.text('LIVE'), findsNothing);
        expect(find.text('Lokasi Live Terhenti'), findsOneWidget);
        expect(find.textContaining('Pembaruan terhenti'), findsOneWidget);
        expect(find.text('Berhenti Berbagi'), findsOneWidget);
      },
    );

    test(
      'cleanupOrphanedLiveSession menutup sesi yatim yang belum kedaluwarsa dan menghapus key prefs',
      () async {
        final futureExpMs = DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 20))
            .millisecondsSinceEpoch;
        final updatedMs = DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 6))
            .millisecondsSinceEpoch;

        SharedPreferences.setMockInitialValues({
          ChatActionsNotifier.persistedLiveSessionKey: jsonEncode({
            'roomId': 'room-1',
            'messageId': 'msg-orphan-1',
            'expiresAtMs': futureExpMs,
            'lastUpdatedAtMs': updatedMs,
            'latitude': -6.2,
            'longitude': 106.8,
          }),
        });

        final fakeRepo = _FakeChatRepository();
        final container = ProviderContainer(
          overrides: [chatRepositoryProvider.overrideWithValue(fakeRepo)],
        );
        addTearDown(container.dispose);

        final cleaned = await container
            .read(chatActionsProvider)
            .cleanupOrphanedLiveSession();

        expect(cleaned, isTrue);
        expect(fakeRepo.updatedMessageId, 'msg-orphan-1');
        expect(fakeRepo.updatedContent, isNotNull);
        final parsed = LocationPayload.tryParse(fakeRepo.updatedContent!);
        expect(parsed, isNotNull);
        expect(parsed!.isExpiredAt(DateTime.now().toUtc()), isTrue);

        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.containsKey(ChatActionsNotifier.persistedLiveSessionKey),
          isFalse,
        );
      },
    );

    test(
      'cleanupOrphanedLiveSession mengabaikan update server bila sesi yatim sudah kedaluwarsa',
      () async {
        final pastExpMs = DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 2))
            .millisecondsSinceEpoch;

        SharedPreferences.setMockInitialValues({
          ChatActionsNotifier.persistedLiveSessionKey: jsonEncode({
            'roomId': 'room-2',
            'messageId': 'msg-expired-2',
            'expiresAtMs': pastExpMs,
            'lastUpdatedAtMs': pastExpMs,
            'latitude': -6.2,
            'longitude': 106.8,
          }),
        });

        final fakeRepo = _FakeChatRepository();
        final container = ProviderContainer(
          overrides: [chatRepositoryProvider.overrideWithValue(fakeRepo)],
        );
        addTearDown(container.dispose);

        final cleaned = await container
            .read(chatActionsProvider)
            .cleanupOrphanedLiveSession();

        expect(cleaned, isFalse);
        expect(fakeRepo.updatedMessageId, isNull);

        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.containsKey(ChatActionsNotifier.persistedLiveSessionKey),
          isFalse,
        );
      },
    );
  });

  group('LK-06: Dialog konfirmasi penghentian Lokasi Live', () {
    testWidgets(
      'showStopLiveLocationDialog menampilkan keterangan titik terakhir dan opsi Berhenti Saja / Hentikan & Hapus',
      (tester) async {
        StopLiveLocationAction? firstChoice;
        StopLiveLocationAction? secondChoice;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () async {
                        firstChoice =
                            await MekaarDialog.showStopLiveLocationDialog(
                          context: context,
                        );
                      },
                      child: const Text('Stop 1'),
                    ),
                    ElevatedButton(
                      onPressed: () async {
                        secondChoice =
                            await MekaarDialog.showStopLiveLocationDialog(
                          context: context,
                        );
                      },
                      child: const Text('Stop 2'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Stop 1'));
        await tester.pumpAndSettle();

        expect(find.text('Hentikan Berbagi Lokasi Live?'), findsOneWidget);
        expect(find.textContaining('Titik terakhir tetap di riwayat'), findsOneWidget);
        await tester.tap(find.text('Berhenti Saja'));
        await tester.pumpAndSettle();
        expect(firstChoice, StopLiveLocationAction.stopOnly);

        await tester.tap(find.text('Stop 2'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Hentikan & Hapus'));
        await tester.pumpAndSettle();
        expect(secondChoice, StopLiveLocationAction.stopAndDelete);
      },
    );
  });

  group('LK-07: Copy persetujuan Nearby yang jujur', () {
    testWidgets(
      'showLocationPermissionRequiredDialog tidak mengklaim anonim dan menjelaskan visibilitas profil',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    MekaarDialog.showLocationPermissionRequiredDialog(
                      context: context,
                    );
                  },
                  child: const Text('Buka'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka'));
        await tester.pumpAndSettle();

        expect(find.textContaining('anonim'), findsNothing);
        expect(
          find.textContaining('Posisi persis tidak dibagikan'),
          findsOneWidget,
        );
      },
    );
  });

  group('LK-09: Paritas izin lokasi iOS Info.plist', () {
    test(
      'Info.plist hanya mendeklarasikan NSLocationWhenInUseUsageDescription tanpa AlwaysAndWhenInUse',
      () {
        final plist = File('ios/Runner/Info.plist').readAsStringSync();
        expect(plist, contains('NSLocationWhenInUseUsageDescription'));
        expect(
          plist,
          isNot(contains('NSLocationAlwaysAndWhenInUseUsageDescription')),
        );
      },
    );
  });
}
