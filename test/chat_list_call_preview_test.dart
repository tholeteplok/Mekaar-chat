import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/utils/call_history_presenter.dart';
import 'package:mekaar_chat/core/widgets/bubbles/read_receipt_icon.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_draft_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/features/chat/providers/chat_draft_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_list_tile.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';

class _TestChatDraftsNotifier extends ChatDraftsNotifier {
  _TestChatDraftsNotifier(Map<String, ChatDraft> initial)
      : super(LocalMessageDatabase.instance) {
    state = initial;
  }
}

CallModel _makeCall({
  String id = 'call-1',
  String roomId = 'room-1',
  String callerId = 'user-a',
  String receiverId = 'user-b',
  String callType = 'voice',
  String status = 'ended',
  int durationSeconds = 0,
  String createdAtIso = '2026-12-15T10:00:00Z',
}) {
  final ts = DateTime.parse(createdAtIso);
  return CallModel(
    id: id,
    roomId: roomId,
    callerId: callerId,
    receiverId: receiverId,
    callType: callType,
    status: status,
    durationSeconds: durationSeconds,
    createdAt: ts,
    updatedAt: ts,
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('CallHistoryPresenter.formatChatListPreview', () {
    test('memformat panggilan suara & video terhubung dengan durasi', () {
      final voice = _makeCall(
        callType: 'voice',
        status: 'ended',
        durationSeconds: 165,
      );
      final video = _makeCall(
        callType: 'video',
        status: 'ended',
        durationSeconds: 75,
      );

      expect(
        CallHistoryPresenter.formatChatListPreview(voice, isOutgoing: true),
        'Panggilan suara • 02:45',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(video, isOutgoing: false),
        'Panggilan video • 01:15',
      );
    });

    test('memformat panggilan tak terjawab, ditolak, dan status keluar lain', () {
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'voice', status: 'missed'),
          isOutgoing: false,
        ),
        'Panggilan suara tak terjawab',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'video', status: 'missed'),
          isOutgoing: false,
        ),
        'Panggilan video tak terjawab',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'voice', status: 'declined'),
          isOutgoing: true,
        ),
        'Panggilan suara • Ditolak',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'video', status: 'ended', durationSeconds: 0),
          isOutgoing: true,
        ),
        'Panggilan video • Tidak dijawab',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'voice', status: 'busy'),
          isOutgoing: true,
        ),
        'Panggilan suara • Sibuk',
      );
      expect(
        CallHistoryPresenter.formatChatListPreview(
          _makeCall(callType: 'voice', status: 'failed'),
          isOutgoing: true,
        ),
        'Panggilan suara • Gagal',
      );
    });
  });

  group('ChatRepository.applyLatestCallsToRooms', () {
    test('panggilan lebih baru mengganti preview, hapus senderId, & naikkan posisi room', () {
      final rooms = <Map<String, dynamic>>[
        {
          'id': 'room-2',
          'name': 'Budi',
          'isGroup': false,
          'lastMessage': 'Pesan lebih baru',
          'timestamp': DateTime.parse('2026-12-15T09:30:00Z'),
          'lastMessageSenderId': 'user-a',
        },
        {
          'id': 'room-1',
          'name': 'Mika',
          'isGroup': false,
          'lastMessage': 'Halo lama',
          'timestamp': DateTime.parse('2026-12-15T09:00:00Z'),
          'lastMessageSenderId': 'user-a',
        },
      ];

      final latestCalls = {
        'room-1': _makeCall(
          id: 'call-99',
          roomId: 'room-1',
          callerId: 'user-b',
          receiverId: 'user-a',
          callType: 'video',
          status: 'missed',
          createdAtIso: '2026-12-15T10:00:00Z',
        ),
      };

      ChatRepository.applyLatestCallsToRooms(
        rooms: rooms,
        latestCallsByRoom: latestCalls,
        currentUserId: 'user-a',
      );

      expect(rooms.first['id'], 'room-1');
      expect(rooms.first['lastMessage'], 'Panggilan video tak terjawab');
      expect(rooms.first['lastMessageIsCall'], isTrue);
      expect(rooms.first['lastMessageCallDirection'], 'missed');
      expect(rooms.first['lastMessageCallIsVideo'], isTrue);
      expect(rooms.first['lastMessageSenderId'], isNull);
    });

    test('pesan lebih baru tetap dipertahankan, room kosong terisi, grup & hidden diabaikan', () {
      final rooms = <Map<String, dynamic>>[
        {
          'id': 'room-msg-newer',
          'name': 'Ani',
          'isGroup': false,
          'lastMessage': 'Sudah kubalas ya',
          'timestamp': DateTime.parse('2026-12-15T11:00:00Z'),
          'lastMessageSenderId': 'user-a',
        },
        {
          'id': 'room-empty',
          'name': 'Citra',
          'isGroup': false,
          'lastMessage': 'Mulai percakapan...',
          'timestamp': null,
        },
        {
          'id': 'room-group',
          'name': 'Tim',
          'isGroup': true,
          'lastMessage': 'Rapat jam 4',
          'timestamp': DateTime.parse('2026-12-15T08:00:00Z'),
        },
        {
          'id': 'room-hidden',
          'name': 'Dedi',
          'isGroup': false,
          'lastMessage': 'Pesan lama',
          'timestamp': DateTime.parse('2026-12-15T07:00:00Z'),
        },
      ];

      final latestCalls = {
        'room-msg-newer': _makeCall(
          id: 'c1',
          roomId: 'room-msg-newer',
          createdAtIso: '2026-12-15T10:00:00Z',
          durationSeconds: 30,
        ),
        'room-empty': _makeCall(
          id: 'c2',
          roomId: 'room-empty',
          callerId: 'user-a',
          receiverId: 'user-c',
          callType: 'voice',
          status: 'ended',
          durationSeconds: 45,
          createdAtIso: '2026-12-15T10:30:00Z',
        ),
        'room-group': _makeCall(
          id: 'c3',
          roomId: 'room-group',
          createdAtIso: '2026-12-15T12:00:00Z',
        ),
        'room-hidden': _makeCall(
          id: 'c4',
          roomId: 'room-hidden',
          createdAtIso: '2026-12-15T12:00:00Z',
        ),
      };

      ChatRepository.applyLatestCallsToRooms(
        rooms: rooms,
        latestCallsByRoom: latestCalls,
        currentUserId: 'user-a',
        hiddenCallIdsByRoom: {
          'room-hidden': {'c4'},
        },
      );

      final msgNewer = rooms.firstWhere((r) => r['id'] == 'room-msg-newer');
      expect(msgNewer['lastMessage'], 'Sudah kubalas ya');
      expect(msgNewer['lastMessageIsCall'], isNot(true));

      final emptyRoom = rooms.firstWhere((r) => r['id'] == 'room-empty');
      expect(emptyRoom['lastMessage'], 'Panggilan suara • 00:45');
      expect(emptyRoom['lastMessageIsCall'], isTrue);

      final groupRoom = rooms.firstWhere((r) => r['id'] == 'room-group');
      expect(groupRoom['lastMessage'], 'Rapat jam 4');
      expect(groupRoom['lastMessageIsCall'], isNot(true));

      final hiddenRoom = rooms.firstWhere((r) => r['id'] == 'room-hidden');
      expect(hiddenRoom['lastMessage'], 'Pesan lama');
      expect(hiddenRoom['lastMessageIsCall'], isNot(true));
    });
  });

  group('ChatListTile preview panggilan', () {
    Future<Widget> buildTile({
      required Map<String, dynamic> room,
      bool isStealth = false,
      Map<String, ChatDraft> drafts = const {},
    }) async {
      SharedPreferences.setMockInitialValues({
        StealthChatPreviewNotifier.key: isStealth,
      });
      final prefs = await SharedPreferences.getInstance();
      return ProviderScope(
        overrides: [
          stealthChatPreviewProvider.overrideWith(
            (ref) => StealthChatPreviewNotifier(prefs),
          ),
          chatDraftsProvider.overrideWith(
            (ref) => _TestChatDraftsNotifier(drafts),
          ),
        ],
        child: MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: ChatListTile(
              room: room,
              onTap: () {},
            ),
          ),
        ),
      );
    }

    testWidgets('menampilkan ikon Solar arah panggilan & tanpa ReadReceiptIcon', (
      tester,
    ) async {
      await tester.pumpWidget(
        await buildTile(
          room: {
            'id': 'r1',
            'name': 'Mika',
            'avatar': 'M',
            'isGroup': false,
            'unreadCount': 1,
            'timestamp': DateTime.parse('2026-12-15T10:00:00Z'),
            'lastMessage': 'Panggilan video tak terjawab',
            'lastMessageIsCall': true,
            'lastMessageCallDirection': 'missed',
            'lastMessageCallIsVideo': true,
            'lastMessageSenderId': 'other',
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Panggilan video tak terjawab'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_list_call_svg_missed')), findsOneWidget);
      expect(find.byType(ReadReceiptIcon), findsNothing);
    });

    testWidgets('menyembunyikan ikon & teks panggilan saat stealth aktif', (
      tester,
    ) async {
      await tester.pumpWidget(
        await buildTile(
          isStealth: true,
          room: {
            'id': 'r1',
            'name': 'Mika',
            'avatar': 'M',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': DateTime.parse('2026-12-15T10:00:00Z'),
            'lastMessage': 'Panggilan suara • 02:45',
            'lastMessageIsCall': true,
            'lastMessageCallDirection': 'outgoing',
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('••••••••'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_list_call_svg_outgoing')), findsNothing);
    });

    testWidgets('draf tetap mengalahkan preview panggilan', (tester) async {
      await tester.pumpWidget(
        await buildTile(
          drafts: {
            'r1': ChatDraft(
              roomId: 'r1',
              content: 'Nanti ku telepon balik',
              updatedAt: DateTime.parse('2026-12-15T10:05:00Z'),
            ),
          },
          room: {
            'id': 'r1',
            'name': 'Mika',
            'avatar': 'M',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': DateTime.parse('2026-12-15T10:00:00Z'),
            'lastMessage': 'Panggilan suara tak terjawab',
            'lastMessageIsCall': true,
            'lastMessageCallDirection': 'missed',
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chat_list_call_svg_missed')), findsNothing);
      expect(find.textContaining('Nanti ku telepon balik'), findsOneWidget);
    });
  });
}
