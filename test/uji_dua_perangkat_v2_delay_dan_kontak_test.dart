import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart'
    hide AuthState;
import 'package:mekaar_chat/features/chat/providers/app_realtime_listener.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeV2Service extends Fake implements ProtocolV2Service {
  int decryptCalls = 0;
  int ackCalls = 0;
  Completer<bool>? rotateCompleter;
  int rotateCalls = 0;

  @override
  Future<List<int>> decryptDirectEnvelope({
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
    required String expectedRoomId,
    required String expectedSenderId,
    String? peerBundleJson,
  }) async {
    decryptCalls++;
    await Future<void>.delayed(const Duration(milliseconds: 25));
    return utf8.encode('halo-$messageId');
  }

  @override
  Future<bool> ackMessagePersisted({
    required String messageId,
    required String peerUserId,
    required String roomId,
  }) async {
    ackCalls++;
    return true;
  }

  @override
  Future<bool> rotateFallbackPrekeyIfNeeded({
    String? deviceId,
    int? deviceEpoch,
  }) async {
    rotateCalls++;
    final c = rotateCompleter;
    if (c != null) {
      return c.future;
    }
    return false;
  }
}

class _FakeGoTrueClient extends Fake implements GoTrueClient {
  @override
  Stream<AuthState> get onAuthStateChange => const Stream<AuthState>.empty();
}

class _FakeSupabaseClient extends Fake implements SupabaseClient {
  final _auth = _FakeGoTrueClient();

  @override
  GoTrueClient get auth => _auth;
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  _FakeSupabaseService(this._userId);

  final String? _userId;
  final _client = _FakeSupabaseClient();

  @override
  String? get currentUserId => _userId;

  @override
  SupabaseClient get client => _client;
}

class _FakePrivateContactRepo extends Fake implements PrivateContactRepository {
  bool harvested = true;
  final Set<String> hidden = <String>{};
  final Map<String, int> slots = <String, int>{};

  @override
  Future<bool> isVaultedHarvested(String userId) async => harvested;

  @override
  Future<Set<String>> getHiddenContactUserIds() async => hidden;

  @override
  Future<Map<String, int>> getContactVaultSlots() async => slots;

  @override
  Future<Set<String>> harvestCloudVaultFlags({
    required String userId,
    required List<({String contactUserId, bool isVaulted, int vaultSlot})>
        cloudEntries,
  }) async {
    harvested = true;
    return const <String>{};
  }
}

class _FakeContactRepo extends Fake implements ContactRepository {
  _FakeContactRepo(this._privateRepo);

  final _FakePrivateContactRepo _privateRepo;
  List<ContactItem> contacts = <ContactItem>[];
  Object? errorOnFetch;
  int getContactsCalls = 0;

  @override
  String? get currentUserId => 'user-a';

  @override
  PrivateContactRepository get privateContactRepo => _privateRepo;

  @override
  Future<List<ContactItem>> getContacts() async {
    getContactsCalls++;
    if (errorOnFetch != null) throw errorOnFetch!;
    return List<ContactItem>.from(contacts);
  }
}

class _CountingContactsNotifier extends ContactsNotifier {
  _CountingContactsNotifier(super.repo, super.ref);

  int refreshCalls = 0;

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {
    refreshCalls++;
    await super.refreshContacts(forceLoading: forceLoading);
  }
}

class _CountingChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _CountingChatRoomsNotifier() : super(const AsyncValue.data([]));

  int refreshCalls = 0;

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {
    refreshCalls++;
  }

  @override
  Future<void> reloadFromLocalCache({bool syncRemoteInBackground = true}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('uji_dua_perangkat_v2_delay_dan_kontak', () {
    test(
      'race dekripsi ganda v2 hanya mendekripsi Rust 1x dan rotasi fallback tidak menahan lock peer',
      () async {
        final fakeV2 = _FakeV2Service()..rotateCompleter = Completer<bool>();
        final coordinator = ProtocolV2DecryptionCoordinator(service: fakeV2);
        final cache = <String, List<int>>{};

        Future<List<int>> runFor(String msgId) =>
            coordinator.decryptAndPersistDirect(
              messageId: msgId,
              peerUserId: 'peer-1',
              peerX25519: List<int>.filled(32, 1),
              peerEd25519: List<int>.filled(32, 2),
              envelopeJson: '{}',
              expectedRoomId: 'room-1',
              expectedSenderId: 'peer-1',
              tryLoadCachedPlaintext: () async => cache[msgId],
              persistLocal: (bytes) async {
                cache[msgId] = bytes;
              },
            );

        // Simulasi MessageNotificationListener & streamMessages bersamaan untuk msg-1
        final results = await Future.wait([
          runFor('msg-1'),
          runFor('msg-1'),
        ]);

        expect(utf8.decode(results[0]), 'halo-msg-1');
        expect(utf8.decode(results[1]), 'halo-msg-1');
        expect(fakeV2.decryptCalls, 1);
        expect(fakeV2.ackCalls, 1);
        expect(fakeV2.rotateCalls, 1);

        // msg-2 harus langsung bisa didekripsi meskipun rotasi fallback msg-1 belum selesai
        final second = await runFor('msg-2').timeout(
          const Duration(milliseconds: 500),
        );
        expect(utf8.decode(second), 'halo-msg-2');
        expect(fakeV2.decryptCalls, 2);
        fakeV2.rotateCompleter!.complete(true);
      },
    );

    test(
      'matriks ruang terbuka, tertutup, dan latar + ingestIncomingMessage ke pool aktif',
      () async {
        final repo = ChatRepository(_FakeSupabaseService('user-a'));
        final msg = Message(
          id: 'm-live-1',
          roomId: 'room-open',
          senderId: 'user-b',
          content: 'Halo realtime v2',
          type: MessageType.text,
          createdAt: DateTime.parse('2026-12-22T12:00:00Z'),
          updatedAt: DateTime.parse('2026-12-22T12:00:00Z'),
          isEncrypted: true,
          encryptionVersion: 2,
        );

        // Ruang terbuka: tidak perlu notifikasi banner, langsung masuk cache RAM
        expect(
          MessageNotificationListener.shouldNotify(
            currentUserId: 'user-a',
            senderId: 'user-b',
            roomId: 'room-open',
            activeRoomId: 'room-open',
            isDeleted: false,
          ),
          isFalse,
        );
        repo.ingestIncomingMessage(msg);
        expect(repo.decryptedContentCache['m-live-1'], 'Halo realtime v2');

        // Ruang tertutup / aplikasi latar (activeRoomId null atau berbeda): notifikasi aktif
        expect(
          MessageNotificationListener.shouldNotify(
            currentUserId: 'user-a',
            senderId: 'user-b',
            roomId: 'room-closed',
            activeRoomId: 'room-open',
            isDeleted: false,
          ),
          isTrue,
        );
        expect(
          MessageNotificationListener.shouldNotify(
            currentUserId: 'user-a',
            senderId: 'user-b',
            roomId: 'room-open',
            activeRoomId: null,
            isDeleted: false,
          ),
          isTrue,
        );
      },
    );

    test(
      'matriks kontak lama (sudah ngobrol), kontak baru disetujui, sesi PIN utama & kedua',
      () async {
        final privateRepo = _FakePrivateContactRepo();
        final fakeRepo = _FakeContactRepo(privateRepo);
        final chattedContact = ContactItem(
          id: 'c-old',
          contactUserId: 'peer-old',
          username: 'budi_lama',
          createdAt: DateTime.parse('2026-12-01T10:00:00Z'),
        );
        final vaultContact = ContactItem(
          id: 'c-vault',
          contactUserId: 'peer-vault',
          username: 'rahasia',
          isVaulted: true,
          vaultSlot: 1,
          createdAt: DateTime.parse('2026-12-02T10:00:00Z'),
        );
        final approvedNewContact = ContactItem(
          id: 'c-new',
          contactUserId: 'peer-new',
          username: 'ani_baru',
          createdAt: DateTime.parse('2026-12-22T12:05:00Z'),
        );

        fakeRepo.contacts = [chattedContact, vaultContact];

        // Sesi PIN utama: semua kontak termasuk yang sudah ngobrol & baru disetujui terlihat
        const primaryGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {'peer-vault'},
          vaultedRoomIds: {},
        );
        expect(
          primaryGate
              .filterContacts([chattedContact, vaultContact, approvedNewContact])
              .map((c) => c.contactUserId),
          containsAll(['peer-old', 'peer-vault', 'peer-new']),
        );

        // Sesi PIN kedua (Guest): kontak biasa (lama & baru) tetap tampil, hanya vault tersembunyi
        const secondaryGate = SessionVisibilityGate(
          isGuest: true,
          isDuress: false,
          vaultedUserIds: {'peer-vault'},
          vaultedRoomIds: {},
        );
        final guestVisible = secondaryGate
            .filterContacts([chattedContact, vaultContact, approvedNewContact])
            .map((c) => c.contactUserId)
            .toList();
        expect(guestVisible, containsAll(['peer-old', 'peer-new']));
        expect(guestVisible, isNot(contains('peer-vault')));

        // Error jaringan sementara TIDAK mengosongkan state kontak lama menjadi []
        final roomsNotifier = _CountingChatRoomsNotifier();
        final container = ProviderContainer(
          overrides: [
            contactRepositoryProvider.overrideWithValue(fakeRepo),
            chatRoomsProvider.overrideWith((ref) => roomsNotifier),
          ],
        );
        addTearDown(container.dispose);

        final notifier = container.read(userContactsProvider.notifier);
        await notifier.refreshContacts(forceLoading: true);
        expect(container.read(userContactsProvider).value!.length, 2);

        fakeRepo.errorOnFetch = StateError('temporary network error');
        await notifier.refreshContacts(forceLoading: false);
        expect(container.read(userContactsProvider).value!.length, 2);

        // Kontak baru disetujui muncul setelah refresh tanpa kehilangan kontak lama
        fakeRepo.errorOnFetch = null;
        fakeRepo.contacts = [chattedContact, vaultContact, approvedNewContact];
        await notifier.refreshContacts(forceLoading: false);
        expect(
          container
              .read(userContactsProvider)
              .value!
              .map((c) => c.contactUserId),
          containsAll(['peer-old', 'peer-vault', 'peer-new']),
        );
      },
    );

    test(
      'interleaving persetujuan kontak saat daftar kontak terbuka me-refresh pengirim & penerima',
      () async {
        final privateRepo = _FakePrivateContactRepo();
        final fakeRepo = _FakeContactRepo(privateRepo);
        final roomsNotifier = _CountingChatRoomsNotifier();
        late _CountingContactsNotifier contactsNotifier;

        final container = ProviderContainer(
          overrides: [
            supabaseServiceProvider.overrideWithValue(
              _FakeSupabaseService('user-a'),
            ),
            contactRepositoryProvider.overrideWithValue(fakeRepo),
            userContactsProvider.overrideWith((ref) {
              contactsNotifier = _CountingContactsNotifier(fakeRepo, ref);
              return contactsNotifier;
            }),
            chatRoomsProvider.overrideWith((ref) => roomsNotifier),
          ],
        );
        addTearDown(container.dispose);

        container.read(userContactsProvider);
        await Future<void>.delayed(Duration.zero);
        final beforeContacts = contactsNotifier.refreshCalls;
        final beforeRooms = roomsNotifier.refreshCalls;

        final listener = AppRealtimeListener(container.read(Provider((ref) => ref)));
        addTearDown(listener.dispose);

        // Event realtime chat_requests accepted (user-a sebagai pengirim)
        listener.handleChatRequestUpdate(
          PostgresChangePayload(
            eventType: PostgresChangeEvent.update,
            schema: 'public',
            table: 'chat_requests',
            commitTimestamp: DateTime.parse('2026-12-22T12:10:00Z'),
            errors: null,
            oldRecord: const {'status': 'pending'},
            newRecord: const {
              'status': 'accepted',
              'sender_id': 'user-a',
              'receiver_id': 'user-b',
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(contactsNotifier.refreshCalls, greaterThan(beforeContacts));
        expect(roomsNotifier.refreshCalls, greaterThan(beforeRooms));

        // Event realtime user_contacts INSERT untuk user-a
        final midContacts = contactsNotifier.refreshCalls;
        final midRooms = roomsNotifier.refreshCalls;
        listener.handleUserContactsChange(
          PostgresChangePayload(
            eventType: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'user_contacts',
            commitTimestamp: DateTime.parse('2026-12-22T12:10:01Z'),
            errors: null,
            oldRecord: const {},
            newRecord: const {
              'user_id': 'user-a',
              'contact_user_id': 'user-b',
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(contactsNotifier.refreshCalls, greaterThan(midContacts));
        expect(roomsNotifier.refreshCalls, greaterThan(midRooms));
      },
    );

    test(
      'pemeriksaan struktural migrasi 178 dan kode pelindung race',
      () {
        final migFile = File(
          'supabase/migrations/178_fix_bilateral_contacts_and_accept_rpc.sql',
        );
        expect(migFile.existsSync(), isTrue);
        final sql = migFile.readAsStringSync();
        expect(sql, contains('FUNCTION public.accept_chat_request_bilateral'));
        expect(sql, contains('SECURITY DEFINER'));
        expect(sql, contains('SET search_path = public, pg_temp'));
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.accept_chat_request_bilateral(UUID) FROM PUBLIC, anon;',
          ),
        );
        expect(
          sql,
          contains(
            'GRANT EXECUTE ON FUNCTION public.accept_chat_request_bilateral(UUID) TO authenticated;',
          ),
        );
        expect(sql, contains('ALTER PUBLICATION supabase_realtime ADD TABLE public.user_contacts;'));
        expect(sql, contains("cr.room_type = 'normal'"));
        expect(sql, contains('public.user_blocks'));

        final probeFile = File(
          'supabase/probes/probe_bilateral_contacts_178.sql',
        );
        expect(probeFile.existsSync(), isTrue);

        final repoCode = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        expect(repoCode, contains('tryLoadCachedPlaintext:'));
        expect(repoCode, contains('_recentlyIngestedAtByRoom'));
        expect(repoCode, contains('isDecryptedCacheUsableForMessage'));
        expect(repoCode, contains('.limit(100)'));
        expect(repoCode, contains('Duration(seconds: 12)'));
      },
    );
  });
}
