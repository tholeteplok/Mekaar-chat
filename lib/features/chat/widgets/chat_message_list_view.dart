import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/call_history_presenter.dart';
import '../../../core/utils/group_resend_marker_resolver.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/scroll_to_bottom_button.dart';
import '../../../core/widgets/chat_bubble.dart';
import '../../../core/widgets/chat_date_separator.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../data/models/call_model.dart';
import '../../../data/models/location_payload.dart';
import '../../../data/models/message_model.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../../data/repositories/forwarding_protection_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../../settings/providers/privacy_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/e2ee_room_status_provider.dart';
import '../providers/forwarding_protection_provider.dart';
import '../utils/chat_key_registry.dart';
import '../providers/private_vault_provider.dart';
import 'call_history_bubble.dart';
import 'chat_floating_reaction_pill.dart';
import 'message_flash.dart';
import 'chat_swipe_action_wrapper.dart';
import 'chat_unread_divider.dart';

/// Jenis entri tampilan dalam daftar obrolan.
enum ChatItemKind { message, mediaAlbum, call, dateSeparator, unreadDivider }

/// Model pembungkus entri daftar obrolan untuk rendering performan O(N).
class ChatItemEntry {
  final ChatItemKind kind;
  final Message? message;
  final List<Message>? albumMessages;
  final CallModel? call;
  final DateTime? date;
  final int? unreadCount;

  const ChatItemEntry.message(this.message)
    : kind = ChatItemKind.message,
      albumMessages = null,
      unreadCount = null,
      call = null,
      date = null;

  const ChatItemEntry.mediaAlbum(this.albumMessages)
    : kind = ChatItemKind.mediaAlbum,
      message = null,
      unreadCount = null,
      call = null,
      date = null;

  const ChatItemEntry.call(this.call)
    : kind = ChatItemKind.call,
      albumMessages = null,
      unreadCount = null,
      message = null,
      date = null;

  const ChatItemEntry.dateSeparator(this.date)
    : kind = ChatItemKind.dateSeparator,
      albumMessages = null,
      unreadCount = null,
      message = null,
      call = null;

  const ChatItemEntry.unreadDivider(this.unreadCount, DateTime anchor)
    : kind = ChatItemKind.unreadDivider,
      albumMessages = null,
      message = null,
      call = null,
      date = anchor;

  DateTime get timestamp {
    if (kind == ChatItemKind.message) return message!.createdAt;
    if (kind == ChatItemKind.mediaAlbum) return albumMessages!.last.createdAt;
    if (kind == ChatItemKind.call) return call!.createdAt;
    return date ?? DateTime.now();
  }
}

/// Posisi pengelompokan pesan berurutan dari pengirim yang sama dalam satu klaster waktu.
class MessageGroupPosition {
  final bool isGroupedWithPrevious;
  final bool isGroupedWithNext;

  const MessageGroupPosition({
    required this.isGroupedWithPrevious,
    required this.isGroupedWithNext,
  });

  bool get showSenderName => !isGroupedWithPrevious;
  bool get showAvatar => !isGroupedWithNext;
}

/// Menentukan posisi grouping pesan pada [entries] terurut **terbalik**
/// (`index + 1` = pesan lebih lama di atas, `index - 1` = pesan lebih baru di bawah).
MessageGroupPosition resolveMessageGroupPosition(
  List<ChatItemEntry> entries,
  int index, {
  Duration maxClusterGap = const Duration(minutes: 5),
}) {
  if (index < 0 || index >= entries.length) {
    return const MessageGroupPosition(
      isGroupedWithPrevious: false,
      isGroupedWithNext: false,
    );
  }
  final current = entries[index];
  if (current.kind != ChatItemKind.message || current.message == null) {
    return const MessageGroupPosition(
      isGroupedWithPrevious: false,
      isGroupedWithNext: false,
    );
  }
  final currentMsg = current.message!;

  bool canGroupWith(ChatItemEntry other) {
    if (other.kind != ChatItemKind.message || other.message == null) {
      return false;
    }
    final otherMsg = other.message!;
    if (otherMsg.senderId != currentMsg.senderId) return false;
    if (otherMsg.type == MessageType.system ||
        currentMsg.type == MessageType.system) {
      return false;
    }
    return currentMsg.createdAt.difference(otherMsg.createdAt).abs() <=
        maxClusterGap;
  }

  final hasOlderSameSender =
      index + 1 < entries.length && canGroupWith(entries[index + 1]);
  final hasNewerSameSender =
      index - 1 >= 0 && canGroupWith(entries[index - 1]);

  return MessageGroupPosition(
    isGroupedWithPrevious: hasOlderSameSender,
    isGroupedWithNext: hasNewerSameSender,
  );
}

/// Mode tampilan daftar pesan (murni, stale-while-revalidate).
enum ChatMessagesUiMode { data, error, loading }

/// Menentukan mode UI daftar pesan berdasarkan status stream.
ChatMessagesUiMode chatMessagesUiMode(AsyncValue<List<Message>> stream) {
  if (stream.hasValue) return ChatMessagesUiMode.data;
  if (stream.hasError) return ChatMessagesUiMode.error;
  return ChatMessagesUiMode.loading;
}

/// Menghitung padding bawah daftar pesan berdasarkan tinggi aktual [ChatBottomArea] (B5).
double computeChatListBottomPadding({
  required double systemBottomInset,
  required double measuredBottomAreaHeight,
}) {
  return systemBottomInset + measuredBottomAreaHeight + MekaarSpacing.md;
}

/// Menghitung offset bawah tombol [ScrollToBottomButton] berdasarkan tinggi aktual [ChatBottomArea] (B5).
double computeChatFabBottomOffset({
  required double systemBottomInset,
  required double measuredBottomAreaHeight,
}) {
  return systemBottomInset + measuredBottomAreaHeight + MekaarSpacing.sm;
}

/// Widget feed pesan tengah untuk layar obrolan.
///
/// Mengisolasi:
/// 1. ListView.builder (reverse: true) dengan dynamic padding bottom (IME + emoji panel).
/// 2. Penyusunan entri dan pemisah tanggal cerdas (buildItemEntries).
/// 3. Routing lazy bubble: ChatDateSeparator, CallHistoryBubble, ChatBubble.
/// 4. Overlay tombol floating reaksi pesan terpilih (ChatFloatingReactionPill).
/// 5. Tombol scroll ke bawah dengan indikator pesan baru (ScrollToBottomButton).
/// 6. Penanganan state kosong, pencarian kosong, banner offline, dan error resolver.
class ChatMessageListView extends ConsumerStatefulWidget {
  final String chatId;
  final bool isGroup;
  final bool isGuardian;
  final double topAreaHeight;
  final String searchQuery;
  final ScrollController scrollController;
  final bool isEmojiPickerOpen;
  final ValueListenable<double>? bottomAreaHeightListenable;
  final ValueListenable<bool>? isJumpingListenable;
  final Set<String> hiddenCallIds;
  final DateTime? otherLastRead;
  final Set<String> selectedMessageIds;
  final Set<String> selectedCallIds;
  final String? reactionAnchorMessageId;
  final Map<String, String> participantNames;
  final Map<String, String?> participantAvatars;
  final ValueNotifier<bool> showScrollButton;
  final ValueNotifier<int> newMessageCount;
  final VoidCallback onScrollToBottom;
  final void Function(String messageId) onToggleMessageSelection;
  final void Function(String messageId) onMessageLongPress;
  final void Function(String callId) onToggleCallSelection;
  final void Function(String callId) onCallLongPress;
  final void Function(String callType) onInitiateCall;
  final void Function(CallModel call) onDeleteSingleCall;
  final void Function(Message msg) onDeleteMessage;
  final void Function(Message msg) onUnsendMessage;
  final void Function(Message? replyMsg) onReplyMessage;
  final void Function(Message msg) onForwardMessage;
  final void Function(Message msg, String emoji) onReactToMessage;
  final void Function(Message msg) onSaveToVault;
  final String Function(Message? msg) getSenderDisplayName;
  final ValueListenable<String?>? flashIdListenable;
  final void Function(String messageId)? onReplyTap;
  final DateTime? entryLastReadAt;
  final String? currentUserId;
  final bool isFilterMode;
  final bool isLoadingOlderMessages;
  final void Function(String senderId)? onSenderTap;
  final Function(Message)? onRequestResend;
  final Function(Message originalMessage)? onApproveResend;
  final Set<String> inFlightResendRequestIds;
  final Object? keyRegistryScope;

  const ChatMessageListView({
    super.key,
    required this.chatId,
    required this.isGroup,
    required this.isGuardian,
    required this.topAreaHeight,
    required this.searchQuery,
    required this.scrollController,
    this.isEmojiPickerOpen = false,
    this.bottomAreaHeightListenable,
    this.isJumpingListenable,
    required this.hiddenCallIds,
    required this.otherLastRead,
    required this.selectedMessageIds,
    required this.selectedCallIds,
    required this.reactionAnchorMessageId,
    required this.participantNames,
    this.participantAvatars = const {},
    required this.showScrollButton,
    required this.newMessageCount,
    required this.onScrollToBottom,
    required this.onToggleMessageSelection,
    required this.onMessageLongPress,
    required this.onToggleCallSelection,
    required this.onCallLongPress,
    required this.onInitiateCall,
    required this.onDeleteSingleCall,
    required this.onDeleteMessage,
    required this.onUnsendMessage,
    required this.onReplyMessage,
    required this.onForwardMessage,
    required this.onReactToMessage,
    required this.onSaveToVault,
    required this.getSenderDisplayName,
    this.flashIdListenable,
    this.onReplyTap,
    this.entryLastReadAt,
    this.currentUserId,
    this.isFilterMode = false,
    this.isLoadingOlderMessages = false,
    this.onSenderTap,
    this.onRequestResend,
    this.onApproveResend,
    this.inFlightResendRequestIds = const {},
    this.keyRegistryScope,
  });

  /// Buat daftar data entri secara cepat (O(N) data pointer tanpa alokasi widget eager).
  static List<ChatItemEntry> buildItemEntries(
    List<Message> messages,
    List<CallModel> calls, {
    DateTime? entryLastReadAt,
    String? currentUserId,
    bool isGroup = false,
  }) {
    final visibleMessages = messages
        .where(
          (m) =>
              !GroupResendMarkerResolver.isResendRequestMessage(m) &&
              !GroupResendMarkerResolver.isFulfilledPermanentControlSentinel(
                message: m,
                messages: messages,
              ),
        )
        .toList();

    final combinedRaw = <ChatItemEntry>[];
    for (final m in visibleMessages) {
      combinedRaw.add(ChatItemEntry.message(m));
    }
    for (final c in calls) {
      combinedRaw.add(ChatItemEntry.call(c));
    }

    // Urutkan berdasarkan timestamp descending (terbaru di index 0 karena reverse: true pada ListView)
    combinedRaw.sort((a, b) => b.timestamp.compareTo(a.timestamp));

    // Kelompokkan foto berurutan dengan album_id + senderId + tanggal lokal yang sama
    final groupedRaw = <ChatItemEntry>[];
    var idx = 0;
    while (idx < combinedRaw.length) {
      final current = combinedRaw[idx];
      final currentMsg = current.message;
      final albumId = (current.kind == ChatItemKind.message &&
              currentMsg != null &&
              currentMsg.type == MessageType.image &&
              !currentMsg.isDeleted &&
              !currentMsg.isViewOnce &&
              !isStickerOrGifMessage(currentMsg))
          ? parseMediaAlbumId(currentMsg)
          : null;

      if (albumId == null) {
        groupedRaw.add(current);
        idx++;
        continue;
      }

      final currentLocal = currentMsg!.createdAt.toLocal();
      final currentDay = DateTime(
        currentLocal.year,
        currentLocal.month,
        currentLocal.day,
      );
      final run = <Message>[currentMsg];
      var nextIdx = idx + 1;
      while (nextIdx < combinedRaw.length) {
        final nextEntry = combinedRaw[nextIdx];
        final nextMsg = nextEntry.message;
        if (nextEntry.kind != ChatItemKind.message ||
            nextMsg == null ||
            nextMsg.type != MessageType.image ||
            nextMsg.isDeleted ||
            nextMsg.isViewOnce ||
            isStickerOrGifMessage(nextMsg) ||
            nextMsg.senderId != currentMsg.senderId) {
          break;
        }
        final nextAlbumId = parseMediaAlbumId(nextMsg);
        if (nextAlbumId != albumId) break;
        final nextLocal = nextMsg.createdAt.toLocal();
        final nextDay = DateTime(
          nextLocal.year,
          nextLocal.month,
          nextLocal.day,
        );
        if (nextDay != currentDay) break;

        run.add(nextMsg);
        nextIdx++;
      }

      if (run.length >= 2) {
        // Balik urutan agar tile 0 adalah foto pertama yang dikirim (oldest -> newest)
        groupedRaw.add(ChatItemEntry.mediaAlbum(run.reversed.toList()));
      } else {
        groupedRaw.add(current);
      }
      idx = nextIdx;
    }

    // Sisipkan pemisah tanggal
    final entries = <ChatItemEntry>[];
    for (var i = 0; i < groupedRaw.length; i++) {
      final item = groupedRaw[i];
      entries.add(item);

      final localCreatedAt = item.timestamp.toLocal();
      final itemDate = DateTime(
        localCreatedAt.year,
        localCreatedAt.month,
        localCreatedAt.day,
      );

      final isLastItem = i == groupedRaw.length - 1;
      if (isLastItem) {
        entries.add(ChatItemEntry.dateSeparator(localCreatedAt));
      } else {
        final nextLocalCreatedAt = groupedRaw[i + 1].timestamp.toLocal();
        final nextItemDate = DateTime(
          nextLocalCreatedAt.year,
          nextLocalCreatedAt.month,
          nextLocalCreatedAt.day,
        );
        if (itemDate != nextItemDate) {
          entries.add(ChatItemEntry.dateSeparator(localCreatedAt));
        }
      }
    }
    if (entryLastReadAt != null && currentUserId != null) {
      final lastReadUtc = entryLastReadAt.toUtc();
      final unreadIncoming = visibleMessages
          .where(
            (m) =>
                m.senderId != currentUserId &&
                !m.isDeleted &&
                !m.isSilentDeleted &&
                !m.isControlEvent &&
                m.createdAt.toUtc().isAfter(lastReadUtc),
          )
          .toList();

      if (unreadIncoming.isNotEmpty) {
        final count = unreadIncoming.length;
        unreadIncoming.sort((a, b) => a.createdAt.compareTo(b.createdAt));
        final oldestUnread = unreadIncoming.first;

        final unreadIdx = entries.indexWhere(
          (e) =>
              (e.kind == ChatItemKind.message &&
                  e.message?.id == oldestUnread.id) ||
              (e.kind == ChatItemKind.mediaAlbum &&
                  (e.albumMessages?.any((m) => m.id == oldestUnread.id) ??
                      false)),
        );

        if (unreadIdx != -1) {
          entries.insert(
            unreadIdx + 1,
            ChatItemEntry.unreadDivider(count, oldestUnread.createdAt),
          );
        }
      }
    }

    return entries;
  }

  @override
  ConsumerState<ChatMessageListView> createState() =>
      _ChatMessageListViewState();
}

class _ChatMessageListViewState extends ConsumerState<ChatMessageListView> {
  static final ValueNotifier<double> _zeroBottomAreaHeight =
      ValueNotifier<double>(0.0);

  final Set<String> _initialMessageIds = <String>{};
  bool _hasRecordedInitialBatch = false;

  int? _cachedEntriesSignature;
  List<ChatItemEntry> _cachedItemEntries = const [];
  Map<String, Message> _cachedMessageMap = const {};
  Map<String, GroupResendMarkerState> _cachedResendMarkers = const {};

  int _computeEntriesSignature({
    required List<Message> messages,
    required List<CallModel> calls,
    required List<Message> rawMessages,
    required String searchQuery,
    required bool isFilterMode,
    required bool isGroup,
    required Set<String> inFlightResendRequestIds,
    required DateTime? entryLastReadAt,
    required String? currentUserId,
  }) {
    return Object.hash(
      searchQuery,
      isFilterMode,
      isGroup,
      Object.hashAllUnordered(inFlightResendRequestIds),
      entryLastReadAt?.toUtc().millisecondsSinceEpoch,
      currentUserId,
      messages.length,
      messages.isEmpty ? null : messages.first.id,
      messages.isEmpty ? null : messages.last.id,
      messages.isEmpty ? null : messages.last.updatedAt.millisecondsSinceEpoch,
      calls.length,
      calls.isEmpty ? null : calls.last.id,
      calls.isEmpty ? null : calls.last.status,
      rawMessages.length,
      Object.hashAll(
        rawMessages.map(
          (m) => Object.hash(
            m.id,
            m.content.hashCode,
            m.replyToId,
            m.isDeleted,
            m.isSilentDeleted,
            m.isSending,
          ),
        ),
      ),
      Object.hashAll(
        messages.map(
          (m) => Object.hash(
            m.id,
            m.updatedAt.millisecondsSinceEpoch,
            m.isDeleted,
            m.isOpened,
            m.isSending,
            m.reactions.length,
          ),
        ),
      ),
    );
  }

  bool get isSelectionMode =>
      widget.selectedMessageIds.isNotEmpty || widget.selectedCallIds.isNotEmpty;

  GlobalKey _keyForMessage(String messageId) {
    final scope = widget.keyRegistryScope;
    if (scope != null) {
      return ChatKeyRegistry.getKeyForScope(scope, messageId);
    }
    return ChatKeyRegistry.getKey(messageId);
  }

  @override
  void dispose() {
    final scope = widget.keyRegistryScope;
    if (scope != null) {
      ChatKeyRegistry.clearScope(scope);
    } else {
      ChatKeyRegistry.clear();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chatId = widget.chatId;
    final topAreaHeight = widget.topAreaHeight;
    final searchQuery = widget.searchQuery;
    final scrollController = widget.scrollController;
    final hiddenCallIds = widget.hiddenCallIds;
    final bottomHeightListenable =
        widget.bottomAreaHeightListenable ?? _zeroBottomAreaHeight;
    final activeUploads = ref.watch(activeMediaUploadsProvider(chatId));
    final showScrollButton = widget.showScrollButton;
    final newMessageCount = widget.newMessageCount;
    final onScrollToBottom = widget.onScrollToBottom;
    final entryLastReadAt = widget.entryLastReadAt;
    final isFilterMode = widget.isFilterMode;

    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ?? const ChatThemePreference();
    final roomThemeSpec = ChatPresetResolver.getRoomThemeSpec(
      chatPref,
      context,
    );
    final messagesStream = ref.watch(chatMessagesProvider(chatId));
    final reconnecting =
        ref.watch(chatReconnectingProvider(chatId)).valueOrNull ?? false;
    final forwardingProtectionAsync = ref.watch(
      roomForwardingProtectionProvider(chatId),
    );
    final forwardingProtection = forwardingProtectionAsync.valueOrNull;

    final readReceiptsEnabled = ref.watch(readReceiptsProvider);
    final reactiveOtherLastRead = widget.isGroup
        ? null
        : (ref.watch(otherParticipantLastReadProvider(chatId)) ??
            widget.otherLastRead);
    final currentUserId = ref.read(authProvider).user?.id;
    final actions = ref.read(chatActionsProvider);

    return Stack(
      fit: StackFit.expand,
      children: [
        // Feed Pesan Kolom Utama
        Column(
          children: [
            SizedBox(height: topAreaHeight),
            Expanded(
              child: Column(
                children: [
                  // Banner Stale-while-revalidate saat reconnecting
                  if (messagesStream.hasValue && reconnecting)
                    MekaarBanner.reconnecting(),
                  Expanded(
                    child: Builder(
                      builder: (context) {
                        switch (chatMessagesUiMode(messagesStream)) {
                          case ChatMessagesUiMode.data:
                            final rawDbMessages = messagesStream.valueOrNull!;
                            final nowUtc = DateTime.now().toUtc();
                            final activeDbMessages = rawDbMessages.where((m) {
                              if (m.autoDeleteAt != null &&
                                  m.autoDeleteAt!.isBefore(nowUtc)) {
                                return false;
                              }
                              return true;
                            }).toList();
                            final pendingMessages = ref.watch(
                              pendingMessagesProvider(chatId),
                            );
                            final callsAsync = ref.watch(
                              chatCallsProvider(chatId),
                            );
                            final rawCallsUnfiltered =
                                callsAsync.valueOrNull ?? const [];
                            final rawCalls = hiddenCallIds.isEmpty
                                ? rawCallsUnfiltered
                                : rawCallsUnfiltered
                                      .where(
                                        (c) => !hiddenCallIds.contains(c.id),
                                      )
                                      .toList();
                            final dbIds = {
                              for (var m in activeDbMessages) m.id,
                            };
                            final activePending = pendingMessages
                                .where(
                                  (p) =>
                                      !dbIds.contains(p.id) &&
                                      (p.autoDeleteAt == null ||
                                          p.autoDeleteAt!.isAfter(nowUtc)),
                                )
                                .toList();
                            final pendingHidden = ref.watch(
                              pendingHiddenMessagesProvider(chatId),
                            );
                            final rawMessages =
                                [...activeDbMessages, ...activePending]
                                    .where((m) => !pendingHidden.contains(m.id))
                                    .toList();

                            // Catat ID pesan batch inisial saat room pertama kali terbuka
                            // agar riwayat obrolan tidak memicu animasi entrance (flicker-free)
                            if (!_hasRecordedInitialBatch &&
                                rawMessages.isNotEmpty) {
                              _initialMessageIds.addAll(
                                rawMessages.map((m) => m.id),
                              );
                              _hasRecordedInitialBatch = true;
                            }

                            final visibleRawMessages = rawMessages
                                .where(
                                  (m) =>
                                      !GroupResendMarkerResolver
                                          .isResendRequestMessage(m) &&
                                      !GroupResendMarkerResolver
                                          .isFulfilledPermanentControlSentinel(
                                            message: m,
                                            messages: rawMessages,
                                          ),
                                )
                                .toList();

                            // Clean Slate: Jika tidak ada pesan aktif yang terbaca di room (misal setelah instal ulang),
                            // jangan tampilkan log panggilan lama sebagai orphan bubble agar kanvas obrolan benar-benar bersih murni.
                            final effectiveCalls = visibleRawMessages.isEmpty
                                ? const <CallModel>[]
                                : rawCalls;

                            if (visibleRawMessages.isEmpty &&
                                effectiveCalls.isEmpty) {
                              return const MekaarStateView(
                                pose: MikaPose.sleep,
                                title: 'Belum Ada Pesan',
                                message:
                                    'Belum ada pesan atau panggilan. Mulai percakapan pertama!',
                              );
                            }

                            final messages =
                                (searchQuery.isEmpty || !isFilterMode)
                                ? rawMessages
                                : rawMessages.where((m) {
                                    final text = m.searchableText;
                                    if (text == null) return false;
                                    return text.toLowerCase().contains(
                                      searchQuery.toLowerCase(),
                                    );
                                  }).toList();

                            final calls = (searchQuery.isEmpty || !isFilterMode)
                                ? effectiveCalls
                                : effectiveCalls
                                      .where((c) {
                                        final q = searchQuery.toLowerCase();
                                        final presented =
                                            CallHistoryPresenter.resolve(
                                              c,
                                              isOutgoing:
                                                  c.callerId == currentUserId,
                                            );
                                        return c.callType.toLowerCase().contains(
                                              q,
                                            ) ||
                                            presented.typeLabel
                                                .toLowerCase()
                                                .contains(q) ||
                                            presented.statusLabel
                                                .toLowerCase()
                                                .contains(q);
                                      })
                                      .toList();

                            if (isFilterMode &&
                                messages.isEmpty &&
                                calls.isEmpty) {
                              return MekaarStateView(
                                pose: MikaPose.confused,
                                title: 'Tidak Ditemukan',
                                message:
                                    'Tidak ada pesan atau panggilan yang cocok dengan "$searchQuery".',
                              );
                            }

                            final sig = _computeEntriesSignature(
                              messages: messages,
                              calls: calls,
                              rawMessages: rawMessages,
                              searchQuery: searchQuery,
                              isFilterMode: isFilterMode,
                              isGroup: widget.isGroup,
                              inFlightResendRequestIds:
                                  widget.inFlightResendRequestIds,
                              entryLastReadAt: entryLastReadAt,
                              currentUserId: currentUserId,
                            );

                            if (_cachedEntriesSignature != sig) {
                              _cachedItemEntries =
                                  ChatMessageListView.buildItemEntries(
                                    messages,
                                    calls,
                                    entryLastReadAt: entryLastReadAt,
                                    currentUserId: currentUserId,
                                    isGroup: widget.isGroup,
                                  );
                              _cachedMessageMap = {
                                for (var m in rawMessages) m.id: m,
                              };
                              _cachedResendMarkers =
                                  GroupResendMarkerResolver.resolve(
                                    messages: rawMessages,
                                    currentUserId: currentUserId,
                                    isGroup: widget.isGroup,
                                    inFlightRequestedMessageIds:
                                        widget.inFlightResendRequestIds,
                                  );
                              _cachedEntriesSignature = sig;
                            }

                            final itemEntries = _cachedItemEntries;
                            final messageMap = _cachedMessageMap;
                            final resendMarkers = _cachedResendMarkers;

                            return ValueListenableBuilder<double>(
                              valueListenable: bottomHeightListenable,
                              builder: (listCtx, measuredBottomHeight, _) {
                                final keyboardHeight = MediaQuery.viewInsetsOf(
                                  listCtx,
                                ).bottom;
                                final bottomPad = MediaQuery.viewPaddingOf(
                                  listCtx,
                                ).bottom;
                                return ListView.builder(
                                  controller: scrollController,
                                  keyboardDismissBehavior:
                                      ScrollViewKeyboardDismissBehavior.manual,
                                  reverse: true,
                                  padding: EdgeInsets.only(
                                    top: 8,
                                    bottom: computeChatListBottomPadding(
                                      systemBottomInset: math.max(
                                        keyboardHeight,
                                        bottomPad,
                                      ),
                                      measuredBottomAreaHeight:
                                          measuredBottomHeight,
                                    ) +
                                        (activeUploads.isEmpty
                                            ? 0.0
                                            : activeUploads.length * 52.0),
                                  ),
                                  itemCount: itemEntries.length +
                                      (widget.isLoadingOlderMessages ? 1 : 0),
                                  itemBuilder: (context, index) {
                                    if (widget.isLoadingOlderMessages &&
                                        index == itemEntries.length) {
                                      return Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: MekaarSpacing.md,
                                        ),
                                        child: Center(
                                          child: SizedBox(
                                            width: 20,
                                            height: 20,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color:
                                                  roomThemeSpec.primaryAccentColor,
                                            ),
                                          ),
                                        ),
                                      );
                                    }
                                    return _buildLazyMessageItem(
                                      context: context,
                                      ref: ref,
                                      entry: itemEntries[index],
                                      groupPosition:
                                          resolveMessageGroupPosition(
                                            itemEntries,
                                            index,
                                          ),
                                      currentUserId: currentUserId,
                                      actions: actions,
                                      messageMap: messageMap,
                                      resendMarkers: resendMarkers,
                                      forwardingProtection:
                                          forwardingProtection,
                                      roomThemeSpec: roomThemeSpec,
                                      showReadReceipts: readReceiptsEnabled,
                                      otherLastRead: reactiveOtherLastRead,
                                    );
                                  },
                                );
                              },
                            );

                          case ChatMessagesUiMode.error:
                            final isRealtimeErr = ErrorResolver.isRealtimeError(
                              messagesStream.error,
                            );
                            final isOfflineErr =
                                ErrorResolver.isNetworkError(
                                  messagesStream.error,
                                ) &&
                                !isRealtimeErr;
                            return MekaarStateView(
                              pose: isOfflineErr || isRealtimeErr
                                  ? MikaPose.confused
                                  : ErrorResolver.resolvePose(
                                      messagesStream.error,
                                    ),
                              title: isRealtimeErr
                                  ? 'Koneksi Server Terganggu'
                                  : (isOfflineErr
                                      ? 'Mode Offline'
                                      : 'Gagal Memuat'),
                              message: isOfflineErr
                                  ? 'Tidak ada koneksi internet dan belum ada riwayat obrolan tersimpan untuk obrolan ini.'
                                  : ErrorResolver.resolve(messagesStream.error),
                              actionLabel: 'Coba Lagi',
                              onAction: () =>
                                  ref.invalidate(chatMessagesProvider(chatId)),
                              icon: isRealtimeErr
                                  ? SolarIconsOutline.restart
                                  : (isOfflineErr
                                      ? SolarIconsOutline.cloudCross
                                      : SolarIconsOutline.refresh),
                            );

                          case ChatMessagesUiMode.loading:
                            return const MekaarStateView(
                              pose: MikaPose.neutral,
                              title: 'Memuat',
                              message: 'Memuat pesan...',
                            );
                        }
                      },
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),

        // Indikator progres halus saat jump jauh multi-langkah (C6)
        if (widget.isJumpingListenable != null)
          Positioned(
            top: topAreaHeight + MekaarSpacing.sm,
            left: 0,
            right: 0,
            child: ValueListenableBuilder<bool>(
              valueListenable: widget.isJumpingListenable!,
              builder: (ctx, isJumping, _) {
                if (!isJumping) return const SizedBox.shrink();
                return Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: MekaarSpacing.md,
                      vertical: MekaarSpacing.xs,
                    ),
                    decoration: BoxDecoration(
                      color: MekaarColors.surfaceOf(ctx).withValues(alpha: 0.94),
                      borderRadius: BorderRadius.circular(MekaarRadius.pill),
                      border: Border.all(
                        color: MekaarColors.borderOf(ctx).withValues(alpha: 0.25),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: roomThemeSpec.primaryAccentColor,
                          ),
                        ),
                        const SizedBox(width: MekaarSpacing.sm),
                        Text(
                          'Menuju pesan…',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: MekaarColors.textPrimaryOf(ctx),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),

        // Strip progres unggahan media aktif dengan tombol Batal per berkas (C4)
        if (activeUploads.isNotEmpty)
          Positioned(
            left: MekaarSpacing.md,
            right: MekaarSpacing.md,
            bottom: 0,
            child: ValueListenableBuilder<double>(
              valueListenable: bottomHeightListenable,
              builder: (uploadCtx, measuredBottomHeight, _) {
                final bottomInset = math.max(
                  MediaQuery.viewInsetsOf(uploadCtx).bottom,
                  MediaQuery.viewPaddingOf(uploadCtx).bottom,
                );
                return Padding(
                  padding: EdgeInsets.only(
                    bottom: computeChatFabBottomOffset(
                      systemBottomInset: bottomInset,
                      measuredBottomAreaHeight: measuredBottomHeight,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: activeUploads.map((upload) {
                      return Container(
                        margin: const EdgeInsets.only(top: MekaarSpacing.xs),
                        padding: const EdgeInsets.symmetric(
                          horizontal: MekaarSpacing.md,
                          vertical: MekaarSpacing.xs,
                        ),
                        decoration: BoxDecoration(
                          color: MekaarColors.surfaceOf(uploadCtx),
                          borderRadius: BorderRadius.circular(MekaarRadius.md),
                          border: Border.all(
                            color: MekaarColors.borderOf(
                              uploadCtx,
                            ).withValues(alpha: 0.25),
                          ),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: roomThemeSpec.primaryAccentColor,
                              ),
                            ),
                            const SizedBox(width: MekaarSpacing.sm),
                            Expanded(
                              child: Text(
                                'Mengunggah ${upload.fileName}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: MekaarColors.textPrimaryOf(uploadCtx),
                                ),
                              ),
                            ),
                            Semantics(
                              button: true,
                              excludeSemantics: true,
                              label: 'Batalkan unggahan ${upload.fileName}',
                              onTap: upload.cancelToken.cancel,
                              child: TextButton(
                                onPressed: upload.cancelToken.cancel,
                                child: const Text('Batal'),
                              ),
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                );
              },
            ),
          ),

        // Scroll to Bottom Button Overlay (terisolasi dari rebuild list saat keyboard bergerak)
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: ValueListenableBuilder<double>(
            valueListenable: bottomHeightListenable,
            builder: (buttonCtx, measuredBottomHeight, _) {
              final bottomInset = math.max(
                MediaQuery.viewInsetsOf(buttonCtx).bottom,
                MediaQuery.viewPaddingOf(buttonCtx).bottom,
              );
              return Padding(
                padding: EdgeInsets.only(
                  bottom: computeChatFabBottomOffset(
                    systemBottomInset: bottomInset,
                    measuredBottomAreaHeight: measuredBottomHeight,
                  ),
                ),
                child: Center(
                  child: ValueListenableBuilder<bool>(
                    valueListenable: showScrollButton,
                    builder: (context, showButton, _) {
                      return ValueListenableBuilder<int>(
                        valueListenable: newMessageCount,
                        builder: (context, newCount, _) {
                          return ScrollToBottomButton(
                            visible: showButton,
                            newMessageCount: newCount,
                            accentColor: roomThemeSpec.primaryAccentColor,
                            iconColor: roomThemeSpec.iconColor,
                            onTap: () {
                              onScrollToBottom();
                              newMessageCount.value = 0;
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  /// Bangun widget pesan individual secara lazy pada index viewport yang sedang aktif.
  Widget _buildLazyMessageItem({
    required BuildContext context,
    required WidgetRef ref,
    required ChatItemEntry entry,
    required MessageGroupPosition groupPosition,
    required String? currentUserId,
    required ChatActionsNotifier actions,
    required Map<String, Message> messageMap,
    required Map<String, GroupResendMarkerState> resendMarkers,
    RoomForwardingProtection? forwardingProtection,
    ChatRoomThemeSpec? roomThemeSpec,
    bool showReadReceipts = true,
    DateTime? otherLastRead,
  }) {
    if (entry.kind == ChatItemKind.dateSeparator) {
      return ChatDateSeparator(
        date: entry.date!,
        accentColor: roomThemeSpec?.secondaryAccentColor,
        textColor: roomThemeSpec?.textColor,
        isComic: roomThemeSpec?.isComic ?? false,
        isMecha: roomThemeSpec?.isMecha ?? false,
        isPixel: roomThemeSpec?.isPixel ?? false,
        isNeuro: roomThemeSpec?.isNeuro ?? false,
        isCandy: roomThemeSpec?.isCandy ?? false,
        isEco: roomThemeSpec?.isEco ?? false,
      );
    }

    if (entry.kind == ChatItemKind.unreadDivider) {
      return ChatUnreadDivider(
        count: entry.unreadCount ?? 1,
        accentColor: roomThemeSpec?.primaryAccentColor,
        isComic: roomThemeSpec?.isComic ?? false,
        isMecha: roomThemeSpec?.isMecha ?? false,
        isPixel: roomThemeSpec?.isPixel ?? false,
        isNeuro: roomThemeSpec?.isNeuro ?? false,
        isCandy: roomThemeSpec?.isCandy ?? false,
        isEco: roomThemeSpec?.isEco ?? false,
      );
    }

    if (entry.kind == ChatItemKind.call) {
      final call = entry.call!;
      final isMe = call.callerId == currentUserId;
      final otherUserId = isMe ? call.receiverId : call.callerId;
      final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
        ref,
        roomId: widget.chatId,
        otherUserId: otherUserId,
      );
      final isVaultedOrUnknown = !vaultTri.isKnown || vaultTri.isVaulted;
      final isSelected = widget.selectedCallIds.contains(call.id);
      final callWidget = CallHistoryBubble(
        call: call,
        isMe: isMe,
        currentUserId: currentUserId,
        senderName: widget.isGroup && !isMe
            ? widget.participantNames[call.callerId]
            : null,
        isVaulted: isVaultedOrUnknown,
        isSelected: isSelected,
        isSelectionMode: isSelectionMode,
        onSelectionTap: () => widget.onToggleCallSelection(call.id),
        onSelectionLongPress: () => widget.onCallLongPress(call.id),
        onCallBack: isVaultedOrUnknown
            ? null
            : () => widget.onInitiateCall(call.callType),
      );

      return RepaintBoundary(
        key: ValueKey('call_bubble_${call.id}'),
        child: callWidget,
      );
    }

    if (entry.kind == ChatItemKind.mediaAlbum) {
      final album = entry.albumMessages!;
      final primary = album.first;
      final isMe = primary.senderId == currentUserId;
      final allSelected = album.every(
        (m) => widget.selectedMessageIds.contains(m.id),
      );
      final albumWidget = MediaAlbumBubble(
        messages: album,
        isMe: isMe,
        isSelected: allSelected,
        isSelectionMode: isSelectionMode,
        senderName: widget.isGroup
            ? (primary.isFromDeletedUser
                ? 'Pengguna Terhapus'
                : widget.participantNames[primary.senderId])
            : null,
        senderAvatarUrl: widget.isGroup && !primary.isFromDeletedUser
            ? widget.participantAvatars[primary.senderId]
            : null,
        showSenderAvatar: widget.isGroup && !isMe,
        onSenderTap: widget.onSenderTap != null && !primary.isFromDeletedUser
            ? () => widget.onSenderTap!(primary.senderId)
            : null,
        onSelectionTap: () {
          for (final m in album) {
            widget.onToggleMessageSelection(m.id);
          }
        },
        onSelectionLongPress: () => widget.onMessageLongPress(primary.id),
        showReadReceipts: showReadReceipts,
        otherLastReadAt: widget.isGroup
            ? null
            : (otherLastRead ?? widget.otherLastRead),
        onSaveToVault: (saveMsg) => widget.onSaveToVault(saveMsg),
      );

      final wrappedAlbum = isSelectionMode
          ? albumWidget
          : ChatSwipeActionWrapper(
              onReply: () => widget.onReplyMessage(primary),
              child: albumWidget,
            );

      return KeyedSubtree(
        key: _keyForMessage(primary.id),
        child: RepaintBoundary(
          key: ValueKey('album_bubble_${primary.id}'),
          child: wrappedAlbum,
        ),
      );
    }

    final msg = entry.message!;
    final isMe = msg.senderId == currentUserId;
    final canEdit = actions.canEdit(msg, isGuardianRoom: widget.isGuardian);

    Message? replyToMsg;
    String? replyToSender;
    if (msg.replyToId != null) {
      replyToMsg = messageMap[msg.replyToId];
      if (replyToMsg != null) {
        replyToSender = widget.getSenderDisplayName(replyToMsg);
      }
    }

    final isSelected = widget.selectedMessageIds.contains(msg.id);

    // Evaluasi animasi entrance: hanya untuk pesan baru yang tiba secara realtime
    final isInitial = _initialMessageIds.contains(msg.id);
    final animateEntrance = !isInitial || msg.isSending;
    if (!isInitial && !msg.isSending) {
      // Tandai sudah di-render sehingga scroll berikutnya tidak memicu animasi ulang
      _initialMessageIds.add(msg.id);
    }

    final e2eeStatus = widget.isGroup
        ? ref.watch(e2eeRoomStatusProvider(widget.chatId))
        : null;
    final showUnencryptedWarning =
        widget.isGroup &&
        e2eeStatus == E2eeRoomStatus.groupE2eeReady &&
        !msg.isEncrypted &&
        msg.type != MessageType.system &&
        !msg.isDeleted &&
        !msg.isSending;

    final bubble = ChatBubble(
      message: msg,
      isMe: isMe,
      isGroup: widget.isGroup,
      isSelected: isSelected,
      isSelectionMode: isSelectionMode,
      onSelectionTap: () => widget.onToggleMessageSelection(msg.id),
      onSelectionLongPress: () => widget.onMessageLongPress(msg.id),
      canDelete: true, // Semua pesan bisa dihapus secara lokal (hide for me)
      canUnsend:
          isMe, // Hanya pengirim yang bisa tarik pesan (delete for everyone)
      canEdit: isMe && canEdit,
      canForward: actions.canForward(
        msg,
        forwardingProtectionActive: forwardingProtection?.effective ?? false,
      ),
      otherLastReadAt: widget.isGroup
          ? null
          : (otherLastRead ?? widget.otherLastRead),
      showReadReceipts: showReadReceipts,
      senderName: widget.isGroup
          ? (msg.isFromDeletedUser
              ? 'Pengguna Terhapus'
              : widget.participantNames[msg.senderId])
          : null,
      senderAvatarUrl: widget.isGroup && !msg.isFromDeletedUser
          ? widget.participantAvatars[msg.senderId]
          : null,
      showSenderAvatar: widget.isGroup && !isMe && groupPosition.showAvatar,
      showSenderName: widget.isGroup && !isMe && groupPosition.showSenderName,
      reserveAvatarSpace:
          widget.isGroup && !isMe && !groupPosition.showAvatar,
      isGroupedWithPrevious: groupPosition.isGroupedWithPrevious,
      isGroupedWithNext: groupPosition.isGroupedWithNext,
      onSenderTap: widget.onSenderTap != null && !msg.isFromDeletedUser
          ? () => widget.onSenderTap!(msg.senderId)
          : null,
      replyToMessage: replyToMsg,
      replyToSenderName: replyToSender,
      onDelete: () => widget.onDeleteMessage(msg),
      onUnsend: () => widget.onUnsendMessage(msg),
      onReply: (replyMsg) => widget.onReplyMessage(replyMsg),
      onReplyTap: widget.onReplyTap,
      onRequestResend: widget.onRequestResend,
      onApproveResend: widget.onApproveResend,
      resendMarker: resendMarkers[msg.id],
      isReplyToMyMessage: replyToMsg != null &&
          widget.currentUserId != null &&
          replyToMsg.senderId == widget.currentUserId,
      highlightQuery: widget.searchQuery.isNotEmpty ? widget.searchQuery : null,
      animateEntrance: animateEntrance,
      showUnencryptedWarning: showUnencryptedWarning,
      onEdit: (editMsg, newContent) {
        if (!actions.canEdit(editMsg, isGuardianRoom: widget.isGuardian)) {
          return;
        }
        ref
            .read(chatActionsProvider)
            .editMessage(
              editMsg.id,
              newContent,
              isGuardianRoom: widget.isGuardian,
            );
      },
      onForward: (forwardingProtection?.effective ?? false)
          ? null
          : (forwardMsg) => widget.onForwardMessage(forwardMsg),
      onReact: (reactMsg, emoji) => widget.onReactToMessage(reactMsg, emoji),
      onReactionLongPress: (reactMsg, _) =>
          _showReactionDetailsSheet(context, reactMsg),
      onSaveToVault: (saveMsg) => widget.onSaveToVault(saveMsg),
      onStopLiveLocation:
          (isMe &&
              msg.type == MessageType.location &&
              msg.content.startsWith('LIVE:'))
          ? () async {
              final choice =
                  await MekaarDialog.showStopLiveLocationDialog(
                context: context,
              );
              if (choice == null || !mounted) return;
              try {
                if (choice == StopLiveLocationAction.stopAndDelete) {
                  await actions.deleteMessageForEveryone(
                    msg.id,
                    roomId: msg.roomId,
                  );
                  return;
                }
                final parsed = LocationPayload.tryParse(
                  msg.content,
                  messageCreatedAt: msg.createdAt,
                );
                if (parsed == null) {
                  await actions.stopLiveLocationShare();
                } else {
                  await actions.endLiveLocationMessage(
                    messageId: msg.id,
                    latitude: parsed.latitude,
                    longitude: parsed.longitude,
                  );
                }
              } catch (e) {
                if (!mounted) return;
                MekaarSnackbar.error(
                  context,
                  'Gagal menghentikan lokasi live: $e',
                );
              }
            }
          : null,
    );

    final showFloatingReactions =
        isSelected && widget.reactionAnchorMessageId == msg.id;

    final bubbleWithPill = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: isMe
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        if (showFloatingReactions)
          ChatFloatingReactionPill(
            isMe: isMe,
            isMecha: roomThemeSpec?.isMecha ?? false,
            isPixel: roomThemeSpec?.isPixel ?? false,
            isNeuro: roomThemeSpec?.isNeuro ?? false,
            isCandy: roomThemeSpec?.isCandy ?? false,
            isEco: roomThemeSpec?.isEco ?? false,
            onReact: (emoji) => widget.onReactToMessage(msg, emoji),
          ),
        bubble,
      ],
    );

    // Bungkus dengan KeyedSubtree untuk ChatKeyRegistry, RepaintBoundary untuk isolasi repaint,
    // dan MessageFlash untuk sorotan pudar saat melompat ke pesan yang dibalas.
    final wrappedBubble = isSelectionMode
        ? bubbleWithPill
        : ChatSwipeActionWrapper(
            onReply: () => widget.onReplyMessage(msg),
            child: bubbleWithPill,
          );

    return KeyedSubtree(
      key: _keyForMessage(msg.id),
      child: RepaintBoundary(
        key: ValueKey('bubble_${msg.id}'),
        child: MessageFlash(
          messageId: msg.id,
          flashIdListenable: widget.flashIdListenable,
          child: wrappedBubble,
        ),
      ),
    );
  }

  /// Menampilkan bottom sheet daftar penanggap per emoji reaksi (C5).
  void _showReactionDetailsSheet(BuildContext context, Message msg) {
    if (msg.reactions.isEmpty) return;
    final entries = msg.reactions.entries
        .where((e) => e.value.isNotEmpty)
        .toList();
    if (entries.isEmpty) return;

    MekaarBottomSheet.show<void>(
      context: context,
      title: 'Reaksi Pesan',
      builder: (sheetCtx) {
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.55,
          ),
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(height: MekaarSpacing.sm),
            itemBuilder: (_, idx) {
              final entry = entries[idx];
              final names = entry.value.map((uid) {
                if (uid == widget.currentUserId) return 'Anda';
                final resolved = widget.participantNames[uid]?.trim();
                return (resolved != null && resolved.isNotEmpty)
                    ? resolved
                    : 'Pengguna';
              }).join(', ');
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.key,
                    style: const TextStyle(fontSize: 20),
                  ),
                  const SizedBox(width: MekaarSpacing.md),
                  Expanded(
                    child: Text(
                      names,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: MekaarColors.textPrimaryOf(sheetCtx),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}
