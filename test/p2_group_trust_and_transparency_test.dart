import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('KG-02: pemicu deteksi shrink keanggotaan grup v1 di kirim & realtime', () {
    test(
      'chat_repository memiliki _checkGroupShrinkIfDue dan memanggilnya di jalur kirim & realtime',
      () {
        final dart = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();

        expect(dart, contains('Future<void> _checkGroupShrinkIfDue('));
        expect(
          dart,
          contains('unawaited(_checkGroupShrinkIfDue(roomId, userId));'),
        );
        expect(
          dart,
          contains('await _checkGroupShrinkIfDue(roomId, userId);'),
        );
      },
    );
  });

  group('KG-04: label jujur grup versi 0 (tanpa klaim Enkripsi Server Aktif)', () {
    testWidgets(
      'E2eeSecurityChip menampilkan label Belum E2EE',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  E2eeSecurityChip(
                    status: E2eeRoomStatus.groupServerEncrypted,
                  ),
                ],
              ),
            ),
          ),
        );

        expect(find.textContaining('Enkripsi Server Aktif'), findsNothing);
        expect(find.text('Belum E2EE (Standar)'), findsOneWidget);
      },
    );

    test(
      'group_details_screen menjelaskan bahwa pesan dan media v0 dapat terbaca server',
      () {
        final dart = File(
          'lib/features/chat/screens/group_details_screen.dart',
        ).readAsStringSync();

        expect(dart, isNot(contains('Enkripsi Transport (Standar)')));
        expect(dart, contains('Belum E2EE (Enkripsi Transport)'));
        expect(
          dart,
          contains('pesan dan media dapat terbaca oleh server.'),
        );
      },
    );
  });

  group('KG-05: permukaan perubahan kunci identitas anggota di UI grup', () {
    test(
      'chat_screen & group_details_screen mengevaluasi trust kunci anggota grup dan menampilkannya',
      () {
        final chatScreen = File(
          'lib/features/chat/screens/chat_screen.dart',
        ).readAsStringSync();
        final groupDetails = File(
          'lib/features/chat/screens/group_details_screen.dart',
        ).readAsStringSync();

        expect(chatScreen, contains('_checkGroupMembersKeyTrust('));
        expect(chatScreen, contains('_dismissGroupKeyChangedBanner'));
        expect(
          chatScreen,
          contains("ValueKey('group_e2ee_key_changed_banner')"),
        );

        expect(groupDetails, contains('_checkAllMembersKeyTrust('));
        expect(groupDetails, contains('Kunci berubah • Ketuk untuk verifikasi'));
        expect(groupDetails, contains("'Verifikasi Kunci Keamanan'"));
      },
    );
  });

  group('KG-06: transparansi pemulihan PIN & fallback pesan pending lama', () {
    testWidgets(
      'ChatBubble membedakan pending kunci baru vs lama (>5 menit)',
      (tester) async {
        final nowUtc = DateTime.now().toUtc();
        final recentPending = Message(
          id: 'm-recent',
          roomId: 'room-1',
          senderId: 'user-2',
          content: '[mekaar_group_pending_key]',
          type: MessageType.text,
          isEncrypted: true,
          createdAt: nowUtc.subtract(const Duration(minutes: 1)),
          updatedAt: nowUtc.subtract(const Duration(minutes: 1)),
        );
        final stalePending = Message(
          id: 'm-stale',
          roomId: 'room-1',
          senderId: 'user-2',
          content: '[mekaar_group_pending_key]',
          type: MessageType.text,
          isEncrypted: true,
          createdAt: nowUtc.subtract(const Duration(minutes: 10)),
          updatedAt: nowUtc.subtract(const Duration(minutes: 10)),
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    ChatBubble(
                      message: recentPending,
                      isMe: false,
                      senderName: 'Budi',
                    ),
                    ChatBubble(
                      message: stalePending,
                      isMe: false,
                      senderName: 'Budi',
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        expect(
          find.text('Pesan terenkripsi sedang memulihkan kunci...'),
          findsOneWidget,
        );
        expect(
          find.text(
            'Pesan terenkripsi lama tidak dapat didekripsi di perangkat ini',
          ),
          findsOneWidget,
        );
      },
    );

    test(
      'chat_e2ee_restore_sheet menjelaskan riwayat grup lama tidak dapat didekripsi ulang',
      () {
        final dart = File(
          'lib/features/chat/widgets/chat_e2ee_restore_sheet.dart',
        ).readAsStringSync();

        expect(
          dart,
          contains(
            'Riwayat pesan grup lama di server tidak dapat didekripsi ulang.',
          ),
        );
      },
    );
  });
}
