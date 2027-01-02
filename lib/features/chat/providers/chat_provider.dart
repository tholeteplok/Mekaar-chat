import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:location/location.dart' as loc;
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../data/models/call_model.dart';
import '../../../data/models/location_payload.dart';
import '../../../data/models/message_model.dart';
import '../../../data/repositories/call_repository.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/repositories/private_contact_repository.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/location_service.dart';
import '../../../data/services/media_upload_service.dart';
import '../../../data/services/notification_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/privacy_provider.dart';
import 'forwarding_protection_provider.dart';

/// Fungsi murni evaluasi apakah sinyal Bukti Baca boleh dipublikasikan ke server/Broadcast (P1-2).
bool shouldPublishReadReceipt(bool receiptsEnabled) => receiptsEnabled;

// ─────────────────────────────────────────
// Repository Provider
// ─────────────────────────────────────────
final chatRepositoryProvider = Provider<ChatRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  final repo = ChatRepository(supabaseService);
  ref.listen<String?>(
    authProvider.select((s) => s.user?.id),
    (prevUserId, nextUserId) {
      if (prevUserId != null && nextUserId == null) {
        repo.clearSessionCaches();
      }
    },
  );
  ref.listen<AuthUnlockMode>(
    authProvider.select((s) => s.unlockMode),
    (prevMode, nextMode) {
      if (prevMode != nextMode) {
        repo.clearSessionCaches();
      }
    },
  );
  ref.onDispose(repo.clearSessionCaches);
  return repo;
});

// ─────────────────────────────────────────
// Active Live Location State
// ─────────────────────────────────────────
class LiveLocationSessionState {
  final String roomId;
  final String messageId;
  final DateTime expiresAtUtc;
  final DateTime lastUpdatedAtUtc;
  final double latitude;
  final double longitude;

  const LiveLocationSessionState({
    required this.roomId,
    required this.messageId,
    required this.expiresAtUtc,
    required this.lastUpdatedAtUtc,
    required this.latitude,
    required this.longitude,
  });

  LiveLocationSessionState copyWith({
    DateTime? lastUpdatedAtUtc,
    double? latitude,
    double? longitude,
  }) =>
      LiveLocationSessionState(
        roomId: roomId,
        messageId: messageId,
        expiresAtUtc: expiresAtUtc,
        lastUpdatedAtUtc: lastUpdatedAtUtc ?? this.lastUpdatedAtUtc,
        latitude: latitude ?? this.latitude,
        longitude: longitude ?? this.longitude,
      );
}

final activeLiveLocationProvider = StateProvider<LiveLocationSessionState?>(
  (ref) => null,
);

// ─────────────────────────────────────────
// Active Room State
// ─────────────────────────────────────────
final activeRoomIdProvider = StateProvider<String?>((ref) => null);

/// Token kepemilikan layar chat aktif agar dispose tertunda dari room lama
/// tidak pernah mengosongkan `activeRoomIdProvider` milik sesi room baru (C24 / R9).
final activeRoomOwnerTokenProvider = StateProvider<Object?>((ref) => null);

// ─────────────────────────────────────────
// Pending Hidden Messages (Deferred Commit UX-11)
// ─────────────────────────────────────────
final pendingHiddenMessagesProvider = StateProvider.family<Set<String>, String>(
  (ref, roomId) => <String>{},
);

// ─────────────────────────────────────────
// Chat Rooms List
// ─────────────────────────────────────────
final Expando<bool> _realChatRoomsNotifierExpando = Expando<bool>();
final Expando<bool> _roomsInFlightRefreshExpando = Expando<bool>();
final Expando<bool> _roomsLastRefreshSucceededExpando = Expando<bool>();
final Expando<DateTime> _roomsLastRefreshAtExpando = Expando<DateTime>();

class ChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>> {
  final ChatRepository _chatRepository;
  final Ref? _ref;
  Future<void>? _inFlightRefresh;

  ChatRoomsNotifier(this._chatRepository, [this._ref]) : super(const AsyncValue.loading()) {
    _realChatRoomsNotifierExpando[this] = true;
    _initLocalFirst();
  }

  /// Inisialisasi local-first: tampilkan snapshot SQLite lokal seketika (0 ms)
  /// lalu lakukan sinkronisasi data remote di latar belakang secara hening (stale-while-revalidate).
  Future<void> _initLocalFirst() async {
    try {
      final cached = await _chatRepository.getCachedRooms();
      if (cached.isNotEmpty && mounted) {
        state = AsyncValue.data(cached);
      }
    } catch (_) {}
    if (mounted) {
      await refreshRooms(forceLoading: !state.hasValue);
    }
  }

  /// Memuat snapshot daftar chat rooms dari cache SQLite lokal secara instan (0-5 ms, zero network)
  /// dan secara opsional memicu sinkronisasi data remote di latar belakang (stale-while-revalidate).
  Future<void> reloadFromLocalCache({
    bool syncRemoteInBackground = true,
  }) async {
    try {
      final cached = await _chatRepository.getCachedRooms();
      if (!mounted) return;
      // Di mode Decoy (syncRemoteInBackground == false) atau saat cache lokal tidak kosong,
      // tampilkan snapshot lokal seketika. Jika cache lokal kosong pada mode Master,
      // JANGAN menimpa state dengan AsyncData([]) agar tidak memunculkan false Empty State
      // maupun menelan error saat refreshRooms gagal.
      if (cached.isNotEmpty || !syncRemoteInBackground) {
        state = AsyncValue.data(cached);
      }
    } catch (_) {}

    if (syncRemoteInBackground && mounted) {
      unawaited(refreshRooms(forceLoading: !state.hasValue));
    }
  }

  static DateTime? _parseRoomTimestamp(dynamic raw) {
    if (raw is DateTime) return raw.toUtc();
    if (raw is String && raw.isNotEmpty) {
      return DateTime.tryParse(raw)?.toUtc();
    }
    return null;
  }

  /// Menggabungkan hasil refresh inbox dengan state aktif tanpa menimpa pesan
  /// Realtime yang lebih baru atau status baca lokal yang berubah di antara
  /// emit Tahap 1 dan Tahap 2.
  @visibleForTesting
  static List<Map<String, dynamic>> mergeRefreshedRoomsPreservingNewer({
    required List<Map<String, dynamic>> currentRooms,
    required List<Map<String, dynamic>> incomingRooms,
    bool onlyPatchPreviews = false,
  }) {
    if (onlyPatchPreviews) {
      final incomingById = <String, Map<String, dynamic>>{
        for (final r in incomingRooms)
          if (r['id'] is String) r['id'] as String: r,
      };
      return currentRooms.map((cur) {
        final id = cur['id'] as String?;
        final inc = id == null ? null : incomingById[id];
        if (inc == null) return cur;
        final curTs = _parseRoomTimestamp(cur['timestamp']);
        final incTs = _parseRoomTimestamp(inc['timestamp']);
        final incPreview = inc['lastMessage'];
        if (incPreview != null &&
            (curTs == null || incTs == null || !curTs.isAfter(incTs))) {
          final patched = Map<String, dynamic>.from(cur);
          patched['lastMessage'] = incPreview;
          return patched;
        }
        return cur;
      }).toList();
    }

    final currentById = <String, Map<String, dynamic>>{
      for (final r in currentRooms)
        if (r['id'] is String) r['id'] as String: r,
    };
    var preservedNewer = false;
    final merged = incomingRooms.map((inc) {
      final id = inc['id'] as String?;
      final cur = id == null ? null : currentById[id];
      if (cur == null) return inc;
      final curTs = _parseRoomTimestamp(cur['timestamp']);
      final incTs = _parseRoomTimestamp(inc['timestamp']);
      final incCleared = incTs == null &&
          cur['lastMessageIsSending'] != true &&
          (inc['historyClearedAt'] != null ||
              inc['lastMessage'] == 'Mulai percakapan...');
      if (incCleared) {
        return inc;
      }
      if (curTs != null && (incTs == null || curTs.isAfter(incTs))) {
        preservedNewer = true;
        final kept = Map<String, dynamic>.from(inc);
        kept['lastMessage'] = cur['lastMessage'];
        kept['timestamp'] = cur['timestamp'];
        kept['unreadCount'] = cur['unreadCount'];
        kept['lastMessageSenderId'] = cur['lastMessageSenderId'];
        kept['lastMessageIsSending'] = cur['lastMessageIsSending'];
        return kept;
      }
      return inc;
    }).toList();

    if (preservedNewer) {
      merged.sort((a, b) {
        final aTs = _parseRoomTimestamp(a['timestamp']);
        final bTs = _parseRoomTimestamp(b['timestamp']);
        if (aTs == null && bTs == null) return 0;
        if (aTs == null) return 1;
        if (bTs == null) return -1;
        return bTs.compareTo(aTs);
      });
    }
    return merged;
  }

  Future<void> refreshRooms({bool forceLoading = false}) async {
    if (_inFlightRefresh != null && !forceLoading) {
      return _inFlightRefresh!;
    }

    Future<void> run() async {
      try {
        if (!mounted) {
          _roomsLastRefreshSucceededExpando[this] = false;
          return;
        }
        if (forceLoading || !state.hasValue) {
          state = const AsyncValue.loading();
        }
        var didEmitStage1 = false;
        final rooms = await _chatRepository.getRooms(
          onInitialInboxReady: (fastRooms) {
            if (!mounted) return;
            didEmitStage1 = true;
            final current = state.valueOrNull;
            final merged = current == null
                ? fastRooms
                : mergeRefreshedRoomsPreservingNewer(
                    currentRooms: current,
                    incomingRooms: fastRooms,
                    onlyPatchPreviews: false,
                  );
            state = AsyncValue.data(merged);
          },
        );
        if (!mounted) {
          _roomsLastRefreshSucceededExpando[this] = false;
          return;
        }
        final current = state.valueOrNull;
        final finalRooms = current == null
            ? rooms
            : mergeRefreshedRoomsPreservingNewer(
                currentRooms: current,
                incomingRooms: rooms,
                onlyPatchPreviews: didEmitStage1,
              );
        state = AsyncValue.data(finalRooms);
        _roomsLastRefreshSucceededExpando[this] = true;
        _roomsLastRefreshAtExpando[this] = DateTime.now();

        // Migrasi transparan legacy: petakan hiddenRoomIds ke hiddenContactUserIds jika ada
        final roomToUserIdMap = <String, String>{};
        for (final r in rooms) {
          final rId = r['id'] as String?;
          final uId = r['otherUserId'] as String?;
          if (rId != null && uId != null && uId.isNotEmpty) {
            roomToUserIdMap[rId] = uId;
          }
        }
        if (roomToUserIdMap.isNotEmpty) {
          unawaited(
            (_ref?.read(privateContactRepositoryProvider) ??
                    PrivateContactRepository())
                .migrateLegacyHiddenRoomsToContacts(roomToUserIdMap),
          );
        }
      } catch (e, stack) {
        _roomsLastRefreshSucceededExpando[this] = false;
        if (mounted && !state.hasValue) {
          state = AsyncValue.error(e, stack);
        }
      }
    }

    final future = run();
    _inFlightRefresh = future;
    _roomsInFlightRefreshExpando[this] = true;
    return future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
        _roomsInFlightRefreshExpando[this] = false;
      }
    });
  }

  /// Menjalankan [refreshRooms] dan mengembalikan `true` bila fetch backend berhasil.
  static Future<bool> refreshRoomsWithResult(
    ChatRoomsNotifier notifier, {
    bool forceLoading = false,
  }) async {
    await notifier.refreshRooms(forceLoading: forceLoading);
    return _roomsLastRefreshSucceededExpando[notifier] ?? true;
  }

  /// Memicu refresh hanya jika tidak ada refresh berjalan dan data terakhir
  /// sudah lebih lama dari [maxAge] (digunakan saat kembali ke tab obrolan).
  static Future<bool> refreshRoomsIfStale(
    ChatRoomsNotifier notifier,
    Duration maxAge, {
    DateTime? now,
  }) {
    if (_roomsInFlightRefreshExpando[notifier] == true) {
      return Future<bool>.value(false);
    }
    final currentTime = now ?? DateTime.now();
    final last = _roomsLastRefreshAtExpando[notifier];
    if (last != null && currentTime.difference(last) < maxAge) {
      return Future<bool>.value(false);
    }
    return refreshRoomsWithResult(notifier, forceLoading: false);
  }

  Future<String> getOrCreateRoom(
    String otherUserId,
    String type, {
    bool screenshotEnabled = true,
  }) async {
    final existingRooms = state.valueOrNull ?? const <Map<String, dynamic>>[];
    final roomId = await _chatRepository.createRoom(
      otherUserId,
      type,
      screenshotProtectionEnabled: screenshotEnabled,
    );
    final existedBefore = existingRooms.any(
      (r) => (r['id'] ?? r['room_id']) == roomId,
    );
    if (!existedBefore) {
      try {
        final ref = _ref;
        final defaultHours =
            ref?.read(authProvider).profile?.autoDeleteDefaultHours ?? 0;
        if (defaultHours > 0) {
          final currentMinutes =
              await _chatRepository.getRoomDisappearingMinutes(roomId);
          if (currentMinutes <= 0) {
            await _chatRepository.updateRoomDisappearingDuration(
              roomId,
              defaultHours * 60,
            );
          }
        }
      } catch (_) {}
    }
    await refreshRooms();
    if (type == 'normal') {
      final ref = _ref;
      if (ref != null) {
        unawaited(
          ref
              .read(userContactsProvider.notifier)
              .refreshContacts(forceLoading: false),
        );
      }
    }
    return roomId;
  }

  /// Memutasi daftar room di memori secara lokal & instan (0 ms) saat pesan baru masuk atau terkirim.
  /// Memindahkan room terkait ke urutan paling atas (index 0), memperbarui cuplikan teks,
  /// timestamp, dan menambah unread count jika pengirim adalah pihak lawan dan user tidak
  /// sedang berada di dalam room tersebut.
  void updateLastMessageLocally({
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    bool isSending = false,
  }) {
    _updateLastMessageInternal(
      roomId: roomId,
      previewText: previewText,
      timestamp: timestamp,
      isFromOtherUser: isFromOtherUser,
      isCurrentlyInRoom: isCurrentlyInRoom,
      isSending: isSending,
      incrementUnread: true,
    );
  }

  /// Wrapper statis untuk memperbarui preview pesan terakhir dengan kontrol [incrementUnread]
  /// tanpa mengubah kontrak antarmuka publik [ChatRoomsNotifier].
  static void updateLastMessage(
    ChatRoomsNotifier notifier, {
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    bool isSending = false,
    bool incrementUnread = true,
  }) {
    if (incrementUnread || _realChatRoomsNotifierExpando[notifier] != true) {
      notifier.updateLastMessageLocally(
        roomId: roomId,
        previewText: previewText,
        timestamp: timestamp,
        isFromOtherUser: isFromOtherUser,
        isCurrentlyInRoom: isCurrentlyInRoom,
        isSending: isSending,
      );
      return;
    }
    notifier._updateLastMessageInternal(
      roomId: roomId,
      previewText: previewText,
      timestamp: timestamp,
      isFromOtherUser: isFromOtherUser,
      isCurrentlyInRoom: isCurrentlyInRoom,
      isSending: isSending,
      incrementUnread: false,
    );
  }

  void _updateLastMessageInternal({
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    bool isSending = false,
    bool incrementUnread = true,
  }) {
    final currentList = state.valueOrNull;
    if (currentList == null) {
      unawaited(refreshRooms(forceLoading: false));
      return;
    }

    final index = currentList.indexWhere((r) => r['id'] == roomId);
    if (index == -1) {
      // Room baru yang belum ada di daftar lokal: muat dari backend
      unawaited(refreshRooms(forceLoading: false));
      return;
    }

    final existingRoom = currentList[index];
    if (!incrementUnread) {
      final rawExistingTs = existingRoom['timestamp'];
      DateTime? existingTs;
      if (rawExistingTs is DateTime) {
        existingTs = rawExistingTs;
      } else if (rawExistingTs is String) {
        existingTs = DateTime.tryParse(rawExistingTs);
      }
      if (existingTs != null && existingTs.toUtc().isAfter(timestamp.toUtc())) {
        return;
      }
    }

    final currentUnread = (existingRoom['unreadCount'] as num?)?.toInt() ?? 0;
    final newUnread = (incrementUnread && isFromOtherUser && !isCurrentlyInRoom)
        ? currentUnread + 1
        : currentUnread;

    final updatedRoom = Map<String, dynamic>.from(existingRoom);
    updatedRoom['lastMessage'] = previewText;
    updatedRoom['timestamp'] = timestamp;
    updatedRoom['unreadCount'] = newUnread;
    String? myId;
    if (!isFromOtherUser) {
      try {
        myId = _chatRepository.currentUserId;
      } catch (_) {
        myId = 'me';
      }
    }
    final senderId = isFromOtherUser ? 'other' : (myId ?? 'me');
    updatedRoom['lastMessageSenderId'] = senderId;
    updatedRoom['lastMessageIsSending'] = isSending;
    updatedRoom['lastMessageIsCall'] = false;
    updatedRoom.remove('lastMessageCallDirection');
    updatedRoom.remove('lastMessageCallIsVideo');

    final newList = List<Map<String, dynamic>>.from(currentList);
    newList.removeAt(index);
    newList.insert(0, updatedRoom);

    state = AsyncValue.data(newList);

    // Sinkronkan ke SQLite local_rooms_cache agar tidak ada disparitas antara RAM dan disk
    unawaited(
      LocalMessageDatabase.instance.updateRoomCacheLastMessage(
        roomId: roomId,
        previewText: previewText,
        timestamp: timestamp,
        unreadCount: newUnread,
        lastMessageSenderId: senderId,
        lastMessageIsSending: isSending,
      ),
    );
  }

  /// Memperbarui timestamp baca lawan bicara (otherLastReadAt) secara lokal & monotonik
  /// agar status centang di preview daftar obrolan selalu sinkron dengan bubble room.
  void updateOtherLastReadLocally(String roomId, DateTime readAt) {
    final currentList = state.valueOrNull;
    if (currentList == null) return;

    final index = currentList.indexWhere((r) => r['id'] == roomId);
    if (index == -1) return;

    final existingRoom = currentList[index];
    if (existingRoom['isGroup'] == true) return;

    final readAtUtc = readAt.toUtc();
    final rawExisting = existingRoom['otherLastReadAt'];
    final DateTime? existingUtc = rawExisting is DateTime
        ? rawExisting.toUtc()
        : (rawExisting is String
            ? DateTime.tryParse(rawExisting)?.toUtc()
            : null);

    if (existingUtc != null && !readAtUtc.isAfter(existingUtc)) {
      return;
    }

    final updatedRoom = Map<String, dynamic>.from(existingRoom);
    updatedRoom['otherLastReadAt'] = readAtUtc;

    final newList = List<Map<String, dynamic>>.from(currentList);
    newList[index] = updatedRoom;
    state = AsyncValue.data(newList);

    unawaited(
      LocalMessageDatabase.instance.updateRoomCacheOtherLastRead(
        roomId: roomId,
        otherLastReadAt: readAtUtc,
      ),
    );
  }
}

final chatRoomsProvider =
    StateNotifierProvider<
      ChatRoomsNotifier,
      AsyncValue<List<Map<String, dynamic>>>
    >((ref) {
      final repo = ref.watch(chatRepositoryProvider);
      final notifier = ChatRoomsNotifier(repo, ref);
      ref.listen<String?>(
        authProvider.select((s) => s.user?.id),
        (prevUserId, nextUserId) {
          if (prevUserId == null && nextUserId != null) {
            unawaited(notifier.refreshRooms(forceLoading: false));
          }
        },
      );
      return notifier;
    });

// ─────────────────────────────────────────
// Stream of messages in a room
// ─────────────────────────────────────────

/// Controller broadcast per-room untuk sinyal "Menyambung ulang…" (reconnecting).
/// Dipakai bersama oleh [chatMessagesProvider] (pengirim) dan
/// [chatReconnectingProvider] (penerima) agar tidak ada subscribe kedua.
final _chatReconnectControllerProvider =
    Provider.autoDispose.family<StreamController<bool>, String>((ref, roomId) {
      final controller = StreamController<bool>.broadcast();
      ref.onDispose(controller.close);
      return controller;
    });

final chatMessagesProvider =
    StreamProvider.autoDispose.family<List<Message>, String>((
  ref,
  roomId,
) {
  final repo = ref.watch(chatRepositoryProvider);
  final reconnectController = ref.watch(
    _chatReconnectControllerProvider(roomId),
  );
  return repo.streamMessages(
    roomId,
    onReconnectChange: (reconnecting) {
      if (!reconnectController.isClosed) {
        reconnectController.add(reconnecting);
      }
    },
  );
});

/// Sinyal non-blocking bahwa stream pesan sedang mencoba menyambung ulang
/// setelah gangguan Realtime sesaat (retry+backoff berjalan di repository).
final chatReconnectingProvider =
    StreamProvider.autoDispose.family<bool, String>((
  ref,
  roomId,
) {
  final controller = ref.watch(_chatReconnectControllerProvider(roomId));
  return controller.stream;
});

/// Stream riwayat panggilan pada room tertentu secara realtime
final chatCallsProvider =
    StreamProvider.autoDispose.family<List<CallModel>, String>((
  ref,
  roomId,
) {
  final repo = ref.watch(callRepositoryProvider);
  return repo.streamCalls(roomId);
});

// ─────────────────────────────────────────
// Optimistic Pending Messages (per room)
// ─────────────────────────────────────────
class PendingMessagesNotifier extends StateNotifier<List<Message>> {
  PendingMessagesNotifier() : super(const []);

  void addPending(Message message) {
    state = [...state, message];
  }

  void removePending(String tempId) {
    state = state.where((m) => m.id != tempId).toList();
  }

  void clearPending() {
    state = const [];
  }
}

final pendingMessagesProvider =
    StateNotifierProvider.family<
      PendingMessagesNotifier,
      List<Message>,
      String
    >((ref, roomId) => PendingMessagesNotifier());

/// Memotong timestamp `read_at` dari broadcast bila mendahului waktu sekarang
/// (mencegah future clock skew dari perangkat lawan memicu centang hijau palsu).
DateTime clampIncomingReadAt(DateTime readAt, {DateTime? nowUtc}) {
  final utc = readAt.toUtc();
  final bound = (nowUtc ?? DateTime.now()).toUtc();
  return utc.isAfter(bound) ? bound : utc;
}

// ─────────────────────────────────────────
// Read receipts: other participant's last_read_at (StateNotifier + Realtime Broadcast)
// ─────────────────────────────────────────
class OtherParticipantLastReadNotifier extends StateNotifier<DateTime?> {
  final Ref _ref;
  final String _roomId;
  RealtimeChannel? _channel;
  Timer? _subscribeDebounceTimer;
  bool _isSubscribed = false;
  DateTime? _pendingBroadcastReadAt;

  OtherParticipantLastReadNotifier(this._ref, this._roomId) : super(null) {
    _initInitialState();
    _subscribeDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      if (mounted) {
        _subscribe();
      }
    });
  }

  void _applyReadAt(DateTime readAt) {
    final utc = clampIncomingReadAt(readAt);
    if (mounted && (state == null || utc.isAfter(state!))) {
      state = utc;
    }
    try {
      _ref.read(chatRoomsProvider.notifier).updateOtherLastReadLocally(
            _roomId,
            utc,
          );
    } catch (_) {}
  }

  Future<void> _initInitialState() async {
    try {
      final repo = _ref.read(chatRepositoryProvider);
      final initial = await repo.getOtherParticipantLastRead(_roomId);
      if (mounted && initial != null) {
        _applyReadAt(initial);
      }
    } catch (_) {}
  }

  void _subscribe() {
    if (_channel != null) return;
    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final currentUserId = client.auth.currentUser?.id;
      if (currentUserId == null) return;

      _channel = client.channel('room_read:$_roomId');
      _channel?.onBroadcast(
        event: 'read_receipt',
        callback: (payload) {
          final readerId = payload['reader_id'] as String?;
          final readAtStr = payload['read_at'] as String?;

          // Abaikan sinyal dari diri sendiri (echo broadcast)
          if (readerId == null || readerId == currentUserId) return;

          if (readAtStr != null && mounted) {
            final readAt = DateTime.tryParse(readAtStr)?.toUtc();
            if (readAt != null) {
              _applyReadAt(readAt);
            }
          }
        },
      );
      _channel?.subscribe((status, [error]) {
        if (!mounted) return;
        if (status == RealtimeSubscribeStatus.subscribed) {
          _isSubscribed = true;
          final pending = _pendingBroadcastReadAt;
          if (pending != null) {
            _pendingBroadcastReadAt = null;
            _sendBroadcast(pending);
          }
        } else if (status == RealtimeSubscribeStatus.channelError) {
          _isSubscribed = false;
          if (!OptInDiagnosticsService.instance.isRoomExcluded(_roomId)) {
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'room',
              event: 'error',
            );
          }
        } else if (status == RealtimeSubscribeStatus.timedOut) {
          _isSubscribed = false;
          if (!OptInDiagnosticsService.instance.isRoomExcluded(_roomId)) {
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'room',
              event: 'timeout',
            );
          }
        } else if (status == RealtimeSubscribeStatus.closed) {
          _isSubscribed = false;
          if (!OptInDiagnosticsService.instance.isRoomExcluded(_roomId)) {
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'room',
              event: 'closed',
            );
          }
        }
      });
    } catch (_) {}
  }

  void _sendBroadcast(DateTime readAtUtc) {
    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final currentUserId = client.auth.currentUser?.id;
      if (currentUserId != null && _channel != null) {
        _channel?.sendBroadcastMessage(
          event: 'read_receipt',
          payload: {
            'reader_id': currentUserId,
            'read_at': readAtUtc.toUtc().toIso8601String(),
          },
        );
      }
    } catch (_) {}
  }

  /// Menyiarkan sinyal bahwa pengguna saat ini telah membaca obrolan ke peserta lain
  void broadcastRead(DateTime readAt) {
    final utc = readAt.toUtc();
    if (_channel != null && _isSubscribed) {
      _sendBroadcast(utc);
    } else {
      _pendingBroadcastReadAt = utc;
      if (_subscribeDebounceTimer?.isActive ?? false) {
        _subscribeDebounceTimer?.cancel();
        if (mounted) {
          _subscribe();
        }
      }
    }
  }

  /// Memperbarui timestamp secara manual
  void updateReadAt(DateTime newReadAt) {
    _applyReadAt(newReadAt);
  }

  @override
  void dispose() {
    _subscribeDebounceTimer?.cancel();
    _isSubscribed = false;
    _pendingBroadcastReadAt = null;
    if (_channel != null) {
      try {
        _ref.read(supabaseServiceProvider).client.removeChannel(_channel!);
      } catch (_) {
        _channel?.unsubscribe();
      }
      _channel = null;
    }
    super.dispose();
  }
}

final otherParticipantLastReadProvider = StateNotifierProvider.autoDispose
    .family<OtherParticipantLastReadNotifier, DateTime?, String>(
  (ref, roomId) => OtherParticipantLastReadNotifier(ref, roomId),
);

// ─────────────────────────────────────────
// Active Cancelable Media Uploads (C4)
// ─────────────────────────────────────────
class ActiveMediaUpload {
  final String tempId;
  final String fileName;
  final MessageType type;
  final MediaUploadCancelToken cancelToken;
  final String? statusLabel;

  const ActiveMediaUpload({
    required this.tempId,
    required this.fileName,
    required this.type,
    required this.cancelToken,
    this.statusLabel,
  });

  ActiveMediaUpload copyWith({
    String? statusLabel,
  }) {
    return ActiveMediaUpload(
      tempId: tempId,
      fileName: fileName,
      type: type,
      cancelToken: cancelToken,
      statusLabel: statusLabel ?? this.statusLabel,
    );
  }
}

class ActiveMediaUploadsNotifier
    extends StateNotifier<List<ActiveMediaUpload>> {
  ActiveMediaUploadsNotifier() : super(const []);

  void addUpload(ActiveMediaUpload upload) {
    state = [...state, upload];
  }

  void updateStatus(String tempId, String? statusLabel) {
    state = [
      for (final u in state)
        if (u.tempId == tempId) u.copyWith(statusLabel: statusLabel) else u,
    ];
  }

  void removeUpload(String tempId) {
    state = state.where((u) => u.tempId != tempId).toList();
  }
}

final activeMediaUploadsProvider = StateNotifierProvider.autoDispose
    .family<ActiveMediaUploadsNotifier, List<ActiveMediaUpload>, String>(
  (ref, roomId) => ActiveMediaUploadsNotifier(),
);

// ─────────────────────────────────────────
// Typing indicator state (per room via Realtime Broadcast, C3 beridentitas)
// ─────────────────────────────────────────

/// Memformat label indikator mengetik pada obrolan grup dari daftar [senderIds]
/// yang sedang aktif dan peta [participantNames] (C3).
String formatGroupTypingLabel(
  Iterable<String> senderIds,
  Map<String, String> participantNames,
) {
  final names = <String>[];
  final seen = <String>{};
  for (final id in senderIds) {
    final resolved = participantNames[id]?.trim();
    final display = (resolved != null && resolved.isNotEmpty)
        ? resolved
        : 'Seseorang';
    if (seen.add(display)) {
      names.add(display);
    }
  }
  if (names.isEmpty) return '';
  if (names.length == 1) return '${names.first} sedang mengetik…';
  if (names.length == 2) return '${names[0]} dan ${names[1]} sedang mengetik…';
  return 'Beberapa orang sedang mengetik…';
}

class TypingUsersNotifier extends StateNotifier<Map<String, DateTime>> {
  static const Duration typingTtl = Duration(seconds: 6);

  final Ref _ref;
  final String _roomId;
  RealtimeChannel? _channel;
  Timer? _subscribeDebounceTimer;
  Timer? _debounceTimer;
  Timer? _pruneTimer;

  TypingUsersNotifier(this._ref, this._roomId) : super(const {}) {
    // P2: Jeda langganan 300 ms agar perpindahan cepat antar-room tidak
    // membuat dangling WebSocket handshake atau lonjakan koneksi ke Supabase
    _subscribeDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      if (mounted) {
        _subscribe();
      }
    });
  }

  void _subscribe() {
    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final currentUserId = client.auth.currentUser?.id;
      if (currentUserId == null) return;

      _channel = client.channel('room_typing:$_roomId');
      _channel?.onBroadcast(
        event: 'typing',
        callback: (payload) {
          final senderId = payload['sender_id'] as String?;
          final isTyping = payload['is_typing'] as bool? ?? false;

          // Abaikan sinyal dari diri sendiri (echo broadcast)
          if (senderId == null || senderId == currentUserId) return;

          handleIncomingTyping(senderId: senderId, isTyping: isTyping);
        },
      );
      _channel?.subscribe();
    } catch (_) {}
  }

  /// Memperbarui peta pengetik per `senderId -> waktu kedaluwarsa` tanpa saling menimpa (C3).
  void handleIncomingTyping({
    required String senderId,
    required bool isTyping,
    DateTime? nowUtc,
  }) {
    if (!mounted) return;
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final updated = Map<String, DateTime>.from(state)
      ..removeWhere((_, expiresAt) => !expiresAt.isAfter(now));

    if (isTyping) {
      updated[senderId] = now.add(typingTtl);
    } else {
      updated.remove(senderId);
    }

    state = updated;
    _reschedulePruneTimer(now);
  }

  /// Menghapus entri pengetik yang sudah melewati batas TTL secara mandiri (C3).
  void pruneExpired({DateTime? nowUtc}) {
    if (!mounted || state.isEmpty) return;
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final updated = Map<String, DateTime>.from(state)
      ..removeWhere((_, expiresAt) => !expiresAt.isAfter(now));
    if (updated.length != state.length) {
      state = updated;
    }
    _reschedulePruneTimer(now);
  }

  void _reschedulePruneTimer(DateTime now) {
    _pruneTimer?.cancel();
    _pruneTimer = null;
    if (state.isEmpty || !mounted) return;

    final earliestExpiry = state.values.reduce(
      (a, b) => a.isBefore(b) ? a : b,
    );
    var delay = earliestExpiry.difference(now);
    if (delay < const Duration(milliseconds: 50)) {
      delay = const Duration(milliseconds: 50);
    }
    _pruneTimer = Timer(delay, pruneExpired);
  }

  /// Mengirim sinyal broadcast pengetikan ke peserta lain di room
  void setTyping(bool typing) {
    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final currentUserId = client.auth.currentUser?.id;
      if (currentUserId != null && _channel != null) {
        if (typing) {
          if (!(_debounceTimer?.isActive ?? false)) {
            _debounceTimer = Timer(const Duration(milliseconds: 2500), () {});
            _channel?.sendBroadcastMessage(
              event: 'typing',
              payload: {'sender_id': currentUserId, 'is_typing': true},
            );
          }
        } else {
          _debounceTimer?.cancel();
          _debounceTimer = Timer(const Duration(milliseconds: 500), () {
            _channel?.sendBroadcastMessage(
              event: 'typing',
              payload: {'sender_id': currentUserId, 'is_typing': false},
            );
          });
        }
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _subscribeDebounceTimer?.cancel();
    _debounceTimer?.cancel();
    _pruneTimer?.cancel();
    if (_channel != null) {
      try {
        _ref.read(supabaseServiceProvider).client.removeChannel(_channel!);
      } catch (_) {
        try {
          _channel?.unsubscribe();
        } catch (_) {}
      }
      _channel = null;
    }
    super.dispose();
  }
}

final typingUsersProvider = StateNotifierProvider.autoDispose
    .family<TypingUsersNotifier, Map<String, DateTime>, String>(
  (ref, roomId) => TypingUsersNotifier(ref, roomId),
);

final typingStateProvider = Provider.autoDispose.family<bool, String>(
  (ref, roomId) => ref.watch(typingUsersProvider(roomId)).isNotEmpty,
);

/// Menghitung tenggat hapus otomatis paling cepat (`earliest`) antara
/// durasi pesan menghilang ([autoDeleteMinutes]/[autoDeleteHours]) dan
/// pembersihan terjadwal ([scheduledWipeTargetAt]) yang masih di masa depan.
DateTime? resolveEffectiveAutoDeleteAt({
  required DateTime nowUtc,
  int? autoDeleteMinutes,
  int? autoDeleteHours,
  DateTime? scheduledWipeTargetAt,
  DateTime? maxAutoDeleteAtUtc,
}) {
  DateTime? disappearingTarget;
  if (autoDeleteMinutes != null && autoDeleteMinutes > 0) {
    disappearingTarget = nowUtc.add(Duration(minutes: autoDeleteMinutes));
  } else if (autoDeleteHours != null && autoDeleteHours > 0) {
    disappearingTarget = nowUtc.add(Duration(hours: autoDeleteHours));
  }

  final wipeTarget = (scheduledWipeTargetAt != null &&
          scheduledWipeTargetAt.toUtc().isAfter(nowUtc))
      ? scheduledWipeTargetAt.toUtc()
      : null;

  DateTime? result;
  if (disappearingTarget != null && wipeTarget != null) {
    result = disappearingTarget.isBefore(wipeTarget)
        ? disappearingTarget
        : wipeTarget;
  } else {
    result = disappearingTarget ?? wipeTarget;
  }

  if (maxAutoDeleteAtUtc != null) {
    final cap = maxAutoDeleteAtUtc.toUtc();
    if (result == null || cap.isBefore(result)) {
      result = cap;
    }
  }
  return result;
}

// ─────────────────────────────────────────
// Chat Actions (send, edit, react, delete, mark read)
// ─────────────────────────────────────────
class ChatActionsNotifier {
  final ChatRepository _chatRepository;
  final Ref _ref;

  ChatActionsNotifier(this._chatRepository, this._ref);

  /// Menyematkan atau melepas sematan pesan grup (khusus owner & admin via RPC).
  Future<Map<String, dynamic>> pinGroupMessage(
    String roomId,
    String? messageId,
  ) {
    return _chatRepository.pinGroupMessage(roomId, messageId);
  }

  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    int? autoDeleteHours,
    int? autoDeleteMinutes,
    DateTime? scheduledWipeTargetAt,
    DateTime? maxAutoDeleteAtUtc,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    final autoDeleteAt = resolveEffectiveAutoDeleteAt(
      nowUtc: DateTime.now().toUtc(),
      autoDeleteMinutes: autoDeleteMinutes,
      autoDeleteHours: autoDeleteHours,
      scheduledWipeTargetAt: scheduledWipeTargetAt,
      maxAutoDeleteAtUtc: maxAutoDeleteAtUtc,
    );

    final sentMessage = await _chatRepository.sendMessage(
      roomId,
      content,
      mediaUrl: mediaUrl,
      type: type,
      isViewOnce: isViewOnce,
      replyToId: replyToId,
      autoDeleteAt: autoDeleteAt,
      isGroup: isGroup,
      isForwarded: isForwarded,
    );

    _chatRepository.updateLastSeen();
    return sentMessage;
  }

  Future<void> markViewOnceOpened(String messageId) async {
    await _chatRepository.markViewOnceOpened(messageId);
  }

  Future<void> editMessage(
    String messageId,
    String newContent, {
    required bool isGuardianRoom,
  }) async {
    // Validasi ganda di sisi provider sebagai safety net
    if (isGuardianRoom) {
      throw Exception('Tidak dapat mengedit pesan di Chat Guardian');
    }
    await _chatRepository.editMessage(messageId, newContent);
  }

  Future<void> reactToMessage(String messageId, String emoji) async {
    await _chatRepository.reactToMessage(messageId, emoji);
  }

  Future<void> deleteMessageForEveryone(
    String messageId, {
    String? roomId,
  }) async {
    final isLiveBubble = _activeLiveSession?.messageId == messageId;
    if (isLiveBubble) {
      _deletingLiveMessageIds.add(messageId);
    }
    try {
      await _chatRepository.deleteMessageForEveryone(messageId, roomId: roomId);
      if (isLiveBubble || _activeLiveSession?.messageId == messageId) {
        await stopLiveLocationShare(markEnded: false);
      }
    } finally {
      _deletingLiveMessageIds.remove(messageId);
    }
    _ref.read(chatRoomsProvider.notifier).refreshRooms();
  }

  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {
    if (_activeLiveSession?.messageId == messageId) {
      _deletingLiveMessageIds.add(messageId);
      try {
        await stopLiveLocationShare(markEnded: true);
      } finally {
        _deletingLiveMessageIds.remove(messageId);
      }
    }
    await _chatRepository.hideMessageForMe(messageId, roomId: roomId);
    if (roomId != null) {
      _ref.invalidate(chatMessagesProvider(roomId));
    }
    _ref.read(chatRoomsProvider.notifier).refreshRooms();
  }

  Future<void> forwardMessage(Message message, String roomId) async {
    // 1. Validasi Proteksi Penerusan dari Ruang Asal
    final sourceProtection = await _ref
        .read(forwardingProtectionRepositoryProvider)
        .getRoomState(message.roomId);
    if (sourceProtection.effective) {
      throw Exception('Pesan dari ruang obrolan ini dilindungi dari penerusan');
    }

    if (!_chatRepository.canForwardMessage(
      message,
      forwardingProtectionActive: sourceProtection.effective,
    )) {
      throw Exception('Tipe pesan ini tidak dapat diteruskan');
    }

    // 2. Ambil aturan pesan menghilang & tipe grup dari ruang tujuan
    final targetDisappearingMinutes = await _chatRepository
        .getRoomDisappearingMinutes(roomId);
    final targetIsGroup = await _chatRepository.isGroupRoom(roomId);

    // 3. Kirim pesan dengan mewarisi durasi auto-delete ruangan tujuan
    await sendMessage(
      roomId,
      message.content,
      mediaUrl: message.mediaUrl,
      type: message.type,
      autoDeleteMinutes: targetDisappearingMinutes > 0
          ? targetDisappearingMinutes
          : null,
      isGroup: targetIsGroup,
      isForwarded: true,
    );
  }

  @visibleForTesting
  static const String persistedLiveSessionKey =
      'mekaar_active_live_location_session_v1';

  StreamSubscription<loc.LocationData>? _liveLocationSub;
  Timer? _liveLocationTimer;
  LiveLocationSessionState? _activeLiveSession;
  final Set<String> _deletingLiveMessageIds = {};

  Future<void> _persistLiveSession(LiveLocationSessionState session) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        persistedLiveSessionKey,
        jsonEncode({
          'roomId': session.roomId,
          'messageId': session.messageId,
          'expiresAtMs': session.expiresAtUtc.toUtc().millisecondsSinceEpoch,
          'lastUpdatedAtMs':
              session.lastUpdatedAtUtc.toUtc().millisecondsSinceEpoch,
          'latitude': session.latitude,
          'longitude': session.longitude,
        }),
      );
    } catch (_) {}
  }

  Future<void> _clearPersistedLiveSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(persistedLiveSessionKey);
    } catch (_) {}
  }

  /// Membersihkan sesi lokasi live yatim (LK-05) bila proses aplikasi pengirim
  /// sebelumnya terbunuh (LMK) saat sesi live masih berjalan.
  Future<bool> cleanupOrphanedLiveSession() async {
    if (_activeLiveSession != null) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(persistedLiveSessionKey);
      if (raw == null || raw.isEmpty) return false;
      await prefs.remove(persistedLiveSessionKey);

      final decoded = jsonDecode(raw);
      if (decoded is! Map) return false;
      final messageId = decoded['messageId']?.toString();
      final expiresAtMs = (decoded['expiresAtMs'] as num?)?.toInt();
      final latitude = (decoded['latitude'] as num?)?.toDouble();
      final longitude = (decoded['longitude'] as num?)?.toDouble();
      if (messageId == null ||
          messageId.isEmpty ||
          expiresAtMs == null ||
          latitude == null ||
          longitude == null) {
        return false;
      }

      final expiresAtUtc = DateTime.fromMillisecondsSinceEpoch(
        expiresAtMs,
        isUtc: true,
      );
      if (!DateTime.now().toUtc().isBefore(expiresAtUtc)) {
        return false;
      }

      await endLiveLocationMessage(
        messageId: messageId,
        latitude: latitude,
        longitude: longitude,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  void setActiveLiveSessionForTesting(LiveLocationSessionState? session) {
    _activeLiveSession = session;
    try {
      _ref.read(activeLiveLocationProvider.notifier).state = session;
    } catch (_) {}
  }

  @visibleForTesting
  LiveLocationSessionState? get activeLiveSessionForTesting =>
      _activeLiveSession;

  /// Bagikan lokasi live (sukarela, bukan SOS) selama [durationMinutes].
  /// Memperbarui satu pesan lokasi tiap interval sampai waktu habis.
  Future<String> shareLiveLocation(String roomId, int durationMinutes) async {
    // Cancel existing active live location sharing if any
    await stopLiveLocationShare();

    final locData = await LocationService.getCurrentLocation();
    if (locData == null) {
      throw Exception('Lokasi tidak tersedia');
    }

    final startUtc = DateTime.now().toUtc();
    final endUtc = startUtc.add(Duration(minutes: durationMinutes));

    final isGroup = await _chatRepository.isGroupRoom(roomId);
    final message = await _chatRepository.sendMessage(
      roomId,
      LocationPayload.formatLive(
        lat: locData.latitude,
        lng: locData.longitude,
        expiresAtUtc: endUtc,
        updatedAtUtc: startUtc,
      ),
      type: MessageType.location,
      isGroup: isGroup,
    );

    _activeLiveSession = LiveLocationSessionState(
      roomId: roomId,
      messageId: message.id,
      expiresAtUtc: endUtc,
      lastUpdatedAtUtc: startUtc,
      latitude: locData.latitude,
      longitude: locData.longitude,
    );
    unawaited(_persistLiveSession(_activeLiveSession!));
    try {
      _ref.read(activeLiveLocationProvider.notifier).state = _activeLiveSession;
    } catch (_) {}

    // Throttle: update paling sering setiap 10 detik untuk menghindari
    // overload database dan menghemat baterai.
    DateTime? lastLocUpdate;
    _liveLocationSub = LocationService.getLocationStream().listen((data) async {
      if (_deletingLiveMessageIds.contains(message.id)) {
        return;
      }
      final nowUtc = DateTime.now().toUtc();
      if (nowUtc.isAfter(endUtc)) {
        await stopLiveLocationShare();
        return;
      }
      // Throttle check
      if (lastLocUpdate != null &&
          nowUtc.difference(lastLocUpdate!).inSeconds < 10) {
        return;
      }
      try {
        await _chatRepository.updateMessageContent(
          message.id,
          LocationPayload.formatLive(
            lat: data.latitude,
            lng: data.longitude,
            expiresAtUtc: endUtc,
            updatedAtUtc: nowUtc,
          ),
        );
        lastLocUpdate = nowUtc;
        _activeLiveSession = _activeLiveSession?.copyWith(
          lastUpdatedAtUtc: nowUtc,
          latitude: data.latitude,
          longitude: data.longitude,
        );
        if (_activeLiveSession != null) {
          unawaited(_persistLiveSession(_activeLiveSession!));
        }
        try {
          _ref.read(activeLiveLocationProvider.notifier).state =
              _activeLiveSession;
        } catch (_) {}
      } catch (_) {}
    });

    // Hentikan share saat waktu habis.
    _liveLocationTimer = Timer(Duration(minutes: durationMinutes), () {
      unawaited(stopLiveLocationShare().catchError((_) {}));
    });

    return message.id;
  }

  /// Membatalkan langganan lokasi live secara eksplisit dan menandai pesan berakhir.
  /// Bila [markEnded] aktif dan pembaruan server gagal (mis. flag Protokol v2 mati
  /// atau jaringan terputus), state sesi dipulihkan dan error dilempar ulang agar
  /// UI dapat menampilkan kegagalan secara jujur (tidak diam).
  Future<void> stopLiveLocationShare({bool markEnded = true}) async {
    final prevSession = _activeLiveSession;
    await _liveLocationSub?.cancel();
    _liveLocationSub = null;
    _liveLocationTimer?.cancel();
    _liveLocationTimer = null;

    if (markEnded && prevSession != null) {
      final nowUtc = DateTime.now().toUtc();
      try {
        await _chatRepository.updateMessageContent(
          prevSession.messageId,
          LocationPayload.formatLive(
            lat: prevSession.latitude,
            lng: prevSession.longitude,
            expiresAtUtc: nowUtc,
            updatedAtUtc: nowUtc,
          ),
        );
      } catch (_) {
        _activeLiveSession = prevSession;
        try {
          _ref.read(activeLiveLocationProvider.notifier).state = prevSession;
        } catch (_) {}
        rethrow;
      }
    }

    _activeLiveSession = null;
    try {
      _ref.read(activeLiveLocationProvider.notifier).state = null;
    } catch (_) {}
    unawaited(_clearPersistedLiveSession());
  }

  /// Menghentikan sesi lokasi live untuk [messageId] tertentu (termasuk pesan dari sesi lama).
  /// Error pembaruan server (mis. ruang v2 saat flag mati) tidak ditelan.
  Future<void> endLiveLocationMessage({
    required String messageId,
    required double latitude,
    required double longitude,
  }) async {
    if (_activeLiveSession?.messageId == messageId) {
      await stopLiveLocationShare(markEnded: true);
      return;
    }
    final nowUtc = DateTime.now().toUtc();
    await _chatRepository.updateMessageContent(
      messageId,
      LocationPayload.formatLive(
        lat: latitude,
        lng: longitude,
        expiresAtUtc: nowUtc,
        updatedAtUtc: nowUtc,
      ),
    );
    unawaited(_clearPersistedLiveSession());
  }

  Future<void> markRoomRead(String roomId) async {
    final now = DateTime.now().toUtc();
    unawaited(NotificationService.cancelMessageNotification(roomId));
    await LocalMessageDatabase.instance.saveRoomLocalLastReadAt(roomId, now);

    final publishReceipt = shouldPublishReadReceipt(
      _ref.read(readReceiptsProvider),
    );
    await _chatRepository.markRoomRead(
      roomId,
      publishReceipt: publishReceipt,
    );

    if (publishReceipt) {
      try {
        if (_ref.exists(otherParticipantLastReadProvider(roomId))) {
          _ref
              .read(otherParticipantLastReadProvider(roomId).notifier)
              .broadcastRead(now);
        }
      } catch (_) {}
    }

    _ref.read(chatRoomsProvider.notifier).refreshRooms();
  }

  Future<void> updateLastSeen() async {
    await _chatRepository.updateLastSeen();
  }

  bool canForward(Message message, {bool forwardingProtectionActive = false}) {
    return _chatRepository.canForwardMessage(
      message,
      forwardingProtectionActive: forwardingProtectionActive,
    );
  }

  bool canEdit(Message message, {required bool isGuardianRoom}) {
    return _chatRepository.canEditMessage(
      message,
      isGuardianRoom: isGuardianRoom,
    );
  }

  /// Kembalikan alasan pembatasan edit (Guardian, batas waktu, tipe pesan),
  /// atau null jika pengeditan diizinkan.
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
  }) {
    return _chatRepository.getEditRestrictionReason(
      message,
      isGuardianRoom: isGuardianRoom,
    );
  }

  Future<void> clearChatHistory(String roomId) async {
    if (_activeLiveSession?.roomId == roomId) {
      await stopLiveLocationShare(markEnded: true);
    }
    await _chatRepository.clearChatHistory(roomId);
    _ref.invalidate(chatCallsProvider(roomId));
    _ref.invalidate(chatMessagesProvider(roomId));
    _ref.read(chatRoomsProvider.notifier).refreshRooms();
  }

  Future<void> deleteChat(String roomId) async {
    if (_activeLiveSession?.roomId == roomId) {
      await stopLiveLocationShare(markEnded: true);
    }
    await _chatRepository.deleteChat(roomId);
    _ref.invalidate(chatCallsProvider(roomId));
    _ref.invalidate(chatMessagesProvider(roomId));
    _ref.read(chatRoomsProvider.notifier).refreshRooms();
  }
}

final chatActionsProvider = Provider<ChatActionsNotifier>((ref) {
  final repo = ref.watch(chatRepositoryProvider);
  final notifier = ChatActionsNotifier(repo, ref);
  ref.onDispose(() {
    notifier.stopLiveLocationShare(markEnded: false);
  });
  return notifier;
});

class PaginatedContactsState {
  final List<Map<String, dynamic>> items;
  final bool isLoading;
  final bool isLoadingMore;
  final bool hasMore;
  final String searchQuery;
  final int page;

  const PaginatedContactsState({
    this.items = const [],
    this.isLoading = false,
    this.isLoadingMore = false,
    this.hasMore = true,
    this.searchQuery = '',
    this.page = 0,
  });

  PaginatedContactsState copyWith({
    List<Map<String, dynamic>>? items,
    bool? isLoading,
    bool? isLoadingMore,
    bool? hasMore,
    String? searchQuery,
    int? page,
  }) {
    return PaginatedContactsState(
      items: items ?? this.items,
      isLoading: isLoading ?? this.isLoading,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      hasMore: hasMore ?? this.hasMore,
      searchQuery: searchQuery ?? this.searchQuery,
      page: page ?? this.page,
    );
  }
}

class PaginatedContactsNotifier extends StateNotifier<PaginatedContactsState> {
  final Ref _ref;
  static const int pageSize = 25;

  PaginatedContactsNotifier(this._ref) : super(const PaginatedContactsState()) {
    loadInitial();
  }

  Future<void> loadInitial({String? query}) async {
    final q = query ?? state.searchQuery;
    state = state.copyWith(
      isLoading: true,
      searchQuery: q,
      page: 0,
      hasMore: true,
    );

    try {
      final supabase = _ref.read(supabaseServiceProvider);
      final currentUserId = supabase.currentUserId;
      if (currentUserId == null) {
        state = state.copyWith(isLoading: false, items: [], hasMore: false);
        return;
      }

      var queryBuilder = supabase.client
          .from('public_profiles')
          .select('id, username, full_name, display_name, avatar_url')
          .neq('id', currentUserId);

      if (q.trim().isNotEmpty) {
        final filterTerm = '%${q.trim()}%';
        queryBuilder = queryBuilder.or(
          'username.ilike.$filterTerm,full_name.ilike.$filterTerm,display_name.ilike.$filterTerm',
        );
      }

      final resp = await queryBuilder
          .order('created_at', ascending: false)
          .range(0, pageSize - 1);

      final list = (resp as List).cast<Map<String, dynamic>>();
      state = state.copyWith(
        items: list,
        isLoading: false,
        hasMore: list.length >= pageSize,
        page: 1,
      );
    } catch (_) {
      state = state.copyWith(isLoading: false);
    }
  }

  Future<void> loadMore() async {
    if (state.isLoading || state.isLoadingMore || !state.hasMore) return;

    state = state.copyWith(isLoadingMore: true);
    try {
      final supabase = _ref.read(supabaseServiceProvider);
      final currentUserId = supabase.currentUserId;
      if (currentUserId == null) {
        state = state.copyWith(isLoadingMore: false, hasMore: false);
        return;
      }

      final from = state.page * pageSize;
      final to = from + pageSize - 1;

      var queryBuilder = supabase.client
          .from('public_profiles')
          .select('id, username, full_name, display_name, avatar_url')
          .neq('id', currentUserId);

      if (state.searchQuery.trim().isNotEmpty) {
        final filterTerm = '%${state.searchQuery.trim()}%';
        queryBuilder = queryBuilder.or(
          'username.ilike.$filterTerm,full_name.ilike.$filterTerm,display_name.ilike.$filterTerm',
        );
      }

      final resp = await queryBuilder
          .order('created_at', ascending: false)
          .range(from, to);

      final list = (resp as List).cast<Map<String, dynamic>>();
      final combined = [...state.items, ...list];

      state = state.copyWith(
        items: combined,
        isLoadingMore: false,
        hasMore: list.length >= pageSize,
        page: state.page + 1,
      );
    } catch (_) {
      state = state.copyWith(isLoadingMore: false);
    }
  }

  void search(String query) {
    loadInitial(query: query);
  }
}

final paginatedContactsProvider =
    StateNotifierProvider<PaginatedContactsNotifier, PaginatedContactsState>((
      ref,
    ) {
      return PaginatedContactsNotifier(ref);
    });

final contactsProvider = FutureProvider<List<Map<String, dynamic>>>((
  ref,
) async {
  final paginatedState = ref.watch(paginatedContactsProvider);
  if (paginatedState.items.isNotEmpty) {
    return paginatedState.items;
  }

  final supabase = ref.watch(supabaseServiceProvider);
  final currentUserId = supabase.currentUserId;
  if (currentUserId == null) return [];

  final resp = await supabase.client
      .from('public_profiles')
      .select('id, username, full_name, display_name, avatar_url')
      .neq('id', currentUserId)
      .limit(50);

  return (resp as List).cast<Map<String, dynamic>>();
});
