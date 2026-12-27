import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('EF-01 & EF-02: login-with-username hardening', () {
    test(
      'suspensi diperiksa SETELAH signInWithPassword dan username ilike diloloskan',
      () {
        final ts = File(
          'supabase/functions/login-with-username/index.ts',
        ).readAsStringSync();

        final signInIdx = ts.indexOf('authClient.auth.signInWithPassword(');
        final suspendedIdx = ts.indexOf('if (profile.is_suspended)');
        expect(signInIdx, greaterThan(0));
        expect(suspendedIdx, greaterThan(signInIdx));

        expect(ts, contains('function escapeIlikePattern('));
        expect(
          ts,
          contains('.ilike("username", escapeIlikePattern(username))'),
        );
        expect(ts, contains('status: 429'));
        expect(ts, contains('checkLoginRateLimit('));
      },
    );
  });

  group('KG-03 & KG-07: penegakan enkripsi grup v1 & fix fallback createGroupRoom', () {
    test(
      'migrasi 141 menolak pesan plaintext non-sistem di grup v1 & mencabut EXECUTE publik',
      () {
        final sql = File(
          'supabase/migrations/141_enforce_group_v1_encryption.sql',
        ).readAsStringSync();

        expect(
          sql,
          contains('CREATE OR REPLACE FUNCTION public.enforce_group_v1_encryption()'),
        );
        expect(sql, contains("COALESCE(NEW.msg_type, 'text') <> 'system'"));
        expect(sql, contains("cr.room_type = 'group'"));
        expect(sql, contains('COALESCE(cr.encryption_version, 0) >= 1'));
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.enforce_group_v1_encryption() FROM PUBLIC, anon, authenticated',
          ),
        );
        expect(sql, contains('BEFORE INSERT ON public.messages'));
      },
    );

    testWidgets(
      'ChatBubble menampilkan penanda Tidak terenkripsi hanya ketika showUnencryptedWarning true',
      (tester) async {
        final msg = Message(
          id: 'm-1',
          roomId: 'room-1',
          senderId: 'user-2',
          content: 'Pesan polos',
          type: MessageType.text,
          isEncrypted: false,
          createdAt: DateTime.utc(2026, 12, 10, 4, 0),
          updatedAt: DateTime.utc(2026, 12, 10, 4, 0),
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: msg,
                  isMe: false,
                  senderName: 'Budi',
                  showUnencryptedWarning: true,
                ),
              ),
            ),
          ),
        );

        expect(find.text('Tidak terenkripsi'), findsOneWidget);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: msg,
                  isMe: false,
                  senderName: 'Budi',
                  showUnencryptedWarning: false,
                ),
              ),
            ),
          ),
        );

        expect(find.text('Tidak terenkripsi'), findsNothing);
      },
    );

    test(
      'KG-07: fallback insert chat_rooms pada createGroupRoom menyertakan encryption_version: 1',
      () {
        final dart = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();

        final createIdx = dart.indexOf('Future<String> createGroupRoom(');
        expect(createIdx, greaterThan(0));
        final nextIdx = dart.indexOf('\n  Future<', createIdx + 30);
        final block = dart.substring(
          createIdx,
          nextIdx > createIdx ? nextIdx : dart.length,
        );

        // Pasca migrasi 192, fallback insert langsung ke chat_rooms dipensiunkan.
        expect(block, isNot(contains(".from('chat_rooms').insert(")));
        expect(block, contains('.rpc('));
        expect(block, contains("'create_group_room'"));
      },
    );
  });

  group('EF-04, EF-05, & EF-06: minimasi FCM trip, hardening sign-logs, & error generik', () {
    test(
      'EF-04 & EF-06: send-push-notification tidak mengirim destinationLabel atau String(err)',
      () {
        final ts = File(
          'supabase/functions/send-push-notification/index.ts',
        ).readAsStringSync();
        final pushDart = File(
          'lib/data/services/push_notification_service.dart',
        ).readAsStringSync();

        final tripStart = ts.indexOf('if (payload.table === "user_trips"');
        expect(tripStart, greaterThan(0));
        final nextHandler = ts.indexOf('if (payload.table === "device_commands"', tripStart);
        expect(nextHandler, greaterThan(tripStart));
        final tripBlock = ts.substring(tripStart, nextHandler);
        expect(tripBlock, isNot(contains('destinationLabel')));

        final tail = ts.substring(ts.lastIndexOf('} catch (err)'));
        expect(tail, contains('"Internal server error"'));
        expect(tail, isNot(contains('String(err)')));

        final handleTripStart = pushDart.indexOf('static Future<void> _handleTripPush(');
        expect(handleTripStart, greaterThan(0));
        final handleTripEnd = pushDart.indexOf('static Future<void> _handleIncomingSosPush(', handleTripStart);
        final handleTripBlock = pushDart.substring(handleTripStart, handleTripEnd);
        expect(handleTripBlock, isNot(contains("data['destinationLabel']")));
        expect(handleTripBlock, isNot(contains("data['destination_label']")));
      },
    );

    test(
      'EF-05: sign-logs membatasi POST, .limit(5000), RFC 4180 CSV, rate limit, & error generik',
      () {
        final ts = File(
          'supabase/functions/sign-logs/index.ts',
        ).readAsStringSync();

        expect(ts, contains('req.method !== "POST"'));
        expect(ts, contains('status: 405'));
        expect(ts, contains('.limit(MAX_EXPORT_ROWS)'));
        expect(ts, contains('MAX_EXPORT_ROWS = 5000'));
        expect(ts, contains('function escapeCsvCell('));
        expect(ts, contains('status: 429'));
        expect(ts, isNot(contains('error.message')));
        expect(ts, isNot(contains('error: String(err)')));

        final codeAfterHeader = ts.substring(ts.indexOf('Deno.serve('));
        expect(
          codeAfterHeader.substring(codeAfterHeader.indexOf('if (!privHex)')),
          isNot(contains('error:\n            "Server belum dikonfigurasi')),
        );
      },
    );

    test(
      'seluruh supabase/functions/*/index.ts tidak diawali komentar # non-shebang',
      () {
        final functionsDir = Directory('supabase/functions');
        expect(functionsDir.existsSync(), isTrue);

        final indexFiles = functionsDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.uri.pathSegments.last == 'index.ts')
            .toList();
        expect(indexFiles, isNotEmpty);

        for (final file in indexFiles) {
          final content = file.readAsStringSync();
          expect(
            RegExp(r'^#(?!\!)', multiLine: true).hasMatch(content),
            isFalse,
            reason:
                '${file.path} tidak boleh memakai komentar # (harus // atau /* */)',
          );
        }
      },
    );
  });
}
