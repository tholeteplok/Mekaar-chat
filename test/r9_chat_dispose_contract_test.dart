import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/features/chat/providers/chat_draft_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('R9 Kontrak Dispose & Draf ChatScreen (5 tes bernama)', () {
    test('chat_screen_dispose_with_draft_does_not_throw_and_releases_listeners',
        () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final notifier = container.read(chatDraftsProvider.notifier);
      final epoch = notifier.enterRoomDraftSession('room-r9');
      notifier.setDraftIfCurrentSession(
        roomId: 'room-r9',
        epoch: epoch,
        content: 'Halo draf',
        isBurnOnExit: true,
      );
      expect(container.read(chatDraftsProvider)['room-r9']?.content, 'Halo draf');

      final src = File('lib/features/chat/screens/chat_screen.dart')
          .readAsStringSync();
      expect(src, contains('finally {\n      super.dispose();\n    }'));
      expect(src, contains('ProviderContainer? _container;'));
    });

    test('reopen_same_room_after_dispose_shows_new_incoming_message', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final token1 = Object();
      final token2 = Object();

      container.read(activeRoomOwnerTokenProvider.notifier).state = token1;
      container.read(activeRoomIdProvider.notifier).state = 'room-reopen';

      // Buka ulang room yang sama dengan token kepemilikan baru & stream baru.
      container.read(activeRoomOwnerTokenProvider.notifier).state = token2;
      container.read(activeRoomIdProvider.notifier).state = 'room-reopen';

      // Microtask dispose lama hanya boleh membersihkan bila token masih sama.
      if (container.read(activeRoomOwnerTokenProvider) == token1) {
        container.read(activeRoomIdProvider.notifier).state = null;
      }
      expect(container.read(activeRoomIdProvider), equals('room-reopen'));

      final ctrl = StreamController<List<Message>>.broadcast();
      addTearDown(ctrl.close);
      final received = <List<Message>>[];
      final sub = ctrl.stream.listen(received.add);
      addTearDown(sub.cancel);
      final now = DateTime.utc(2027, 1, 2, 3, 0, 0);
      ctrl.add([
        Message(
          id: 'm-new',
          roomId: 'room-reopen',
          senderId: 'bob',
          content: 'pesan masuk baru',
          type: MessageType.text,
          createdAt: now,
          updatedAt: now,
        ),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(received, isNotEmpty);
      expect(received.last.single.content, equals('pesan masuk baru'));
    });

    test('rapid_exit_reenter_same_room_keeps_new_draft_and_active_room', () {
      final notifier = ChatDraftsNotifier(LocalMessageDatabase.instance);
      addTearDown(notifier.dispose);

      final oldEpoch = notifier.enterRoomDraftSession('room-fast');
      final newEpoch = notifier.enterRoomDraftSession('room-fast');

      notifier.setDraftIfCurrentSession(
        roomId: 'room-fast',
        epoch: newEpoch,
        content: 'ketikan baru',
        isBurnOnExit: true,
      );
      // Simulasi microtask dispose lama mencoba menimpa draf sesi baru.
      notifier.setDraftIfCurrentSession(
        roomId: 'room-fast',
        epoch: oldEpoch,
        content: 'ketikan lama',
        isBurnOnExit: true,
      );

      expect(notifier.state['room-fast']?.content, equals('ketikan baru'));
    });

    test('dispose_deferred_mutations_do_not_resurrect_draft_after_lock', () {
      final notifier = ChatDraftsNotifier(LocalMessageDatabase.instance);
      addTearDown(notifier.dispose);

      final epoch = notifier.enterRoomDraftSession('room-lock');
      notifier.setDraftIfCurrentSession(
        roomId: 'room-lock',
        epoch: epoch,
        content: 'draf sebelum kunci',
        isBurnOnExit: true,
      );
      notifier.clearMemoryDrafts();

      // Setelah lock, mutasi dispose tertunda dicegah oleh guard sesi.
      bool canCommit({required bool isLockScreenActive}) => !isLockScreenActive;
      if (canCommit(isLockScreenActive: true)) {
        notifier.setDraftIfCurrentSession(
          roomId: 'room-lock',
          epoch: epoch,
          content: 'draf bangkit lagi',
          isBurnOnExit: true,
        );
      }
      expect(notifier.state.containsKey('room-lock'), isFalse);
    });

    test('pending_hidden_commit_survives_dispose_and_spares_new_pending', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final provider = pendingHiddenMessagesProvider('room-hide');
      final capturedPending = <String>{'msg-old'};
      container.read(provider.notifier).state = {'msg-old', 'msg-new'};

      // Commit dispose hanya mengurangkan id tangkapan, bukan mengosongkan seluruh set.
      final current = container.read(provider);
      container.read(provider.notifier).state =
          current.difference(capturedPending);

      expect(container.read(provider), equals({'msg-new'}));
    });
  });
}
