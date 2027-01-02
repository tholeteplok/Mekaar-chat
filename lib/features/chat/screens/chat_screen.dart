import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/colors.dart';
import '../providers/call_state_provider.dart';
import '../providers/private_vault_provider.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../../../core/constants/motion.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/mekaar_clipboard_service.dart';
import '../../../core/utils/chat_text_formatter.dart';
import '../../../core/utils/call_history_presenter.dart';
import '../../../core/utils/e2ee_sentinel_presenter.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/utils/group_resend_marker_resolver.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pinned_message_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_live_location_banner.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_camera_off_icon.dart';
import '../../../core/widgets/screen_protection_widgets.dart';
import '../../../data/models/contact_model.dart';
import '../../../data/models/location_payload.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/repositories/forwarding_protection_repository.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../data/services/group_key_distribution_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../widgets/group_key_recovery_sheet.dart';
import '../widgets/safety_number_sheet.dart';
import '../providers/chat_provider.dart';
import '../services/quarantine_visibility.dart';
import '../providers/chat_draft_provider.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/notification_service.dart';
import '../providers/forwarding_protection_provider.dart';
import '../providers/screen_protection_provider.dart';
import '../controllers/chat_screen_controller.dart';
import '../dialogs/chat_deletion_dialogs.dart';
import '../handlers/chat_media_handler.dart';
import '../handlers/chat_file_action_handler.dart';
import '../utils/chat_jump.dart';
import '../utils/chat_key_registry.dart';
import '../utils/chat_search_helper.dart';
import '../widgets/chat_composer.dart';
import '../widgets/chat_app_bar.dart';
import '../widgets/chat_bottom_area.dart';
import '../widgets/chat_message_list_view.dart';
import '../widgets/chat_forward_sheet.dart';
import '../widgets/chat_room_privacy_sheet.dart';
import '../providers/e2ee_room_status_provider.dart';
import '../../auth/providers/auth_provider.dart';
import '../../../data/models/message_model.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../../../core/routes/app_routes.dart';
import '../../../data/models/call_model.dart';
import '../../../data/repositories/call_repository.dart';

export '../widgets/chat_swipe_action_wrapper.dart';
export '../widgets/chat_message_list_view.dart';

/// Fail-closed guard untuk penutupan banner perubahan kunci tanpa verifikasi.
/// Memblokir dismiss bila evaluasi kosong/basi, sidik jari berubah dari status
/// terverifikasi (X25519 atau Ed25519), peer sedang dibekukan, atau catatan
/// kepercayaan yang tersimpan berstatus terverifikasi / call-auth pinned.
@visibleForTesting
bool shouldBlockKeyBannerDismiss({
  required PeerKeyEvaluation? eval,
  required PeerKeyTrustRecord? storedRecord,
  bool isPeerFrozen = false,
  bool hasActiveQuarantine = false,
}) {
  if (isPeerFrozen || hasActiveQuarantine) return true;
  if (eval == null || eval.currentFingerprint.isEmpty) return true;
  if (eval.isVerified ||
      eval.status == PeerKeyTrustStatus.changedFromVerified) {
    return true;
  }
  if (eval.ed25519Verified && eval.hasEd25519Changed) return true;
  if (storedRecord != null) {
    if (storedRecord.isVerified) return true;
    final storedEd = storedRecord.ed25519Fingerprint;
    if (storedRecord.callAuthPinned &&
        storedEd != null &&
        storedEd.isNotEmpty &&
        eval.currentEd25519Fingerprint != null &&
        eval.currentEd25519Fingerprint!.isNotEmpty &&
        storedEd != eval.currentEd25519Fingerprint) {
      return true;
    }
    if (storedRecord.callAuthPinned &&
        storedRecord.fingerprint.isNotEmpty &&
        storedRecord.fingerprint != eval.currentFingerprint) {
      return true;
    }
  }
  return false;
}

class ChatScreen extends ConsumerStatefulWidget {
  final String chatId;
  final String chatName;
  final String chatAvatar;
  final String? chatAvatarUrl;
  final bool isGuardian;
  final bool isGroup;
  final String? otherUserId;
  final String? initialSharedText;
  final List<String>? initialSharedFiles;
  final String? jumpToMessageId;
  final DateTime? initialLastReadAt;

  const ChatScreen({
    super.key,
    required this.chatId,
    this.chatName = '',
    this.chatAvatar = '',
    this.chatAvatarUrl,
    this.isGuardian = false,
    this.isGroup = false,
    this.otherUserId,
    this.initialSharedText,
    this.initialSharedFiles,
    this.jumpToMessageId,
    this.initialLastReadAt,
  });

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

/// Menentukan apakah penandaan terbaca awal saat membuka room harus ditunda
/// sampai stream/metadata memancarkan representasi pesan pertama (plaintext
/// atau sentinel) sehingga pesan gagal tidak hilang jejaknya.
@visibleForTesting
bool shouldDeferInitialMarkRoomRead({
  required bool hasStreamData,
  required List<Message>? visibleMessages,
  required bool hasUnreadExpectation,
}) {
  if (!hasStreamData) return true;
  if (hasUnreadExpectation &&
      (visibleMessages == null || visibleMessages.isEmpty)) {
    return true;
  }
  return false;
}

/// Menentukan apakah auto-read listener pada [ChatScreen] boleh menandai pesan
/// sebagai dibaca. Hanya mengembalikan `true` saat layar mounted, aplikasi
/// berada di foreground (`AppLifecycleState.resumed`), dan route room sedang
/// menjadi route paling atas (tidak tertutup `PinScreen` atau layar lain).
bool shouldAutoMarkRoomRead({
  required bool mounted,
  required AppLifecycleState? lifecycleState,
  required bool isCurrentRoute,
}) {
  return mounted &&
      lifecycleState == AppLifecycleState.resumed &&
      isCurrentRoute;
}

/// Menentukan apakah `ChatScreen.dispose()` boleh menandai room sebagai dibaca.
/// Mencegah Auto-Lock (`PinScreen`) atau background disposal memicu centang hijau
/// sebelum pengguna benar-benar membuka dan membaca pesan.
bool shouldMarkRoomReadOnDispose({
  required bool didMarkReadOnPop,
  required bool isLockScreenActive,
  required AppLifecycleState? lifecycleState,
}) {
  return !didMarkReadOnPop &&
      !isLockScreenActive &&
      lifecycleState == AppLifecycleState.resumed;
}

/// Ambang jarak dari bawah (px) agar scroll dianggap masih "dekat bawah" (B4).
const double kChatNearBottomThresholdPx = 120.0;

/// Menentukan apakah tombol floating scroll-to-bottom perlu tampil (B4).
bool shouldShowChatScrollToBottomButton({
  required double pixels,
  required double minScrollExtent,
  required int newMessageCount,
}) {
  return pixels >= minScrollExtent + kChatNearBottomThresholdPx ||
      newMessageCount > 0;
}

/// Memilih pesan belum dibaca tertua yang benar-benar tampil sebagai bubble di feed obrolan.
///
/// Menyaring pesan yang tidak dirender sebagai bubble (mis. pesan permintaan kirim ulang
/// grup [GroupResendMarkerResolver.isResendRequestMessage], pesan terhapus/silent-deleted,
/// event kontrol, pesan kedaluwarsa, atau pesan tersembunyi lokal) agar lompatan unread
/// saat membuka room tidak pernah mengejar ID tak terlihat dan menyeret scroll ke riwayat lama.
@visibleForTesting
Message? findOldestVisibleUnreadMessage({
  required List<Message> messages,
  required String currentUserId,
  required DateTime entryLastReadAt,
  required bool isGroup,
  Set<String> hiddenMessageIds = const {},
  DateTime? nowUtc,
}) {
  final effectiveNow = (nowUtc ?? DateTime.now().toUtc()).toUtc();
  final lastReadUtc = entryLastReadAt.toUtc();
  Message? oldest;
  for (final m in messages) {
    if (m.senderId == currentUserId) continue;
    if (m.isDeleted || m.isSilentDeleted || m.isControlEvent) continue;
    if (hiddenMessageIds.contains(m.id)) continue;
    if (m.autoDeleteAt != null &&
        m.autoDeleteAt!.toUtc().isBefore(effectiveNow)) {
      continue;
    }
    if (GroupResendMarkerResolver.isResendRequestMessage(m)) {
      continue;
    }
    if (!m.createdAt.toUtc().isAfter(lastReadUtc)) continue;
    if (oldest == null ||
        m.createdAt.toUtc().isBefore(oldest.createdAt.toUtc())) {
      oldest = m;
    }
  }
  return oldest;
}

/// Urutan prioritas aksi tombol kembali sistem pada [ChatScreen] (B3).
enum ChatBackAction {
  closeEmoji,
  clearSelection,
  closeSearch,
  cancelReply,
  cancelEdit,
  allowPop,
}

/// Menentukan langkah pertama yang ditutup saat tombol kembali ditekan (B3).
ChatBackAction resolveChatBackAction({
  required bool isEmojiPickerOpen,
  required bool isSelectionMode,
  required bool isSearching,
  required bool hasReplyMessage,
  required bool hasEditingMessage,
}) {
  if (isEmojiPickerOpen) return ChatBackAction.closeEmoji;
  if (isSelectionMode) return ChatBackAction.clearSelection;
  if (isSearching) return ChatBackAction.closeSearch;
  if (hasReplyMessage) return ChatBackAction.cancelReply;
  if (hasEditingMessage) return ChatBackAction.cancelEdit;
  return ChatBackAction.allowPop;
}

/// Penyangga in-memory untuk pesan gagal kirim saat composer sudah berisi teks baru (A2).
class PendingFailedSend {
  final String text;
  final Message? replyMessage;
  final bool isViewOnce;

  const PendingFailedSend({
    required this.text,
    this.replyMessage,
    this.isViewOnce = false,
  });
}

/// Menentukan pemulihan saat pengiriman gagal: pulihkan ke composer bila kosong,
/// atau simpan ke buffer terpisah tanpa menimpa teks yang sedang diketik (A2).
({bool restoredToComposer, PendingFailedSend? buffered})
resolveFailedSendRecovery({
  required String currentComposerText,
  required String failedText,
  required Message? failedReplyMessage,
  required bool failedIsViewOnce,
  PendingFailedSend? existingBuffer,
}) {
  if (currentComposerText.trim().isEmpty) {
    return (restoredToComposer: true, buffered: existingBuffer);
  }
  final mergedText = existingBuffer == null
      ? failedText
      : '${existingBuffer.text}\n$failedText';
  return (
    restoredToComposer: false,
    buffered: PendingFailedSend(
      text: mergedText,
      replyMessage: existingBuffer?.replyMessage ?? failedReplyMessage,
      isViewOnce: (existingBuffer?.isViewOnce ?? false) || failedIsViewOnce,
    ),
  );
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with WidgetsBindingObserver {
  ProviderContainer? _container;
  final Object _roomOwnerToken = Object();
  int _draftSessionEpoch = 0;

  /// Generasi room aktif State ini (C24 slice B): naik tiap chatId
  /// berganti saat State dipakai ulang. Hasil async room lama yang tiba
  /// terlambat wajib dibuang, bukan menimpa peserta/pin/banner/pending
  /// room baru — `mounted` saja tidak membuktikan room masih sama.
  int _roomGeneration = 0;
  bool _isCurrentRoom(int generation, String roomId) =>
      mounted && generation == _roomGeneration && widget.chatId == roomId;
  late final ChatScreenController _controller;
  final GlobalKey<ChatComposerState> _composerKey =
      GlobalKey<ChatComposerState>();
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _inChatSearchFocusNode;
  late final FocusNode _composerFocusNode;
  Timer? _searchDebounceTimer;
  bool _isSearching = false;
  String _searchQuery = '';
  bool _isFilterMode = false;
  int _activeHitIndex = 0;
  bool _isEmojiPickerOpen = false;
  bool _wasKeyboardOpenOnPause = false;
  bool _hasPendingAutoRead = false;
  bool _didMarkReadOnPop = false;
  Message? _replyMessage;
  Message? _editingMessage;
  PendingFailedSend? _pendingFailedSend;

  /// Buffer gagal-kirim per room (C24): pending room lama tidak tampil/
  /// terpulihkan di room baru, tetapi tidak hilang bila kembali.
  final Map<String, PendingFailedSend> _pendingFailedSendByRoom = {};
  bool _isLoadingOlderMessages = false;
  final Set<String> _selectedMessageIds = <String>{};
  final Set<String> _selectedCallIds = <String>{};
  final Set<String> _inFlightResendRequestIds = <String>{};
  static final Map<String, Set<String>> _hiddenCallsMemoryCache = {};
  late Set<String> _hiddenCallIds;
  String? _reactionAnchorMessageId;
  PeerKeyEvaluation? _peerKeyTrust;
  bool _isUsingV2KeyTrust = false;
  List<
    ({
      String userId,
      String displayName,
      PeerKeyEvaluation evaluation,
      int? preferredKeyId,
      bool hasActiveQuarantine,
    })
  >
  _changedGroupMemberKeys = const [];
  StreamSubscription<GroupKeyConflictEvent>? _groupKeyConflictSub;
  final GlobalKey _liveBannerKey = GlobalKey();
  final GlobalKey _keyChangedBannerKey = GlobalKey();
  double _measuredLiveBannerHeight = 0.0;
  double _measuredKeyBannerHeight = 0.0;
  bool _bannerMeasureScheduled = false;

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chatId != widget.chatId) {
      // C24: ganti chatId menyimpan draf + pending room lama, dan teks
      // lama tidak boleh tertulis sebagai draf room baru. Mutasi provider
      // ditunda ke microtask (didUpdateWidget berjalan saat build).
      final oldRoomId = oldWidget.chatId;
      final oldEpoch = _draftSessionEpoch;
      final oldText = _textController.text;
      final oldReplyId = _replyMessage?.id;
      final oldBurn = _burnOnExit;
      final newRoomId = widget.chatId;
      final ownerToken = _roomOwnerToken;
      for (final timer in _pendingHideTimers.values) {
        timer.cancel();
      }
      _pendingHideTimers.clear();
      unawaited(
        Future<void>.microtask(() {
          if (oldBurn) {
            ref.read(chatDraftsProvider.notifier).deleteDraft(oldRoomId);
          } else {
            ref
                .read(chatDraftsProvider.notifier)
                .setDraftIfCurrentSession(
                  roomId: oldRoomId,
                  epoch: oldEpoch,
                  content: oldText,
                  replyToId: oldReplyId,
                  isBurnOnExit: false,
                  flushNow: true,
                );
          }
          final pendingOld = Set<String>.from(
            ref.read(pendingHiddenMessagesProvider(oldRoomId)),
          );
          if (pendingOld.isNotEmpty) {
            for (final id in pendingOld) {
              unawaited(
                ref.read(chatActionsProvider).hideMessageForMe(
                      id,
                      roomId: oldRoomId,
                    ),
              );
            }
            final currentPending = ref.read(
              pendingHiddenMessagesProvider(oldRoomId),
            );
            ref.read(pendingHiddenMessagesProvider(oldRoomId).notifier).state =
                currentPending.difference(pendingOld);
          }
          if (mounted && widget.chatId == newRoomId) {
            ref.read(activeRoomOwnerTokenProvider.notifier).state =
                ownerToken;
            ref.read(activeRoomIdProvider.notifier).state = newRoomId;
          }
        }),
      );
      _draftSessionEpoch = ref
          .read(chatDraftsProvider.notifier)
          .enterRoomDraftSession(widget.chatId);
      // C24 penutup: controller (timer/stream/pengaturan room/purge/
      // wipe/burn/last-seen) terikat room aktif, bukan chatId awal State.
      // Burn room lama dieksekusi rebind untuk room lama; pengaturan
      // room lama direset sebelum pengaturan room baru dimuat.
      _controller.rebindToRoom(
        widget.chatId,
        effectiveOtherUserId: widget.otherUserId,
      );
      _isGroup = widget.isGroup;
      // C24 slice B: generasi naik + SELURUH state terikat room lama
      // direset SINKRON sebelum frame room baru, selagi detail room baru
      // belum tiba: peserta/mention, announcement+role, pin (+channel
      // realtime pin room lama), history-cleared, hidden calls, pending
      // gagal-kirim, pencarian, banner kunci, last-read/last-seen.
      // Tanpa ini room baru mewarisi tampilan & hak room lama.
      _roomGeneration++;
      _peerKeyTrust = null;
      _isUsingV2KeyTrust = false;
      _changedGroupMemberKeys = const [];
      _participantNames = {};
      _participantAvatars = {};
      _mentionCandidates = const [];
      _isGroupAnnouncementOnly = false;
      _canSendInGroupAnnouncement = true;
      _myGroupRole = 'member';
      _myHistoryClearedAt = null;
      _historyClearedKnown = false;
      _pinnedMessageId = null;
      _pinnedMessageCreatedAt = null;
      _roomPinChannel?.unsubscribe();
      _roomPinChannel = null;
      _hiddenCallIds = Set<String>.from(
        _hiddenCallsMemoryCache[newRoomId] ??
            CallRepository.getCachedHiddenCallIds(newRoomId),
      );
      if (_pendingFailedSend != null) {
        _pendingFailedSendByRoom[oldRoomId] = _pendingFailedSend!;
      }
      _pendingFailedSend = _pendingFailedSendByRoom.remove(newRoomId);
      _searchDebounceTimer?.cancel();
      _searchDebounceTimer = null;
      _isSearching = false;
      _searchQuery = '';
      _isFilterMode = false;
      _activeHitIndex = 0;
      _searchController.clear();
      _isEmojiPickerOpen = false;
      _wasKeyboardOpenOnPause = false;
      _hasPendingAutoRead = false;
      _didMarkReadOnPop = false;
      _isLoadingOlderMessages = false;
      _measuredLiveBannerHeight = 0.0;
      _measuredKeyBannerHeight = 0.0;
      _otherLastRead = null;
      _entryLastReadAt = widget.initialLastReadAt;
      _preEntryLocalLastReadFuture = null;
      _hasCompletedEntranceReadSnapshot = _entryLastReadAt != null;
      _otherLastSeenNotifier.value = null;
      _hasJumpedToUnread = false;
      _newMessageCount.value = 0;
      _flashTimer?.cancel();
      _flashTimer = null;
      _flashId.value = null;
      _replyMessage = null;
      _editingMessage = null;
      _clearSelection();
      // Tukar isi composer ke draf room baru tanpa memicu listener yang
      // akan menulis teks lama ke room baru.
      _textController.removeListener(_onTextChanged);
      final newDraft = ref.read(chatDraftsProvider)[widget.chatId];
      _textController.text = newDraft?.content ?? '';
      _textController.selection = TextSelection.collapsed(
        offset: _textController.text.length,
      );
      _textController.addListener(_onTextChanged);
      if (newDraft?.replyToId != null) {
        _restoreRepliedMessage(newDraft!.replyToId!);
      }
      _inFlightResendRequestIds.clear();
      _resolvedChatName = null;
      _resolvedAvatarInitial = null;
      _resolvedAvatarUrl = null;
      _resolvedOtherUserId = null;
      _avatarUrlResolved = false;
      _seedRoomLocalState(newRoomId, _roomGeneration);
      _resolveMissingRoomMetadata();
      if (_effectiveIsGroup) {
        unawaited(_loadGroupParticipants());
      } else {
        unawaited(_checkPeerKeyTrust());
      }
    }
  }

  void _scheduleBannerHeightMeasurement({
    required bool hasLiveBanner,
    required bool hasKeyBanner,
  }) {
    if (_bannerMeasureScheduled) return;
    _bannerMeasureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bannerMeasureScheduled = false;
      if (!mounted) return;
      final nextLive = hasLiveBanner
          ? ((_liveBannerKey.currentContext?.findRenderObject() as RenderBox?)
                  ?.size
                  .height ??
              0.0)
          : 0.0;
      final nextKey = hasKeyBanner
          ? ((_keyChangedBannerKey.currentContext?.findRenderObject()
                      as RenderBox?)
                  ?.size
                  .height ??
              0.0)
          : 0.0;
      if ((nextLive - _measuredLiveBannerHeight).abs() > 0.5 ||
          (nextKey - _measuredKeyBannerHeight).abs() > 0.5) {
        setState(() {
          _measuredLiveBannerHeight = nextLive;
          _measuredKeyBannerHeight = nextKey;
        });
      }
    });
  }

  int get _autoDeleteHours => _controller.autoDeleteHours;
  int get _autoDeleteMinutes => _controller.autoDeleteMinutes;
  bool get _burnOnExit => _controller.burnOnExit;
  String get _scheduledWipeMode => _controller.scheduledWipeMode;
  DateTime? get _scheduledWipeTargetAt => _controller.scheduledWipeTargetAt;
  bool get _isViewOnce => _controller.isViewOnce;
  set _isViewOnce(bool val) => _controller.setViewOnce(val);
  bool get _isMuted => _controller.isMuted;
  set _isMuted(bool val) => _controller.setMuted(val);

  bool get _isSelectionMode =>
      _selectedMessageIds.isNotEmpty || _selectedCallIds.isNotEmpty;

  int get _totalSelectedCount =>
      _selectedMessageIds.length + _selectedCallIds.length;

  void _clearSelection() {
    setState(() {
      _selectedMessageIds.clear();
      _selectedCallIds.clear();
      _reactionAnchorMessageId = null;
    });
  }

  void _closeSearch() {
    _searchDebounceTimer?.cancel();
    _inChatSearchFocusNode.unfocus();
    setState(() {
      _isSearching = false;
      _searchQuery = '';
      _activeHitIndex = 0;
      _isFilterMode = false;
      _searchController.clear();
    });
  }

  void _restorePendingFailedSend() {
    final pending = _pendingFailedSend;
    if (pending == null) return;
    _pendingFailedSend = null;
    final currentText = _textController.text;
    setState(() {
      if (currentText.trim().isEmpty) {
        _textController.text = pending.text;
        _replyMessage = pending.replyMessage ?? _replyMessage;
        _isViewOnce = pending.isViewOnce;
      } else {
        _textController.text = '${pending.text}\n$currentText';
        _replyMessage ??= pending.replyMessage;
        if (pending.isViewOnce) {
          _isViewOnce = true;
        }
      }
      _textController.selection = TextSelection.collapsed(
        offset: _textController.text.length,
      );
    });
  }

  void _toggleMessageSelection(String messageId) {
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      if (_selectedMessageIds.contains(messageId)) {
        _selectedMessageIds.remove(messageId);
        if (_totalSelectedCount != 1 || _selectedCallIds.isNotEmpty) {
          _reactionAnchorMessageId = null;
        } else {
          _reactionAnchorMessageId = _selectedMessageIds.first;
        }
      } else {
        _selectedMessageIds.add(messageId);
        _reactionAnchorMessageId = null;
      }
    });
  }

  void _handleMessageLongPress(String messageId) {
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      if (!_selectedMessageIds.contains(messageId)) {
        _selectedMessageIds.add(messageId);
      }
      if (_totalSelectedCount == 1) {
        _reactionAnchorMessageId = messageId;
      } else {
        _reactionAnchorMessageId = null;
      }
    });
  }

  void _toggleCallSelection(String callId) {
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      if (_selectedCallIds.contains(callId)) {
        _selectedCallIds.remove(callId);
      } else {
        _selectedCallIds.add(callId);
      }
      _reactionAnchorMessageId = null;
    });
  }

  void _handleCallLongPress(String callId) {
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      if (!_selectedCallIds.contains(callId)) {
        _selectedCallIds.add(callId);
      }
      _reactionAnchorMessageId = null;
    });
  }

  /// Seed state lokal terikat room (history-cleared, snapshot last-read
  /// pra-masuk, hidden calls) untuk [roomId] generasi [generation];
  /// hasil room lama yang tiba terlambat dibuang (C24 slice B).
  void _seedRoomLocalState(String roomId, int generation) {
    if (!LocalMessageDatabase.instance.isDecoy) {
      // C29 / R10: seed cutoff lokal segera agar banner pin / pesan lama
      // terfilter sebelum respons server tiba.
      unawaited(
        LocalMessageDatabase.instance
            .getRoomHistoryClearedMeta(roomId)
            .then((meta) {
              if (!_isCurrentRoom(generation, roomId)) return;
              if (meta.isKnown) {
                setState(() {
                  _historyClearedKnown = true;
                  if (meta.historyClearedAt != null &&
                      (_myHistoryClearedAt == null ||
                          meta.historyClearedAt!.isAfter(
                            _myHistoryClearedAt!,
                          ))) {
                    _myHistoryClearedAt = meta.historyClearedAt;
                  }
                });
              }
            })
            .catchError((_) {}),
      );
    }
    if (_entryLastReadAt == null && !LocalMessageDatabase.instance.isDecoy) {
      _preEntryLocalLastReadFuture = LocalMessageDatabase.instance
          .getRoomLocalLastReadAt(roomId)
          .catchError((_) => null);
      _hasCompletedEntranceReadSnapshot = false;
    } else {
      _preEntryLocalLastReadFuture = null;
      _hasCompletedEntranceReadSnapshot = true;
    }
    unawaited(_loadHiddenCalls(roomId, generation));
  }

  Future<void> _loadHiddenCalls([String? roomId, int? generation]) async {
    final targetRoomId = roomId ?? widget.chatId;
    final targetGeneration = generation ?? _roomGeneration;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list =
          prefs.getStringList('hidden_call_ids_$targetRoomId') ?? [];
      if (_isCurrentRoom(targetGeneration, targetRoomId) &&
          list.isNotEmpty) {
        final newSet = list.toSet();
        _hiddenCallsMemoryCache[targetRoomId] = newSet;
        setState(() => _hiddenCallIds = newSet);
      }
    } catch (_) {}
  }

  Future<void> _hideSelectedCalls(Set<String> callIds) async {
    if (callIds.isEmpty) return;
    setState(() {
      _hiddenCallIds.addAll(callIds);
    });
    _hiddenCallsMemoryCache[widget.chatId] = Set<String>.from(_hiddenCallIds);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        'hidden_call_ids_${widget.chatId}',
        _hiddenCallIds.toList(),
      );
    } catch (_) {}
    try {
      unawaited(
        ref
            .read(callRepositoryProvider)
            .hideCalls(callIds, roomId: widget.chatId),
      );
    } catch (_) {}
  }

  DateTime? _otherLastRead;
  DateTime? _entryLastReadAt;
  final Object _keyRegistryScope = Object();
  Future<DateTime?>? _preEntryLocalLastReadFuture;
  bool _hasCompletedEntranceReadSnapshot = false;
  final ValueNotifier<DateTime?> _otherLastSeenNotifier =
      ValueNotifier<DateTime?>(null);
  final ValueNotifier<bool> _showScrollButton = ValueNotifier<bool>(false);
  final ValueNotifier<int> _newMessageCount = ValueNotifier<int>(0);
  final ValueNotifier<double> _bottomAreaHeight = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> _isJumpingToMessage = ValueNotifier<bool>(false);
  final ValueNotifier<String?> _flashId = ValueNotifier<String?>(null);
  Timer? _flashTimer;
  bool _hasJumpedToUnread = false;
  final Map<String, Timer> _pendingHideTimers = {};
  late bool _isGroup;
  bool get _effectiveIsGroup => _isGroup;
  Map<String, String> _participantNames = {};
  Map<String, String?> _participantAvatars = {};
  List<GroupMentionCandidate> _mentionCandidates = const [];
  bool _isGroupAnnouncementOnly = false;
  bool _canSendInGroupAnnouncement = true;
  String _myGroupRole = 'member';
  DateTime? _myHistoryClearedAt;
  bool _historyClearedKnown = false;
  String? _pinnedMessageId;
  DateTime? _pinnedMessageCreatedAt;
  RealtimeChannel? _roomPinChannel;

  String? _resolvedChatName;
  String? _resolvedAvatarInitial;
  String? _resolvedAvatarUrl;
  String? _resolvedOtherUserId;
  bool _avatarUrlResolved = false;

  String? _normalizeAvatarUrl(dynamic raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  String get _effectiveChatName => (_resolvedChatName?.isNotEmpty == true)
      ? _resolvedChatName!
      : (widget.chatName.isNotEmpty ? widget.chatName : 'Percakapan');

  String get _effectiveAvatarInitial =>
      (_resolvedAvatarInitial?.isNotEmpty == true)
      ? _resolvedAvatarInitial!
      : (widget.chatAvatar.isNotEmpty
            ? widget.chatAvatar
            : (_effectiveChatName.isNotEmpty
                  ? _effectiveChatName[0].toUpperCase()
                  : '💬'));

  String? get _effectiveAvatarUrl => _avatarUrlResolved
      ? _resolvedAvatarUrl
      : (_resolvedAvatarUrl ?? widget.chatAvatarUrl);
  String? get _effectiveOtherUserId =>
      _effectiveIsGroup ? null : (_resolvedOtherUserId ?? widget.otherUserId);

  Future<bool> _applyFreshDirectPeerProfile(String peerId) async {
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    Map<String, dynamic>? profile;
    try {
      profile = await ref
          .read(chatRepositoryProvider)
          .searchProfileById(peerId);
    } catch (_) {
      return false;
    }
    if (profile == null || !_isCurrentRoom(generation, roomId)) {
      return false;
    }

    final name = ProfileNameResolver.fromMap(profile, fallback: 'User');
    final avatar = name.isNotEmpty ? name[0].toUpperCase() : 'U';
    final avatarUrl = _normalizeAvatarUrl(profile['avatar_url']);

    setState(() {
      _resolvedOtherUserId = peerId;
      _resolvedChatName = name;
      _resolvedAvatarInitial = avatar;
      _resolvedAvatarUrl = avatarUrl;
      _avatarUrlResolved = true;
    });
    _controller.startPresenceHeartbeat();
    if (roomId != 'room_welcome_mekaar') {
      unawaited(
        ref
            .read(chatRepositoryProvider)
            .getLastSeen(peerId)
            .then((ls) {
              if (_isCurrentRoom(generation, roomId)) {
                _otherLastSeenNotifier.value = ls;
              }
            })
            .catchError((_) {}),
      );
    }
    return true;
  }

  String _getSenderDisplayName(Message? msg) {
    if (msg == null) return '';
    if (msg.isFromDeletedUser) return 'Pengguna Terhapus';
    final myId =
        ref.read(authProvider).user?.id ??
        Supabase.instance.client.auth.currentUser?.id;
    if (msg.senderId == myId) return 'Anda';
    if (!_effectiveIsGroup) return _effectiveChatName;
    return _participantNames[msg.senderId] ?? 'Anggota';
  }

  Future<void> _resolveMissingRoomMetadata() async {
    // C24 slice B: ikat ke room/generasi saat dipanggil; hasil room lama
    // yang tiba terlambat tidak menimpa metadata room baru.
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    final otherUserId = widget.otherUserId;
    if (_effectiveIsGroup) {
      unawaited(_loadGroupParticipants());
      return;
    }

    try {
      String? currentUserId;
      try {
        currentUserId =
            ref.read(authProvider).user?.id ??
            ref.read(authProvider).profile?.id;
      } catch (_) {}
      if (currentUserId == null) {
        try {
          currentUserId = Supabase.instance.client.auth.currentUser?.id;
        } catch (_) {}
      }

      // 1. Coba baca dari state cache chatRoomsProvider di RAM
      final cachedRooms = ref.read(chatRoomsProvider).valueOrNull ?? [];
      final cached = cachedRooms.cast<Map<String, dynamic>?>().firstWhere(
        (r) => r?['id'] == roomId,
        orElse: () => null,
      );

      if (cached != null) {
        final isCachedGroup =
            cached['isGroup'] == true ||
            cached['is_group'] == true ||
            cached['room_type'] == 'group';
        if (isCachedGroup) {
          if (_isCurrentRoom(generation, roomId)) {
            setState(() {
              _isGroup = true;
              _resolvedOtherUserId = null;
              _resolvedChatName = cached['name'] as String?;
              _resolvedAvatarInitial = cached['avatar'] as String?;
              _resolvedAvatarUrl = _normalizeAvatarUrl(cached['avatarUrl']);
            });
            final encVer =
                cached['encryptionVersion'] as int? ??
                cached['encryption_version'] as int? ??
                0;
            ref
                .read(e2eeRoomStatusProvider(roomId).notifier)
                .configureForRoom(isGroup: true, encryptionVersion: encVer);
            unawaited(_loadGroupParticipants());
          }
          return;
        }

        if (_isCurrentRoom(generation, roomId)) {
          setState(() {
            _resolvedChatName ??= cached['name'] as String?;
            _resolvedAvatarInitial ??= cached['avatar'] as String?;
            _resolvedAvatarUrl ??= _normalizeAvatarUrl(cached['avatarUrl']);
            _resolvedOtherUserId ??= cached['otherUserId'] as String?;
          });
          if (_resolvedOtherUserId != null) {
            _controller.startPresenceHeartbeat();
            if (roomId != 'room_welcome_mekaar') {
              unawaited(
                ref
                    .read(chatRepositoryProvider)
                    .getLastSeen(_resolvedOtherUserId!)
                    .then((ls) {
                      if (_isCurrentRoom(generation, roomId)) {
                        _otherLastSeenNotifier.value = ls;
                      }
                    })
                    .catchError((_) {}),
              );
            }
          }
        }

        if (roomId == 'room_welcome_mekaar') {
          return;
        }

        // Revalidasi profil peer segar di latar agar cache beracun / avatar
        // usang (termasuk perubahan ke NULL) ikut diperbarui pada ruang 1:1.
        final candidatePeerId = _resolvedOtherUserId ?? otherUserId;
        if (candidatePeerId != null && candidatePeerId.isNotEmpty) {
          if (currentUserId != null && candidatePeerId == currentUserId) {
            // Room mandiri: jangan menimpa foto penonton sendiri.
            return;
          }
          await _applyFreshDirectPeerProfile(candidatePeerId);
          return;
        }
      }

      if (roomId == 'room_welcome_mekaar') {
        return;
      }

      // 2. Cache miss 1:1 dengan otherUserId diketahui: langsung ambil profil segar
      if (cached == null &&
          otherUserId != null &&
          otherUserId.isNotEmpty &&
          (currentUserId == null || otherUserId != currentUserId)) {
        await _applyFreshDirectPeerProfile(otherUserId);
        return;
      }

      // 3. Fallback query langsung ke Supabase jika belum ada di cache / peerId belum diketahui
      if (currentUserId == null) return;
      final client = Supabase.instance.client;

      // Periksa apakah ini room grup di database
      final roomData = await client
          .from('chat_rooms')
          .select('room_type, name, avatar_url, encryption_version')
          .eq('id', roomId)
          .maybeSingle();

      if (roomData != null && roomData['room_type'] == 'group') {
        final gName = (roomData['name'] as String?)?.isNotEmpty == true
            ? roomData['name'] as String
            : null;
        if (_isCurrentRoom(generation, roomId)) {
          setState(() {
            _isGroup = true;
            _resolvedOtherUserId = null;
            if (gName != null && gName.isNotEmpty) {
              _resolvedChatName = gName;
              _resolvedAvatarInitial = gName[0].toUpperCase();
            }
            _resolvedAvatarUrl = _normalizeAvatarUrl(roomData['avatar_url']);
          });
          final encVer = (roomData['encryption_version'] as int?) ?? 0;
          ref
              .read(e2eeRoomStatusProvider(roomId).notifier)
              .configureForRoom(isGroup: true, encryptionVersion: encVer);
          unawaited(_loadGroupParticipants());
        }
        return;
      }

      final participant = await client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', roomId)
          .neq('profile_id', currentUserId)
          .maybeSingle();

      if (participant != null && _isCurrentRoom(generation, roomId)) {
        final otherId = participant['profile_id'] as String;
        final profile = await client
            .from('public_profiles')
            .select('id, username, full_name, display_name, avatar_url')
            .eq('id', otherId)
            .maybeSingle();

        if (profile != null && _isCurrentRoom(generation, roomId)) {
          final name = ProfileNameResolver.fromMap(profile, fallback: 'User');
          final avatar = name.isNotEmpty ? name[0].toUpperCase() : 'U';
          final avatarUrl = _normalizeAvatarUrl(profile['avatar_url']);

          setState(() {
            _resolvedOtherUserId = otherId;
            _resolvedChatName = name;
            _resolvedAvatarInitial = avatar;
            _resolvedAvatarUrl = avatarUrl;
            _avatarUrlResolved = true;
          });
          _controller.startPresenceHeartbeat();
          if (roomId != 'room_welcome_mekaar') {
            unawaited(
              ref
                  .read(chatRepositoryProvider)
                  .getLastSeen(otherId)
                  .then((ls) {
                    if (_isCurrentRoom(generation, roomId)) {
                      _otherLastSeenNotifier.value = ls;
                    }
                  })
                  .catchError((_) {}),
            );
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _loadGroupParticipants() async {
    // C24 slice B: detail peserta/pin/announcement room lama yang tiba
    // terlambat dibuang seluruhnya, bukan menimpa room baru.
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    try {
      final repo = ref.read(chatRepositoryProvider);
      final details = await repo.getGroupDetails(roomId);
      if (!_isCurrentRoom(generation, roomId)) return;
      if (details == null) {
        // C20: getGroupDetails gagal/kosong tidak menyembunyikan karantina —
        // cek karantina mandiri dari daftar peserta.
        if (_isCurrentRoom(generation, roomId)) {
          unawaited(
            _checkGroupMembersKeyTrust(
              participantNames: const {},
              currentUserId:
                  ref.read(authProvider).user?.id ??
                  Supabase.instance.client.auth.currentUser?.id,
            ),
          );
        }
        return;
      }
      if (_isCurrentRoom(generation, roomId)) {
        final room = details['room'] as Map<String, dynamic>?;
        final isAnnouncement = room?['is_announcement_only'] as bool? ?? false;
        final participants = (details['participants'] as List?) ?? [];
        final names = <String, String>{};
        final avatars = <String, String?>{};
        final mentionCandidates = <GroupMentionCandidate>[];
        final currentUserId =
            ref.read(authProvider).user?.id ??
            Supabase.instance.client.auth.currentUser?.id;
        String myRole = 'member';
        DateTime? myHistoryClearedAt;
        var myHistoryKnown = false;
        for (final p in participants) {
          final pid = p['profile_id'] as String?;
          final role = p['role'] as String? ?? 'member';
          if (pid == currentUserId) {
            myRole = role;
            final rawCleared = p['history_cleared_at'] as String?;
            myHistoryClearedAt = rawCleared != null
                ? DateTime.tryParse(rawCleared)?.toUtc()
                : null;
            myHistoryKnown = rawCleared == null || myHistoryClearedAt != null;
          }
          final profile = p['public_profiles'] as Map<String, dynamic>?;
          if (pid != null && profile != null) {
            final name = ProfileNameResolver.fromMap(
              profile,
              fallback: 'Anggota',
            );
            names[pid] = name;
            avatars[pid] = profile['avatar_url'] as String?;
            if (pid != currentUserId) {
              mentionCandidates.add(
                GroupMentionCandidate(
                  id: pid,
                  username: (profile['username'] as String? ?? '').trim(),
                  displayName: name,
                  avatarUrl: profile['avatar_url'] as String?,
                ),
              );
            }
          }
        }
        final canSend =
            (myRole == 'owner' || myRole == 'admin') || !isAnnouncement;
        final gName = (room?['name'] as String?)?.isNotEmpty == true
            ? room!['name'] as String
            : null;
        final gAvatarUrl = room?['avatar_url'] as String?;
        final pinnedId = room?['pinned_message_id'] as String?;
        final rawPinnedCreatedAt =
            room?['pinned_message_created_at'] as String?;
        final pinnedCreatedAt = rawPinnedCreatedAt != null
            ? DateTime.tryParse(rawPinnedCreatedAt)?.toUtc()
            : null;
        setState(() {
          _participantNames = names;
          _participantAvatars = avatars;
          _mentionCandidates = mentionCandidates;
          _isGroupAnnouncementOnly = isAnnouncement;
          _canSendInGroupAnnouncement = canSend;
          _myGroupRole = myRole;
          // Cutoff tak diketahui dari detail tidak menghapus seed lokal
          // room yang sama yang sudah terbukti.
          if (myHistoryKnown) {
            _myHistoryClearedAt = myHistoryClearedAt;
            _historyClearedKnown = true;
          }
          _pinnedMessageId = pinnedId;
          _pinnedMessageCreatedAt = pinnedCreatedAt;
          if (gName != null && gName.isNotEmpty) {
            _resolvedChatName = gName;
            _resolvedAvatarInitial = gName[0].toUpperCase();
          }
          if (gAvatarUrl != null) {
            _resolvedAvatarUrl = gAvatarUrl;
          }
        });
        _subscribeRoomPinnedMessage();
        unawaited(
          _checkGroupMembersKeyTrust(
            participantNames: names,
            currentUserId: currentUserId,
          ),
        );
      }
    } catch (_) {
      // C20: throw getGroupDetails tetap menampilkan karantina-saja.
      if (_isCurrentRoom(generation, roomId)) {
        unawaited(
          _checkGroupMembersKeyTrust(
            participantNames: const {},
            currentUserId: ref.read(authProvider).user?.id,
          ),
        );
      }
    }
  }

  double _lastBottomInset = 0.0;

  void _onScrollChanged() {
    final hasClients = _scrollController.hasClients;
    if (hasClients &&
        _scrollController.position.pixels < kChatNearBottomThresholdPx &&
        _newMessageCount.value > 0) {
      _newMessageCount.value = 0;
    }
    final shouldShow =
        hasClients &&
        shouldShowChatScrollToBottomButton(
          pixels: _scrollController.position.pixels,
          minScrollExtent: _scrollController.position.minScrollExtent,
          newMessageCount: _newMessageCount.value,
        );
    if (_showScrollButton.value != shouldShow) {
      _showScrollButton.value = shouldShow;
    }
    if (hasClients &&
        !_isJumpingToMessage.value &&
        _scrollController.position.maxScrollExtent > 0 &&
        _scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 300) {
      unawaited(_loadOlderMessagesIfNeeded());
    }
  }

  Future<void> _loadOlderMessagesIfNeeded() async {
    if (_isLoadingOlderMessages || !mounted) return;
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    final repo = ref.read(chatRepositoryProvider);
    if (!repo.hasMoreOlderMessages(roomId)) return;

    setState(() => _isLoadingOlderMessages = true);
    try {
      await repo.loadOlderMessages(roomId);
    } catch (_) {
    } finally {
      if (_isCurrentRoom(generation, roomId)) {
        setState(() => _isLoadingOlderMessages = false);
      }
    }
  }

  void _onComposerFocusChanged() {
    if (_composerFocusNode.hasFocus) {
      final isNearBottom =
          !_scrollController.hasClients ||
          _scrollController.position.pixels < kChatNearBottomThresholdPx;
      if (isNearBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _scrollToBottom();
          }
        });
      }
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final bottomInset = MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0;
      final keyboardOpened = bottomInset > 0 && _lastBottomInset == 0;
      _lastBottomInset = bottomInset;

      if (keyboardOpened) {
        if (_isEmojiPickerOpen) {
          _composerKey.currentState?.closeEmojiPicker();
          setState(() => _isEmojiPickerOpen = false);
        }
        final isNearBottom =
            !_scrollController.hasClients ||
            _scrollController.position.pixels < 150;
        if (isNearBottom) {
          _scrollToBottom();
        }
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _isGroup = widget.isGroup;
    if (!LocalMessageDatabase.instance.isDecoy) {
      _groupKeyConflictSub = GroupKeyDistributionService
          .instance
          .onGroupKeyConflictChanged
          .listen((event) {
            if (!mounted ||
                !_effectiveIsGroup ||
                event.groupId != widget.chatId) {
          return;
        }
        unawaited(_loadGroupParticipants());
        if (event.autoApplied) {
          unawaited(
                ref
                    .read(chatRepositoryProvider)
                    .retryTargetedGroupMessages(
                  roomId: event.groupId,
                  senderId: event.senderId,
                  keyId: event.keyId,
                ),
          );
        }
      });
    }
    _hiddenCallIds = Set<String>.from(
      _hiddenCallsMemoryCache[widget.chatId] ??
          CallRepository.getCachedHiddenCallIds(widget.chatId),
    );
    _entryLastReadAt = widget.initialLastReadAt;
    _seedRoomLocalState(widget.chatId, _roomGeneration);
    _inChatSearchFocusNode = FocusNode();
    _composerFocusNode = FocusNode();
    _composerFocusNode.addListener(_onComposerFocusChanged);
    _controller = ChatScreenController(
      chatId: widget.chatId,
      effectiveOtherUserId: widget.otherUserId,
      getOtherUserId: () => _effectiveOtherUserId,
      ref: ref,
      composerFocusNode: _composerFocusNode,
      isKeyboardVisible: () =>
          (MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0) > 0,
      isMounted: () => mounted,
      hasExpiringMessages: () {
        if (!mounted) return false;
        final msgs = ref.read(chatMessagesProvider(widget.chatId)).valueOrNull;
        if (msgs == null) return false;
        return msgs.any((m) => m.autoDeleteAt != null);
      },
      otherLastSeenNotifier: _otherLastSeenNotifier,
    );
    _controller.addListener(_onControllerChanged);
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScrollChanged);
    // C24/R9: epoch sesi draf dibuka SINKRON di initState — bukan post-frame —
    // agar ketikan/dispose sebelum frame pertama tidak memakai epoch 0 basi.
    _draftSessionEpoch = ref
        .read(chatDraftsProvider.notifier)
        .enterRoomDraftSession(widget.chatId);
    _restoreDraftAndListenText();
    // Tandai room ini sebagai aktif agar listener notifikasi pesan tahu
    // untuk tidak memunculkan notif saat user sedang melihat percakapan.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        final roomId = widget.chatId;
        final generation = _roomGeneration;
        ref.read(activeRoomOwnerTokenProvider.notifier).state = _roomOwnerToken;
        ref.read(activeRoomIdProvider.notifier).state = roomId;
        unawaited(NotificationService.cancelMessageNotification(roomId));
        try {
          unawaited(
            ref.read(chatRepositoryProvider).syncRoomMessagesNow(roomId),
          );
        } catch (_) {}
        if (_effectiveIsGroup) {
          ref
              .read(chatRepositoryProvider)
              .getRoomEncryptionVersionFresh(
                roomId,
                forceRefresh: true,
              )
              .then((ver) {
            if (_isCurrentRoom(generation, roomId)) {
              ref
                  .read(e2eeRoomStatusProvider(roomId).notifier)
                      .configureForRoom(isGroup: true, encryptionVersion: ver);
            }
          });
        } else {
          final repo = ref.read(chatRepositoryProvider);
          repo
              .getRoomEncryptionVersionFresh(
                roomId,
                forceRefresh: true,
              )
              .then((ver) async {
            var effectiveVer = ver;
            final peerId = _resolvedOtherUserId;
            if (ProtocolV2Service.instance.isEnabled &&
                ProtocolV2Service.instance.isEngineReady &&
                peerId != null &&
                effectiveVer < 2) {
              final upgraded = await repo.upgradeDirectRoomToV2IfCapable(
                roomId: roomId,
                peerUserId: peerId,
              );
              if (upgraded) effectiveVer = 2;
            }
            if (_isCurrentRoom(generation, roomId)) {
              ref
                  .read(e2eeRoomStatusProvider(roomId).notifier)
                  .configureForRoom(
                    isGroup: false,
                    encryptionVersion: effectiveVer,
                    peerUserId: peerId ?? _effectiveOtherUserId,
                  );
            }
          });
        }

        if (widget.initialSharedFiles != null &&
            widget.initialSharedFiles!.isNotEmpty) {
          _handleInitialSharedFiles(widget.initialSharedFiles!);
        }
        if (widget.jumpToMessageId != null) {
          _jumpToMessage(widget.jumpToMessageId!, fromBottom: true);
        }
      }
    });
    _controller.start();
    _resolveMissingRoomMetadata();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      bool executed = false;
      void runTasks() {
        if (!executed && mounted) {
          executed = true;
          _performPostEntranceTasks();
        }
      }

      if (route != null &&
          route.animation != null &&
          !route.animation!.isCompleted) {
        void onStatus(AnimationStatus status) {
          if (status == AnimationStatus.completed) {
            route.animation?.removeStatusListener(onStatus);
            runTasks();
          }
        }

        route.animation!.addStatusListener(onStatus);
        // Fallback safety jika animation listener tidak terpanggil dalam 350ms
        Future.delayed(const Duration(milliseconds: 350), runTasks);
      } else {
        runTasks();
      }
    });
  }

  Future<void> _performPostEntranceTasks() async {
    if (!mounted) return;
    // C24 slice B: tugas masuk room lama yang belum selesai saat State
    // dipakai ulang tidak menandai/menampilkan apa pun di room baru.
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    final isGroup = _effectiveIsGroup;
    final otherUserId = widget.otherUserId;
    final repo = ref.read(chatRepositoryProvider);
    if (_entryLastReadAt == null && !LocalMessageDatabase.instance.isDecoy) {
      final preEntryLocalLastRead = _preEntryLocalLastReadFuture != null
          ? await _preEntryLocalLastReadFuture
          : null;
      final repoLastRead = await repo.getMyLastRead(roomId);
      final myLastRead = ChatRepository.resolveEffectiveLastReadAt(
        serverLastReadAt: repoLastRead,
        localLastReadAt: preEntryLocalLastRead,
      );
      if (_isCurrentRoom(generation, roomId) && myLastRead != null) {
        setState(() => _entryLastReadAt = myLastRead);
        final currentUserId =
            ref.read(authProvider).user?.id ??
            Supabase.instance.client.auth.currentUser?.id;
        _tryJumpToOldestUnread(
          ref.read(chatMessagesProvider(roomId)).valueOrNull,
          currentUserId,
        );
      }
    }
    if (!_isCurrentRoom(generation, roomId)) return;
    _hasCompletedEntranceReadSnapshot = true;
    final initialMsgsAsync = ref.read(chatMessagesProvider(roomId));
    final initialRoomRow = (ref.read(chatRoomsProvider).valueOrNull ?? const [])
        .cast<Map<String, dynamic>?>()
        .firstWhere((r) => r?['id'] == roomId, orElse: () => null);
    final unreadCount = (initialRoomRow?['unreadCount'] as num?)?.toInt() ?? 0;
    final shouldDefer = shouldDeferInitialMarkRoomRead(
      hasStreamData: initialMsgsAsync.hasValue,
      visibleMessages: initialMsgsAsync.valueOrNull,
      hasUnreadExpectation: unreadCount > 0,
    );
    if (shouldDefer) {
      _hasPendingAutoRead = true;
    } else {
      _hasPendingAutoRead = false;
      ref.read(chatActionsProvider).markRoomRead(roomId);
    }

    await _controller.loadRoomSettings();
    if (!_isCurrentRoom(generation, roomId)) return;

    // Best-effort purge pesan kedaluwarsa saat pertama buka chat
    try {
      await repo.purgeExpiredMessages(targetRoomId: roomId);
    } catch (_) {}
    if (!isGroup) {
      _otherLastRead = await repo.getOtherParticipantLastRead(roomId);
      if (_isCurrentRoom(generation, roomId) && _otherLastRead != null) {
        ref
            .read(otherParticipantLastReadProvider(roomId).notifier)
            .updateReadAt(_otherLastRead!);
        setState(() {});
      }
    }
    if (!_isCurrentRoom(generation, roomId)) return;
    if (isGroup) {
      _loadGroupParticipants();
    }
    if (!isGroup && roomId != 'room_welcome_mekaar') {
      final targetUserId = _effectiveOtherUserId ?? otherUserId;
      if (targetUserId != null) {
        final lastSeen = await repo.getLastSeen(targetUserId);
        if (!_isCurrentRoom(generation, roomId)) return;
        _otherLastSeenNotifier.value = lastSeen;
        unawaited(_checkPeerKeyTrust());
      }
      repo.updateLastSeen();
    }
  }

  Future<void> _checkPeerKeyTrust() async {
    if (!mounted || _effectiveIsGroup) {
      return;
    }
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    final peerId = _effectiveOtherUserId ?? widget.otherUserId;
    final ownerId = ref.read(authProvider).user?.id ?? '';
    if (peerId == null || peerId.isEmpty || ownerId.isEmpty) return;

    try {
      String? peerPub;
      String? peerEdPub;
      var usedV2Identity = false;
      int? freezeGen;
      if (ProtocolV2Service.instance.isEnabled &&
          ProtocolV2Service.instance.isEngineReady &&
          await ref
              .read(chatRepositoryProvider)
              .isRoomProtocolV2Active(roomId)) {
        freezeGen = ProtocolV2Service.instance.currentPeerFreezeGeneration(
          peerId,
        );
        final v2Id = await ProtocolV2Service.instance.refreshPeerIdentity(
          peerId,
        );
        if (v2Id != null) {
          peerPub = base64Encode(v2Id.x25519);
          peerEdPub = base64Encode(v2Id.ed25519);
          usedV2Identity = true;
        }
      }
      if (peerPub == null || peerPub.isEmpty) {
        final peerKeys = await E2eeService.instance.getPeerPublicKeys(peerId);
        peerPub = peerKeys.x25519PublicKey;
        peerEdPub = peerKeys.ed25519IdentityKey;
      }
      if (!_isCurrentRoom(generation, roomId)) return;
      final namespaceChanged = _isUsingV2KeyTrust != usedV2Identity;
      _isUsingV2KeyTrust = usedV2Identity;
      if (namespaceChanged && _isCurrentRoom(generation, roomId)) {
        setState(() => _peerKeyTrust = null);
      }
      if (!_isCurrentRoom(generation, roomId)) return;
      // C22: peerPub kosong/sidik jari kosong bukan "aman tanpa banner" —
      // tampilkan status belum terperiksa (dismiss terblokir sidik jari
      // kosong), sama seperti error trust/pubkey pada catch di bawah.
      if (peerPub == null || peerPub.isEmpty) {
        _showPeerKeyCheckFailedBanner(generation, roomId);
        return;
      }
      final fp = E2eeService.getPublicKeyFingerprint(peerPub);
      if (fp.isEmpty) {
        _showPeerKeyCheckFailedBanner(generation, roomId);
        return;
      }
      final edFp = (peerEdPub != null && peerEdPub.isNotEmpty)
          ? E2eeService.getPublicKeyFingerprint(peerEdPub)
          : null;
      final eval = await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
        ownerUserId: ownerId,
        peerUserId: peerId,
        currentFingerprint: fp,
        currentEd25519Fingerprint: edFp,
        namespace: usedV2Identity ? KeyTrustNamespace.v2 : KeyTrustNamespace.v1,
      );
      if (usedV2Identity) {
        await ProtocolV2Service.instance.syncPeerIdentityFreezeStateSerialized(
          peerId,
          eval,
          expectedGeneration: freezeGen,
        );
      }
      if (!_isCurrentRoom(generation, roomId)) return;
      if (eval.hasKeyChanged || eval.shouldShowBanner) {
        unawaited(
          ref
              .read(chatRepositoryProvider)
              .invalidateDirectRoomKeyAndRetry(
                roomId: roomId,
                peerUserId: peerId,
                refreshV2: usedV2Identity,
              ),
        );
      }
      if (_isCurrentRoom(generation, roomId)) {
        setState(() => _peerKeyTrust = eval);
      }
    } catch (_) {
      // C22: error trust/pubkey 1:1 tidak ditelan tanpa banner.
      _showPeerKeyCheckFailedBanner(generation, roomId);
    }
  }

  /// C22: banner jujur "belum terperiksa" untuk peerPub kosong / error
  /// trust — bukan menganggap aman; dismiss terblokir sidik jari kosong.
  void _showPeerKeyCheckFailedBanner([int? generation, String? roomId]) {
    if (generation != null && roomId != null) {
      if (!_isCurrentRoom(generation, roomId)) return;
    } else if (!mounted) {
      return;
    }
    setState(
      () => _peerKeyTrust = const PeerKeyEvaluation(
        status: PeerKeyTrustStatus.unverified,
        currentFingerprint: '',
        shouldShowBanner: true,
      ),
    );
  }

  Future<void> _dismissKeyChangedBanner() async {
    final eval = _peerKeyTrust;
    final peerId = _effectiveOtherUserId ?? widget.otherUserId;
    final ownerId = ref.read(authProvider).user?.id ?? '';
    if (peerId == null || peerId.isEmpty || ownerId.isEmpty) return;

    if (_isUsingV2KeyTrust && ProtocolV2Service.instance.isEnabled) {
      // Jangan pernah memanggil acceptVerifiedPeerIdentityChange diam-diam dari
      // tombol tutup banner atau mengakui perubahan kunci terverifikasi/Ed25519
      // tanpa verifikasi eksplisit.
      PeerKeyTrustRecord? storedRecord;
      try {
        storedRecord = await E2eeKeyTrustService.instance.readRecordStrict(
          ownerUserId: ownerId,
          peerUserId: peerId,
          namespace: KeyTrustNamespace.v2,
        );
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Gagal memeriksa status verifikasi kunci. Coba lagi.',
          );
        }
        return;
      }
      if (!mounted) return;
      if (shouldBlockKeyBannerDismiss(
        eval: eval,
        storedRecord: storedRecord,
        isPeerFrozen: ProtocolV2Service.instance.isPeerFrozen(peerId),
      )) {
        unawaited(_handleShowSafetyNumber());
        return;
      }
      await E2eeKeyTrustService.instance.acknowledgeKeyChange(
        ownerUserId: ownerId,
        peerUserId: peerId,
        currentFingerprint: eval!.currentFingerprint,
        currentEd25519Fingerprint: eval.currentEd25519Fingerprint,
        namespace: KeyTrustNamespace.v2,
      );
      if (mounted) {
        setState(() {
          _peerKeyTrust = PeerKeyEvaluation(
            status: eval.status,
            currentFingerprint: eval.currentFingerprint,
            previousFingerprint: eval.previousFingerprint,
            verifiedAtUtc: eval.verifiedAtUtc,
            shouldShowBanner: false,
            currentEd25519Fingerprint: eval.currentEd25519Fingerprint,
            previousEd25519Fingerprint: eval.previousEd25519Fingerprint,
            hasEd25519Changed: eval.hasEd25519Changed,
            ed25519Verified: eval.ed25519Verified,
          );
        });
      }
      return;
    }

    if (eval == null) return;
    // C20: dismiss 1:1 v1 wajib cek karantina pengirim ini (satu sumber
    // kebenaran; guest hanya menyaring grup cloaked) + record strict —
    // acknowledge tidak boleh mengakui kandidat yang belum terverifikasi.
    final visibility = await QuarantineVisibility.load(
      senderId: peerId,
      cloakedGroupIds: ref.read(authProvider).isGuestActive
          ? ref.read(cloakedRoomIdsProvider)
          : const {},
    );
    PeerKeyTrustRecord? storedV1;
    try {
      storedV1 = await E2eeKeyTrustService.instance.readRecordStrict(
        ownerUserId: ownerId,
        peerUserId: peerId,
        namespace: KeyTrustNamespace.v1,
      );
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal memeriksa status verifikasi kunci. Coba lagi.',
        );
      }
      return;
    }
    if (!mounted) return;
    if (shouldBlockKeyBannerDismiss(
      eval: eval,
      storedRecord: storedV1,
      hasActiveQuarantine: visibility.blocksDismiss,
    )) {
      unawaited(_handleShowSafetyNumber());
      return;
    }
    try {
      await E2eeKeyTrustService.instance.acknowledgeKeyChange(
        ownerUserId: ownerId,
        peerUserId: peerId,
        currentFingerprint: eval.currentFingerprint,
        currentEd25519Fingerprint: eval.currentEd25519Fingerprint,
        namespace: KeyTrustNamespace.v1,
      );
    } catch (_) {
      // C22: error tulis trust tidak ditelan; banner tetap tampil.
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal menyimpan status pemeriksaan kunci. Coba lagi.',
        );
      }
      return;
    }
    await ref
        .read(chatRepositoryProvider)
        .invalidateDirectRoomKeyAndRetry(
          roomId: widget.chatId,
          peerUserId: peerId,
          refreshV2: false,
        );
    if (mounted) {
      setState(() {
        _peerKeyTrust = PeerKeyEvaluation(
          status: eval.status,
          currentFingerprint: eval.currentFingerprint,
          previousFingerprint: eval.previousFingerprint,
          verifiedAtUtc: eval.verifiedAtUtc,
          shouldShowBanner: false,
          currentEd25519Fingerprint: eval.currentEd25519Fingerprint,
          previousEd25519Fingerprint: eval.previousEd25519Fingerprint,
          hasEd25519Changed: eval.hasEd25519Changed,
          ed25519Verified: eval.ed25519Verified,
        );
      });
    }
  }

  /// Mengevaluasi kunci identitas anggota grup E2EE v1 via trust store (KG-05).
  /// C20/R7: karantina dicek PERTAMA dan mandiri dari pubkey/trust — kandidat
  /// karantina-saja (pubkey tak terambil, error trust/storage, anggota di luar
  /// daftar peserta, grup >25 anggota) tetap terlihat dan memblokir dismiss.
  Future<void> _checkGroupMembersKeyTrust({
    required Map<String, String> participantNames,
    required String? currentUserId,
  }) async {
    if (!mounted || !_effectiveIsGroup) {
      return;
    }
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    final ownerId = currentUserId ?? ref.read(authProvider).user?.id ?? '';
    if (ownerId.isEmpty) return;

    // C20 satu sumber kebenaran: error = checkFailed fail-closed, guest
    // hanya menyaring grup cloaked ini, pengirim bukan peserta ikut.
    final visibility = await QuarantineVisibility.load(
      groupId: roomId,
      cloakedGroupIds: ref.read(authProvider).isGuestActive
          ? ref.read(cloakedRoomIdsProvider)
          : const {},
    );
    if (!_isCurrentRoom(generation, roomId)) return;
    final quarantineBySender = visibility.bySender;
    final quarantineCheckFailed = visibility.checkFailed;

    final memberIds = visibility
        .memberIdsToEvaluate(
          participantIds: participantNames.keys,
          ownerId: ownerId,
        )
        .toList();
    if (memberIds.isEmpty && !quarantineCheckFailed) {
      if (_isCurrentRoom(generation, roomId)) {
        setState(() => _changedGroupMemberKeys = const []);
      }
      return;
    }

    final changed =
        <
          ({
      String userId,
      String displayName,
      PeerKeyEvaluation evaluation,
      int? preferredKeyId,
      bool hasActiveQuarantine,
          })
        >[];
    for (final memberId in memberIds) {
      if (!_isCurrentRoom(generation, roomId)) return;
      final candidates = quarantineBySender[memberId] ?? const [];
      final hasActiveQuarantine = candidates.isNotEmpty;
      final preferredKeyId = hasActiveQuarantine
          ? candidates.map((c) => c.keyId).reduce((a, b) => a > b ? a : b)
          : null;
      PeerKeyEvaluation? eval;
      var checkFailed = quarantineCheckFailed;
      String? fp;
      String? edFp;
      try {
        final peerKeys =
            await E2eeService.instance.getPeerPublicKeys(memberId);
        final peerPub = peerKeys.x25519PublicKey;
        final peerEdPub = peerKeys.ed25519IdentityKey;
        if (peerPub != null && peerPub.isNotEmpty) {
          final computed = E2eeService.getPublicKeyFingerprint(peerPub);
          if (computed.isNotEmpty) fp = computed;
        }
        if (peerEdPub != null && peerEdPub.isNotEmpty) {
          edFp = E2eeService.getPublicKeyFingerprint(peerEdPub);
        }
      } catch (_) {
        checkFailed = true;
      }
      if (fp != null) {
        try {
          eval = await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
            ownerUserId: ownerId,
            peerUserId: memberId,
            currentFingerprint: fp,
            currentEd25519Fingerprint: edFp,
            namespace: KeyTrustNamespace.v1,
          );
        } catch (_) {
          // C22/R8: error trust tidak ditelan menjadi tanpa-banner.
          checkFailed = true;
        }
      } else {
        // C22: peerPub anggota kosong = belum terperiksa (banner jujur),
        // bukan diam-diam aman — sama seperti error pubkey/trust.
        checkFailed = true;
      }
      if (eval == null && (hasActiveQuarantine || checkFailed)) {
        eval = PeerKeyEvaluation(
          status: PeerKeyTrustStatus.unverified,
          currentFingerprint: fp ?? '',
          shouldShowBanner: true,
          currentEd25519Fingerprint:
              edFp ??
              (hasActiveQuarantine
                  ? candidates.first.identityEd25519Fingerprint
                  : null),
          hasEd25519Changed: hasActiveQuarantine,
        );
      }
      if (eval != null &&
          (eval.shouldShowBanner || hasActiveQuarantine || checkFailed)) {
        changed.add((
          userId: memberId,
          displayName: participantNames[memberId] ?? 'Anggota',
          evaluation: eval,
          preferredKeyId: preferredKeyId,
          // checkFailed ikut memblokir dismiss (fail-closed).
          hasActiveQuarantine: hasActiveQuarantine || checkFailed,
        ));
      }
    }
    if (memberIds.isEmpty && quarantineCheckFailed) {
      changed.add((
        userId: '',
        displayName: 'Anggota',
        evaluation: const PeerKeyEvaluation(
          status: PeerKeyTrustStatus.unverified,
          currentFingerprint: '',
          shouldShowBanner: true,
        ),
        preferredKeyId: null,
        hasActiveQuarantine: true,
      ));
    }

    // C20 / R7: Prioritaskan changedFromVerified > hasActiveQuarantine > lainnya.
    changed.sort((a, b) {
      int rank(
        ({
          String userId,
          String displayName,
          PeerKeyEvaluation evaluation,
          int? preferredKeyId,
          bool hasActiveQuarantine,
        })
        item,
      ) {
        if (item.evaluation.status == PeerKeyTrustStatus.changedFromVerified) {
          return 0;
        }
        if (item.hasActiveQuarantine) return 1;
        return 2;
      }

      return rank(a).compareTo(rank(b));
    });

    if (_isCurrentRoom(generation, roomId)) {
      setState(() => _changedGroupMemberKeys = changed);
    }
  }

  Future<void> _confirmAndDismissKeyChangedBanner({
    required bool isDanger,
    required Future<void> Function() onConfirmed,
  }) async {
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Tutup peringatan kunci?',
      message:
          'Perubahan kunci kontak ini akan ditandai sudah diperiksa, tanpa verifikasi sidik jari.',
      isDestructive: isDanger,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Tandai Sudah Diperiksa'),
        ),
      ],
    );
    if (confirmed == true) {
      await onConfirmed();
    }
  }

  Future<void> _dismissGroupKeyChangedBanner() async {
    final ownerId = ref.read(authProvider).user?.id ?? '';
    if (ownerId.isEmpty) return;
    // C20/R7: cek ulang karantina SELURUH grup saat dismiss (satu sumber
    // kebenaran) — daftar banner basi tidak boleh mengakui kandidat baru.
    final visibility = await QuarantineVisibility.load(
      groupId: widget.chatId,
      cloakedGroupIds: ref.read(authProvider).isGuestActive
          ? ref.read(cloakedRoomIdsProvider)
          : const {},
    );
    if (visibility.blocksDismiss) return;
    final items = List.of(_changedGroupMemberKeys);
    for (final item in items) {
      PeerKeyTrustRecord? stored;
      var hasQuarantine = item.hasActiveQuarantine;
      try {
        stored = await E2eeKeyTrustService.instance.readRecordStrict(
          ownerUserId: ownerId,
          peerUserId: item.userId,
          namespace: KeyTrustNamespace.v1,
        );
        hasQuarantine =
            hasQuarantine || visibility.senderIds.contains(item.userId);
      } catch (_) {
        // C20 / R7: Fail-closed bila pembacaan trust/karantina gagal.
        return;
      }
      if (shouldBlockKeyBannerDismiss(
        eval: item.evaluation,
        storedRecord: stored,
        hasActiveQuarantine: hasQuarantine,
      )) {
        return;
      }
    }
    try {
      for (final item in items) {
        await E2eeKeyTrustService.instance.acknowledgeKeyChange(
          ownerUserId: ownerId,
          peerUserId: item.userId,
          currentFingerprint: item.evaluation.currentFingerprint,
          currentEd25519Fingerprint: item.evaluation.currentEd25519Fingerprint,
        );
      }
    } catch (_) {
      // C22: error tulis trust tidak ditelan; banner tetap tampil.
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal menyimpan status pemeriksaan kunci. Coba lagi.',
        );
      }
      return;
    }
    if (mounted) {
      setState(() => _changedGroupMemberKeys = const []);
    }
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  void _restoreDraftAndListenText() {
    if (widget.initialSharedText != null &&
        widget.initialSharedText!.trim().isNotEmpty) {
      _textController.text = widget.initialSharedText!.trim();
      _textController.selection = TextSelection.fromPosition(
        TextPosition(offset: _textController.text.length),
      );
    } else {
      final initialDraft = ref.read(chatDraftsProvider)[widget.chatId];
      if (initialDraft != null) {
        if (initialDraft.content.isNotEmpty) {
          _textController.text = initialDraft.content;
          _textController.selection = TextSelection.fromPosition(
            TextPosition(offset: initialDraft.content.length),
          );
        }
        if (initialDraft.replyToId != null) {
          _restoreRepliedMessage(initialDraft.replyToId!);
        }
      } else {
        final roomId = widget.chatId;
        final generation = _roomGeneration;
        LocalMessageDatabase.instance.getDraft(roomId).then((dbDraft) {
          if (!_isCurrentRoom(generation, roomId) || dbDraft == null) {
            return;
          }
          if (dbDraft.content.isNotEmpty && _textController.text.isEmpty) {
            setState(() {
              _textController.text = dbDraft.content;
              _textController.selection = TextSelection.fromPosition(
                TextPosition(offset: dbDraft.content.length),
              );
            });
          }
          if (dbDraft.replyToId != null && _replyMessage == null) {
            _restoreRepliedMessage(dbDraft.replyToId!);
          }
        });
      }
    }
    _textController.addListener(_onTextChanged);
  }

  Future<void> _loadRoomSettings() => _controller.loadRoomSettings();

  void _restoreRepliedMessage(String replyToId) async {
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    try {
      final msg = await LocalMessageDatabase.instance.getMessage(replyToId);
      // Reply draf room lama tidak tampil di room baru.
      if (_isCurrentRoom(generation, roomId) &&
          msg != null &&
          msg.roomId == roomId) {
        setState(() {
          _replyMessage = msg;
        });
      }
    } catch (_) {}
  }

  void _setReplyMessage(Message? msg) {
    setState(() {
      _replyMessage = msg;
      if (msg != null) {
        _editingMessage = null;
      }
    });
    ref
        .read(chatDraftsProvider.notifier)
        .setDraft(
          roomId: widget.chatId,
          content: _textController.text,
          replyToId: msg?.id,
          isBurnOnExit: _burnOnExit,
        );
  }

  void _onTextChanged() {
    final isTyping = _textController.text.isNotEmpty;
    ref.read(typingUsersProvider(widget.chatId).notifier).setTyping(isTyping);
    ref
        .read(chatDraftsProvider.notifier)
        .setDraftIfCurrentSession(
          roomId: widget.chatId,
          epoch: _draftSessionEpoch,
          content: _textController.text,
          replyToId: _replyMessage?.id,
          isBurnOnExit: _burnOnExit,
        );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _container = ProviderScope.containerOf(context, listen: false);
  }

  void _subscribeRoomPinnedMessage() {
    if (!_effectiveIsGroup || _roomPinChannel != null) return;
    final roomId = widget.chatId;
    final generation = _roomGeneration;
    try {
      final client = Supabase.instance.client;
      _roomPinChannel = client
          .channel('room_pin_$roomId')
          .onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'chat_rooms',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'id',
              value: roomId,
            ),
            callback: (payload) {
              if (!_isCurrentRoom(generation, roomId)) return;
              final newRec = payload.newRecord;
              final pinnedId = newRec['pinned_message_id'] as String?;
              final rawCreatedAt =
                  newRec['pinned_message_created_at'] as String?;
              final pinnedCreatedAt = rawCreatedAt != null
                  ? DateTime.tryParse(rawCreatedAt)?.toUtc()
                  : null;
              setState(() {
                _pinnedMessageId = pinnedId;
                _pinnedMessageCreatedAt = pinnedCreatedAt;
              });
            },
          )
          .subscribe();
    } catch (_) {}
  }

  Future<void> _handleTogglePinMessage(Message msg) async {
    if (msg.id == _pinnedMessageId) {
      await _confirmUnpinMessage();
      return;
    }
    try {
      final roomId = widget.chatId;
      final generation = _roomGeneration;
      final res = await ref
          .read(chatActionsProvider)
          .pinGroupMessage(roomId, msg.id);
      if (!_isCurrentRoom(generation, roomId)) return;
      final pinnedId = (res['pinned_message_id'] as String?) ?? msg.id;
      final rawCreatedAt = res['pinned_message_created_at'] as String?;
      setState(() {
        _pinnedMessageId = pinnedId;
        _pinnedMessageCreatedAt = rawCreatedAt != null
            ? DateTime.tryParse(rawCreatedAt)?.toUtc()
            : msg.createdAt.toUtc();
      });
      _clearSelection();
      MekaarSnackbar.success(context, 'Pesan disematkan');
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal menyematkan pesan. Pastikan Anda adalah pemilik atau admin grup.',
      );
    }
  }

  Future<void> _confirmUnpinMessage() async {
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Lepas Sematan',
      message: 'Lepas sematan pesan ini untuk semua anggota grup?',
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: MekaarColors.accentTextOf(context),
            textStyle: const TextStyle(fontWeight: FontWeight.w600),
          ),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: MekaarColors.textSecondaryOf(context),
            textStyle: const TextStyle(fontWeight: FontWeight.w500),
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Lepas'),
        ),
      ],
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(chatActionsProvider).pinGroupMessage(widget.chatId, null);
      if (!mounted) return;
      setState(() {
        _pinnedMessageId = null;
        _pinnedMessageCreatedAt = null;
      });
      _clearSelection();
      MekaarSnackbar.success(context, 'Sematan dilepas');
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Gagal melepas sematan pesan.');
    }
  }

  @override
  void dispose() {
    try {
      _groupKeyConflictSub?.cancel();
      _groupKeyConflictSub = null;
      _roomPinChannel?.unsubscribe();
      _roomPinChannel = null;
      WidgetsBinding.instance.removeObserver(this);
      _controller.removeListener(_onControllerChanged);

      final roomId = widget.chatId;
      final container = _container;
      final ownerToken = _roomOwnerToken;
      final draftEpoch = _draftSessionEpoch;
      final burnOnExit = _burnOnExit;
      final disposeCutoffUtc = DateTime.now().toUtc();
      final draftText = _textController.text;
      final draftReplyId = _replyMessage?.id;
      final didMarkReadOnPop = _didMarkReadOnPop;
      final lifecycleState = WidgetsBinding.instance.lifecycleState;

      String? capturedUid;
      bool capturedIsGuest = false;
      bool capturedIsDecoy = false;
      bool isLockActive = false;
      if (container != null) {
        try {
          final auth = container.read(authProvider);
          capturedUid = auth.user?.id;
          capturedIsGuest = auth.isGuestActive;
          capturedIsDecoy =
              auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy;
          isLockActive = container
              .read(autoLockControllerProvider)
              .isLockScreenActive;
        } catch (_) {}
      }
      // C24: niat mark-read tidak dibuang saat terkunci — flush tertunda
      // menjalankannya sesudah unlock sesi yang sama (lifecycle saat
      // terkunci boleh bukan resumed).
      final shouldMarkRead = !didMarkReadOnPop &&
          (isLockActive ||
              shouldMarkRoomReadOnDispose(
                didMarkReadOnPop: didMarkReadOnPop,
                isLockScreenActive: false,
                lifecycleState: lifecycleState,
              ));
      Set<String> pendingToCommit = const {};
      if (container != null) {
        try {
          pendingToCommit = Set<String>.from(
            container.read(pendingHiddenMessagesProvider(roomId)),
          );
        } catch (_) {}
      }

      if (burnOnExit) {
        _triggerBurnOnExit();
      }
      _controller.dispose();
      _searchDebounceTimer?.cancel();
      _inChatSearchFocusNode.dispose();
      _composerFocusNode.removeListener(_onComposerFocusChanged);
      _composerFocusNode.dispose();
      _otherLastSeenNotifier.dispose();
      _textController.dispose();
      _searchController.dispose();
      _scrollController.dispose();
      _showScrollButton.dispose();
      _newMessageCount.dispose();
      _bottomAreaHeight.dispose();
      _isJumpingToMessage.dispose();
      _flashTimer?.cancel();
      _flashId.dispose();
      // Commit instan untuk pesan yang sedang dalam masa tunggu Undo sebelum layar ditutup (UX-11)
      for (final timer in _pendingHideTimers.values) {
        timer.cancel();
      }
      _pendingHideTimers.clear();

      if (container != null) {
        // C24 / R9: Tunda seluruh mutasi provider Riverpod ke microtask berikutnya
        // dengan guard sesi penuh agar mutasi dispose lama tidak menghidupkan sesi lama.
        unawaited(
          Future<void>.microtask(() {
            bool isSameSession() {
              if (capturedUid == null || capturedUid.isEmpty) return false;
              try {
                final auth = container.read(authProvider);
                final nowDecoy =
                    auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy;
                return auth.user?.id == capturedUid &&
                    auth.isGuestActive == capturedIsGuest &&
                    nowDecoy == capturedIsDecoy;
              } catch (_) {
                return false;
              }
            }

            bool isLockedNow() {
              try {
                return container
                    .read(autoLockControllerProvider)
                    .isLockScreenActive;
              } catch (_) {
                return true;
              }
            }

            bool isSameUnlockedSession() => isSameSession() && !isLockedNow();

            void dropCapturedPending() {
              // Bersihkan hanya id tangkapan sesi lama agar tidak bocor
              // sebagai pending-hidden sesi baru; pending baru utuh.
              try {
                final currentPending =
                    container.read(pendingHiddenMessagesProvider(roomId));
                container
                    .read(pendingHiddenMessagesProvider(roomId).notifier)
                    .state = currentPending.difference(pendingToCommit);
              } catch (_) {}
            }

            void commitCapturedPending() {
              if (pendingToCommit.isEmpty) return;
              try {
                for (final id in pendingToCommit) {
                  unawaited(
                    container
                        .read(chatActionsProvider)
                        .hideMessageForMe(id, roomId: roomId),
                  );
                }
                dropCapturedPending();
              } catch (_) {}
            }

            try {
              if (container.read(activeRoomOwnerTokenProvider) == ownerToken &&
                  container.read(activeRoomIdProvider) == roomId) {
                container.read(activeRoomIdProvider.notifier).state = null;
                container.read(activeRoomOwnerTokenProvider.notifier).state =
                    null;
              }
            } catch (_) {}

            // C24: satu flush untuk draf + mark-read + pending. Saat
            // terkunci ketiganya DITUNDA (bukan dibuang) sampai unlock
            // sesi yang sama; sesi berganti = dibuang aman tanpa menulis
            // ke sesi baru, dan semua listener dilepas (tidak bocor).
            void flushAll() {
              try {
                if (burnOnExit) {
                  container.read(chatActionsProvider).stopLiveLocationShare();
                  unawaited(
                    container
                        .read(chatDraftsProvider.notifier)
                        .deleteDraftUpTo(roomId, disposeCutoffUtc),
                  );
                } else {
                  container
                      .read(chatDraftsProvider.notifier)
                      .setDraftIfCurrentSession(
                        roomId: roomId,
                        epoch: draftEpoch,
                        content: draftText,
                        replyToId: draftReplyId,
                        isBurnOnExit: false,
                        flushNow: true,
                      );
                }
              } catch (_) {}
              if (shouldMarkRead) {
                try {
                  container.read(chatActionsProvider).markRoomRead(roomId);
                  container.read(chatRoomsProvider.notifier).refreshRooms();
                } catch (_) {}
              }
              commitCapturedPending();
            }

            if (isSameUnlockedSession()) {
              flushAll();
              return;
            }
            if (!(isSameSession() && isLockedNow())) {
              // Sesi sudah berganti/logout: jangan tulis apa pun ke sesi
              // baru; pending tangkapan dibersihkan tanpa commit.
              dropCapturedPending();
              return;
            }
            final notifier = container
                .read(autoLockControllerProvider)
                .sessionUnlockedNotifier;
            var settled = false;
            late final void Function() onUnlocked;
            ProviderSubscription<dynamic>? authSub;
            void settle({required bool flush}) {
              if (settled) return;
              settled = true;
              notifier.removeListener(onUnlocked);
              authSub?.close();
              authSub = null;
              if (flush && isSameUnlockedSession()) {
                flushAll();
              } else {
                dropCapturedPending();
              }
            }

            onUnlocked = () {
              if (!notifier.value) return;
              settle(flush: true);
            };
            notifier.addListener(onUnlocked);
            // Listener unlock tidak bocor: perubahan sesi (logout/ganti
            // PIN/user) menyelesaikan penundaan dan melepas listener.
            try {
              authSub = container.listen<dynamic>(authProvider, (_, __) {
                if (!isSameSession()) settle(flush: false);
              });
            } catch (_) {
              // Container sudah dibuang: lepas listener, buang aman.
              settle(flush: false);
            }
          }),
        );
      }
    } finally {
      super.dispose();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _controller.pauseBackgroundTimers();
      _wasKeyboardOpenOnPause =
          _composerFocusNode.hasFocus ||
          ((MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0) > 0);
      if (_burnOnExit) {
        // Kebijakan anti-forensik A1: saat background/inactive jangan pernah
        // memicu Burn-on-Exit; cukup pastikan tidak ada draf room burn tersimpan di disk.
        ref.read(chatDraftsProvider.notifier).deleteDraft(widget.chatId);
      } else {
        ref
            .read(chatDraftsProvider.notifier)
            .setDraft(
              roomId: widget.chatId,
              content: _textController.text,
              replyToId: _replyMessage?.id,
              isBurnOnExit: false,
              flushNow: true,
            );
      }
    } else if (state == AppLifecycleState.resumed) {
      _controller.resumeBackgroundTimers();
      // Evaluasi ulang jadwal pembersihan & sinkronisasi pengaturan saat kembali ke room
      // (purgeExpiredMessages & reconnectActiveRoomStreams sudah dijalankan terpusat di MekaarApp).
      unawaited(_controller.loadRoomSettings());
      if (_hasPendingAutoRead) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_hasPendingAutoRead) return;
          final canAutoRead = shouldAutoMarkRoomRead(
            mounted: mounted,
            lifecycleState: WidgetsBinding.instance.lifecycleState,
            isCurrentRoute: ModalRoute.of(context)?.isCurrent == true,
          );
          if (canAutoRead) {
            _hasPendingAutoRead = false;
            ref.read(chatActionsProvider).markRoomRead(widget.chatId);
          }
        });
      }
      if (_wasKeyboardOpenOnPause && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            // Pulihkan fokus dan tampilkan kembali keyboard virtual IME pasca lock screen (Standar Telegram)
            if (!_composerFocusNode.hasFocus) {
              _composerFocusNode.requestFocus();
            } else {
              // Jika focus node masih terdaftar hasFocus di memori Flutter,
              // lakukan re-attachment dengan IME Android melalui unfocus -> requestFocus -> TextInput.show
              _composerFocusNode.unfocus();
              Future.delayed(const Duration(milliseconds: 50), () {
                if (mounted && _composerFocusNode.canRequestFocus) {
                  _composerFocusNode.requestFocus();
                  SystemChannels.textInput.invokeMethod('TextInput.show');
                }
              });
            }
          }
        });
      }
    }
  }

  Future<void> _handleV1IdentityConflictAction() async {
    OwnIdentityFingerprintStatus status;
    try {
      status = await E2eeService.instance.inspectOwnIdentityFingerprints(
        refreshServer: true,
      );
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.warning(
        context,
        'Gagal memeriksa status kunci perangkat: ${ErrorResolver.resolve(e)}',
        actionLabel: 'Coba Lagi',
        onAction: () {
          if (mounted) {
            unawaited(_handleV1IdentityConflictAction());
          }
        },
      );
      return;
    }
    if (!mounted) return;
    if (status.errorMessage != null && !status.isConflict) {
      MekaarSnackbar.warning(
        context,
        'Status kunci perangkat belum dapat dikonfirmasi. Periksa koneksi lalu coba lagi.',
        actionLabel: 'Coba Lagi',
        onAction: () {
          if (mounted) {
            unawaited(_handleV1IdentityConflictAction());
          }
        },
      );
      return;
    }
    if (!status.isConflict) {
      await ref
          .read(e2eeRoomStatusProvider(widget.chatId).notifier)
          .retry(isGroup: _effectiveIsGroup);
      return;
    }
    final choice = await SafetyNumberSheet.showV1IdentityConflictDialog(
      context,
      status: status,
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case V1IdentityConflictChoice.publishThisDeviceKey:
        try {
          await E2eeService.instance
              .resolveIdentityConflictByPublishingThisDevice();
          final peerId = _effectiveOtherUserId ?? widget.otherUserId;
          if (peerId != null && peerId.isNotEmpty) {
            await ref
                .read(chatRepositoryProvider)
                .invalidateDirectRoomKeyAndRetry(
                  roomId: widget.chatId,
                  peerUserId: peerId,
                  refreshV2: false,
                );
          }
          await ref
              .read(e2eeRoomStatusProvider(widget.chatId).notifier)
              .retry(isGroup: _effectiveIsGroup);
          if (mounted) {
            MekaarSnackbar.success(
              context,
              'Kunci perangkat ini telah dipublikasikan.',
            );
          }
        } catch (e) {
          if (mounted) {
            MekaarSnackbar.error(
              context,
              'Gagal mempublikasikan kunci perangkat: ${ErrorResolver.resolve(e)}',
            );
          }
        }
      case V1IdentityConflictChoice.stopUsingThisDevice:
        await ref.read(authProvider.notifier).logout();
    }
  }

  Future<void> _triggerBurnOnExit() => _controller.triggerBurnOnExit();

  Future<void> _handleShowSafetyNumber() async {
    var peerId = _resolvedOtherUserId ?? widget.otherUserId;
    if (peerId == null || peerId.isEmpty) {
      try {
        peerId = await ref
            .read(chatRepositoryProvider)
            .resolveDirectPeerId(widget.chatId);
      } catch (_) {}
    }
    if (peerId == null || peerId.isEmpty || !mounted) {
      if (mounted) {
        MekaarSnackbar.info(context, 'Identitas lawan bicara belum tersedia.');
      }
      return;
    }
    if (!ProtocolV2Service.instance.isEngineReady) {
      await ProtocolV2Service.instance.waitForInFlightBootstrap(
        timeout: const Duration(seconds: 2),
      );
      if (!mounted) return;
    }
    if (!ProtocolV2Service.instance.isEngineReady) {
      MekaarSnackbar.info(
        context,
        'Mesin Protokol v2 belum siap. Coba lagi sebentar.',
      );
      return;
    }
    try {
      final freezeGen = ProtocolV2Service.instance.currentPeerFreezeGeneration(
        peerId,
      );
      final peerIdentity = await ProtocolV2Service.instance.refreshPeerIdentity(
        peerId,
      );
      if (peerIdentity == null || !mounted) {
        if (mounted) {
          MekaarSnackbar.info(
            context,
            'Kunci Protokol v2 lawan bicara belum tersedia.',
          );
        }
        return;
      }
      final safetyNumber = await ProtocolV2Service.instance.computeSafetyNumber(
        peerX25519: peerIdentity.x25519,
        peerEd25519: peerIdentity.ed25519,
      );
      final ownerId = ref.read(authProvider).user?.id ?? '';
      final xFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(peerIdentity.x25519),
      );
      final edFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(peerIdentity.ed25519),
      );
      var isVerified = _peerKeyTrust?.isVerified ?? false;
      if (ownerId.isNotEmpty && xFp.isNotEmpty) {
        final eval = await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: xFp,
          currentEd25519Fingerprint: edFp.isNotEmpty ? edFp : null,
          namespace: KeyTrustNamespace.v2,
        );
        await ProtocolV2Service.instance.syncPeerIdentityFreezeStateSerialized(
          peerId,
          eval,
          expectedGeneration: freezeGen,
        );
        isVerified = eval.isVerified;
        if (mounted) {
          setState(() => _peerKeyTrust = eval);
        }
      }
      if (!mounted) return;
      final ownStatus = await ProtocolV2Service.instance
          .inspectOwnV2IdentityFingerprints();
      if (!mounted) return;
      final resolvedPeerId = peerId;
      final peerDisplayName = _resolvedChatName ?? widget.chatName;
      await SafetyNumberSheet.show(
        context,
        peerDisplayName: peerDisplayName,
        safetyNumber: safetyNumber,
        isVerified: isVerified,
        myLocalFingerprint: ownStatus.localFingerprint,
        myServerFingerprint: ownStatus.serverFingerprint,
        myIdentitySyncStatus: ownStatus.status,
        onMarkVerified: ownerId.isEmpty
            ? null
            : () async {
                final acceptRes = await ProtocolV2Service.instance
                    .acceptVerifiedPeerIdentityChange(
                      resolvedPeerId,
                      expectedX25519Fingerprint: xFp,
                      expectedEd25519Fingerprint: edFp.isNotEmpty ? edFp : null,
                      markAsVerified: true,
                    );
                if (!acceptRes.isSuccess) {
                  if (mounted) {
                    MekaarSnackbar.warning(
                      context,
                      acceptRes.errorMessage ??
                          'Sidik jari lawan gagal diverifikasi. Pengiriman tetap dibekukan.',
                    );
                    unawaited(_checkPeerKeyTrust());
                  }
                  return;
                }
                await ref
                    .read(chatRepositoryProvider)
                    .invalidateDirectRoomKeyAndRetry(
                      roomId: widget.chatId,
                      peerUserId: resolvedPeerId,
                      refreshV2: true,
                    );
                if (mounted) {
                  Navigator.of(context).pop();
                  unawaited(_checkPeerKeyTrust());
                }
              },
        onRequestSessionOverwrite:
            ProtocolV2Service.instance.isEnabled &&
                    ProtocolV2Service.instance.isEngineReady
                ? () async {
                    try {
                      final outcome = await ProtocolV2Service.instance
                          .overwritePeerSessionWithExplicitConsent(
                        peerUserId: resolvedPeerId,
                        requestExplicitUserConsent: () =>
                            SafetyNumberSheet.showSessionOverwriteConfirmation(
                          context,
                          peerDisplayName: peerDisplayName,
                        ),
                      );
                      if (!mounted) return;
                      switch (outcome) {
                        case SessionOverwriteConsentOutcome.overwritten:
                          await ref
                              .read(chatRepositoryProvider)
                              .invalidateDirectRoomKeyAndRetry(
                                roomId: widget.chatId,
                                peerUserId: resolvedPeerId,
                                refreshV2: true,
                              );
                          if (!mounted) return;
                          Navigator.of(context).pop();
                          MekaarSnackbar.success(
                            context,
                            'Sesi enkripsi 1:1 berhasil diperbarui.',
                          );
                        case SessionOverwriteConsentOutcome.timedOut:
                          MekaarSnackbar.info(
                            context,
                            'Waktu konfirmasi habis. Sesi lama dipertahankan.',
                          );
                        case SessionOverwriteConsentOutcome.declinedByUser:
                          break;
                      }
                    } catch (e) {
                      if (!mounted) return;
                      MekaarSnackbar.error(
                        context,
                        'Gagal mengatur ulang sesi: ${ErrorResolver.resolve(e)}',
                      );
                    }
                  }
                : null,
      );
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal memuat nomor keamanan: $e');
      }
    }
  }

  void _handleSend() async {
    final text = _textController.text.trim();
    if (text.isEmpty) return;

    // Tactile Feedback 0ms: Pemicuan getaran ringan instan saat tombol diketuk
    HapticService.trigger(MekaarHapticIntent.selection);

    final actions = ref.read(chatActionsProvider);

    // ──── Mode 1: Edit Pesan ────
    if (_editingMessage != null) {
      final msgToEdit = _editingMessage!;
      if (!actions.canEdit(msgToEdit, isGuardianRoom: widget.isGuardian)) {
        final reason =
            actions.getEditRestrictionReason(
              msgToEdit,
              isGuardianRoom: widget.isGuardian,
            ) ??
            'Batas waktu edit pesan telah berakhir.';
        setState(() => _editingMessage = null);
        MekaarSnackbar.warning(
          context,
          '$reason Teks tetap tersimpan di kolom ketik dan dapat dikirim sebagai pesan baru.',
          duration: const Duration(seconds: 4),
        );
        return;
      }

      final originalText = text;
      final originalMsg = msgToEdit;

      _textController.clear();
      setState(() => _editingMessage = null);
      ref.read(typingUsersProvider(widget.chatId).notifier).setTyping(false);

      try {
        await actions.editMessage(
          msgToEdit.id,
          text,
          isGuardianRoom: widget.isGuardian,
        );
      } catch (e) {
        if (mounted) {
          setState(() {
            _textController.text = originalText;
            _editingMessage = originalMsg;
          });
          MekaarSnackbar.error(
            context,
            'Gagal menyimpan pesan: ${ErrorResolver.resolve(e)}',
          );
        }
      }
      return;
    }

    // ──── Mode 2: Kirim Pesan Baru (Optimistic UI 0ms Latency) ────
    final textToSend = text;
    final replyToMessage = _replyMessage;
    final isViewOnceToSend = _isViewOnce;

    // Pengosongan Input Bar & Reset State UI Secara Instan (0ms Delay bagi Pengguna)
    _textController.clear();
    setState(() {
      _replyMessage = null;
    });
    ref.read(typingUsersProvider(widget.chatId).notifier).setTyping(false);
    unawaited(ref.read(chatRepositoryProvider).updateLastSeen());
    ref.read(chatDraftsProvider.notifier).deleteDraft(widget.chatId);

    // Buat pesan optimistik agar bubble langsung muncul seketika di layar
    final currentUserId = Supabase.instance.client.auth.currentUser?.id ?? '';
    final tempId = 'temp_${DateTime.now().millisecondsSinceEpoch}';
    final now = DateTime.now().toUtc();
    final optimisticMessage = Message(
      id: tempId,
      roomId: widget.chatId,
      senderId: currentUserId,
      content: textToSend,
      type: MessageType.text,
      isViewOnce: isViewOnceToSend,
      replyToId: replyToMessage?.id,
      createdAt: now,
      updatedAt: now,
      isSending: true,
    );

    _hasJumpedToUnread = true;
    if (_entryLastReadAt != null && mounted) {
      setState(() => _entryLastReadAt = null);
    }
    ref
        .read(pendingMessagesProvider(widget.chatId).notifier)
        .addPending(optimisticMessage);
    _scrollToBottom();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _scrollToBottom();
      }
    });

    // Mutasi lokal list room agar pesan langsung tampil di daftar percakapan (0 ms)
    ref
        .read(chatRoomsProvider.notifier)
        .updateLastMessageLocally(
          roomId: widget.chatId,
          previewText: textToSend,
          timestamp: now,
          isFromOtherUser: false,
          isCurrentlyInRoom: true,
          isSending: true,
        );

    try {
      final sentMessage = await actions.sendMessage(
        widget.chatId,
        textToSend,
        type: MessageType.text,
        isViewOnce: isViewOnceToSend,
        replyToId: replyToMessage?.id,
        autoDeleteHours: _autoDeleteHours,
        autoDeleteMinutes: _autoDeleteMinutes > 0 ? _autoDeleteMinutes : null,
        scheduledWipeTargetAt: _scheduledWipeTargetAt,
        isGroup: _effectiveIsGroup,
      );

      // Sinkronkan timestamp server & status terkirim (bukan pending) ke daftar obrolan
      ref
          .read(chatRoomsProvider.notifier)
          .updateLastMessageLocally(
            roomId: widget.chatId,
            previewText: textToSend,
            timestamp: sentMessage.createdAt,
            isFromOtherUser: false,
            isCurrentlyInRoom: true,
            isSending: false,
          );

      // Setelah terkirim ke server, hapus item pending sementara
      if (mounted) {
        ref
            .read(pendingMessagesProvider(widget.chatId).notifier)
            .removePending(tempId);
        if (_pendingFailedSend != null && _textController.text.trim().isEmpty) {
          _restorePendingFailedSend();
        }
      }
    } catch (e) {
      unawaited(
        ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
      );
      // Fail-Safe Restoration: pulihkan ke composer hanya bila kosong agar teks baru tidak tertimpa (A2)
      if (mounted) {
        ref
            .read(pendingMessagesProvider(widget.chatId).notifier)
            .removePending(tempId);
        final recovery = resolveFailedSendRecovery(
          currentComposerText: _textController.text,
          failedText: textToSend,
          failedReplyMessage: replyToMessage,
          failedIsViewOnce: isViewOnceToSend,
          existingBuffer: _pendingFailedSend,
        );
        if (recovery.restoredToComposer) {
          setState(() {
            _textController.text = textToSend;
            _textController.selection = TextSelection.collapsed(
              offset: textToSend.length,
            );
            _replyMessage = replyToMessage;
            _isViewOnce = isViewOnceToSend;
          });
          ref
              .read(chatDraftsProvider.notifier)
              .setDraft(
                roomId: widget.chatId,
                content: textToSend,
                replyToId: replyToMessage?.id,
                isBurnOnExit: _burnOnExit,
                flushNow: true,
              );
          if (e is ProtocolV2DowngradeBlockedException) {
            final peerName = _resolvedChatName ?? widget.chatName;
            unawaited(() async {
              final shouldRetry =
                  await SafetyNumberSheet.showDowngradeConfirmation(
                context,
                peerDisplayName: peerName,
                isRoomLockedV2: true,
                blockReason: e.reason,
              );
              if (shouldRetry && mounted) {
                final uid = ref.read(authProvider).user?.id;
                var retryOk = false;
                if (uid != null && uid.isNotEmpty) {
                  retryOk =
                      await ProtocolV2Service.instance.retryBootstrap();
                }
                if (!mounted) return;
                if (retryOk &&
                    ProtocolV2Service.instance.isEngineReady &&
                    _textController.text == textToSend) {
                  _handleSend();
                } else if (_textController.text != textToSend) {
                  MekaarSnackbar.info(
                    context,
                    'Teks di kolom pesan sudah berubah, jadi tidak '
                    'dikirim otomatis. Periksa lalu kirim manual.',
                  );
                } else {
                  // Coba Lagi yang gagal lagi tidak boleh diam (R2).
                  final reason = ProtocolV2Service
                      .instance.bootstrapStateNotifier.value.safeReasonLabel;
                  MekaarSnackbar.error(
                    context,
                    'Enkripsi v2 masih belum siap ($reason). '
                    'Teks Anda tetap di kolom pesan.',
                    duration: const Duration(seconds: 6),
                  );
                }
              }
            }());
          } else if (e is GroupSenderKeyDistributionException) {
            MekaarSnackbar.error(
              context,
              e.toUserMessage(),
              duration: const Duration(seconds: 6),
              actionLabel: 'Coba lagi',
              onAction: () {
                if (mounted) _handleSend();
              },
            );
          } else if (e is ProtocolV2PendingApprovalException ||
              ProtocolV2Service.isPendingApprovalBundleError(e)) {
            MekaarSnackbar.info(context, ErrorResolver.resolve(e));
          } else {
            MekaarSnackbar.error(
              context,
              'Gagal mengirim pesan: ${ErrorResolver.resolve(e)}',
            );
          }
        } else {
          _pendingFailedSend = recovery.buffered;
          if (e is ProtocolV2DowngradeBlockedException) {
            MekaarSnackbar.error(
              context,
              ErrorResolver.resolve(e),
              duration: const Duration(seconds: 6),
              actionLabel: 'Pulihkan',
              onAction: () {
                if (mounted) {
                  _restorePendingFailedSend();
                }
              },
            );
          } else if (e is GroupSenderKeyDistributionException) {
            MekaarSnackbar.error(
              context,
              e.toUserMessage(),
              duration: const Duration(seconds: 6),
              actionLabel: 'Pulihkan',
              onAction: () {
                if (mounted) {
                  _restorePendingFailedSend();
                }
              },
            );
          } else if (e is ProtocolV2PendingApprovalException ||
              ProtocolV2Service.isPendingApprovalBundleError(e)) {
            MekaarSnackbar.info(context, ErrorResolver.resolve(e));
          } else {
            MekaarSnackbar.error(
              context,
              'Gagal mengirim pesan: ${ErrorResolver.resolve(e)}. Teks gagal tersimpan sementara.',
              duration: const Duration(seconds: 6),
              actionLabel: 'Pulihkan',
              onAction: () {
                if (mounted) {
                  _restorePendingFailedSend();
                }
              },
            );
          }
        }
      }
    }
  }

  Future<void> _handleInitialSharedFiles(List<String> filePaths) =>
      ChatMediaHandler.handleInitialSharedFiles(
        context,
        ref: ref,
        filePaths: filePaths,
        onSendMedia: _handleSendMedia,
      );

  Future<void> _handleSendMedia(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
    String? mediaKind,
    bool preSanitized = false,
  }) => ChatMediaHandler.sendMedia(
    context,
    ref: ref,
    chatId: widget.chatId,
    isGroup: _effectiveIsGroup,
    otherUserId: _effectiveOtherUserId,
    file: file,
    type: type,
    caption: caption,
    isViewOnce: isViewOnce ?? _isViewOnce,
    mediaKind: mediaKind,
    preSanitized: preSanitized,
    albumId: albumId,
    replyMessage: _replyMessage,
    autoDeleteHours: _autoDeleteHours,
    autoDeleteMinutes: _autoDeleteMinutes > 0 ? _autoDeleteMinutes : null,
    scheduledWipeTargetAt: _scheduledWipeTargetAt,
    onScrollToBottom: _scrollToBottom,
    onAfterSend: () {
      if (mounted && _replyMessage != null) {
        setState(() => _replyMessage = null);
      }
    },
  );

  Future<void> _handleSendLocation({double? latitude, double? longitude}) =>
      ChatMediaHandler.sendLocation(
        context,
        ref: ref,
        chatId: widget.chatId,
        isGroup: _effectiveIsGroup,
        autoDeleteHours: _autoDeleteHours,
        autoDeleteMinutes: _autoDeleteMinutes > 0 ? _autoDeleteMinutes : null,
        scheduledWipeTargetAt: _scheduledWipeTargetAt,
        onScrollToBottom: _scrollToBottom,
        latitude: latitude,
        longitude: longitude,
      );

  Future<void> _handleShareLiveLocation(int durationMinutes) =>
      ChatMediaHandler.shareLiveLocation(
        context,
        ref: ref,
        chatId: widget.chatId,
        durationMinutes: durationMinutes,
      );

  void _scrollToBottom({bool animate = true}) {
    _hasJumpedToUnread = true;
    if (_scrollController.hasClients) {
      if (animate) {
        _scrollController.animateTo(
          0.0,
          duration: MekaarMotion.counter,
          curve: Curves.easeOut,
        );
      } else {
        _scrollController.jumpTo(0.0);
      }
    }
  }

  /// Melompat satu kali ke pesan unread tertua saat pertama kali masuk room (UX-08).
  /// Tidak akan membajak posisi scroll jika pengguna sudah fokus mengetik atau
  /// menggulir secara manual.
  void _tryJumpToOldestUnread(List<Message>? messages, String? currentUserId) {
    if (_hasJumpedToUnread ||
        _entryLastReadAt == null ||
        widget.jumpToMessageId != null) {
      return;
    }
    if (messages == null || messages.isEmpty || currentUserId == null) {
      return;
    }
    if (_composerFocusNode.hasFocus ||
        (_scrollController.hasClients &&
            _scrollController.position.pixels > 24)) {
      _hasJumpedToUnread = true;
      return;
    }

    final pendingHidden = ref.read(
      pendingHiddenMessagesProvider(widget.chatId),
    );
    final oldestUnread = findOldestVisibleUnreadMessage(
      messages: messages,
      currentUserId: currentUserId,
      entryLastReadAt: _entryLastReadAt!,
      isGroup: _effectiveIsGroup,
      hiddenMessageIds: pendingHidden,
    );
    _hasJumpedToUnread = true;
    if (oldestUnread != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _composerFocusNode.hasFocus ||
            (_scrollController.hasClients &&
                _scrollController.position.pixels > 24)) {
          return;
        }
        _jumpToMessage(
          oldestUnread.id,
          fromBottom: true,
          duration: Duration.zero,
          triggerHaptic: false,
        );
      });
    }
  }

  void _navigatePreviousHit(List<SearchHit> hits) {
    if (hits.isEmpty) return;
    if (_activeHitIndex + 1 < hits.length) {
      setState(() => _activeHitIndex++);
      _jumpToMessage(hits[_activeHitIndex].messageId, fromBottom: true);
    } else {
      HapticService.trigger(MekaarHapticIntent.warning);
    }
  }

  void _navigateNextHit(List<SearchHit> hits) {
    if (hits.isEmpty) return;
    if (_activeHitIndex > 0) {
      setState(() => _activeHitIndex--);
      _jumpToMessage(hits[_activeHitIndex].messageId, fromBottom: true);
    } else {
      HapticService.trigger(MekaarHapticIntent.warning);
    }
  }

  Future<void> _jumpToMessage(
    String id, {
    bool fromBottom = false,
    Duration? duration,
    bool triggerHaptic = true,
  }) async {
    // 1. Cek apakah pesan sudah termuat di list obrolan aktif
    final currentMsgs =
        ref.read(chatMessagesProvider(widget.chatId)).valueOrNull ?? [];
    var exists = currentMsgs.any((m) => m.id == id);

    // 2. Jika belum termuat di memori aktif, muat dari SQLite lokal atau Supabase
    if (!exists) {
      final loaded = await ref
          .read(chatRepositoryProvider)
          .ensureMessageLoaded(widget.chatId, id);
      if (loaded != null) {
        exists = true;
        try {
          await WidgetsBinding.instance.endOfFrame;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }
    }

    if (!mounted) return;

    final nowUtc = DateTime.now().toUtc();
    final updatedDbMsgs =
        (ref.read(chatMessagesProvider(widget.chatId)).valueOrNull ?? [])
            .where(
              (m) =>
                  m.autoDeleteAt == null || !m.autoDeleteAt!.isBefore(nowUtc),
            )
            .toList();
    final dbIds = {for (final m in updatedDbMsgs) m.id};
    final activePending = ref
        .read(pendingMessagesProvider(widget.chatId))
        .where(
          (p) =>
              !dbIds.contains(p.id) &&
              (p.autoDeleteAt == null || p.autoDeleteAt!.isAfter(nowUtc)),
        )
        .toList();
    final pendingHidden = ref.read(
      pendingHiddenMessagesProvider(widget.chatId),
    );
    final updatedMsgs = [
      ...updatedDbMsgs,
      ...activePending,
    ].where((m) => !pendingHidden.contains(m.id)).toList();
    final rawCalls =
        ref.read(chatCallsProvider(widget.chatId)).valueOrNull ?? [];
    final currentCalls = _hiddenCallIds.isEmpty
        ? rawCalls
        : rawCalls.where((c) => !_hiddenCallIds.contains(c.id)).toList();
    final currentUserId =
        ref.read(authProvider).user?.id ??
        Supabase.instance.client.auth.currentUser?.id;

    final entries = ChatMessageListView.buildItemEntries(
      updatedMsgs,
      currentCalls,
      entryLastReadAt: _entryLastReadAt,
      currentUserId: currentUserId,
      isGroup: _effectiveIsGroup,
    );
    String targetKeyId = id;
    final targetIndex = entries.indexWhere((e) {
      if (e.kind == ChatItemKind.message && e.message?.id == id) {
        return true;
      }
      if (e.kind == ChatItemKind.mediaAlbum &&
          (e.albumMessages?.any((m) => m.id == id) ?? false)) {
        targetKeyId = e.albumMessages!.first.id;
        return true;
      }
      return false;
    });

    if (!mounted) return;
    if (targetIndex == -1) {
      if (duration != Duration.zero) {
        MekaarSnackbar.info(
          context,
          'Pesan asli tidak ditemukan atau belum dapat dimuat.',
        );
      }
      return;
    }

    final ok = await jumpToKeyedItem(
      context: context,
      controller: _scrollController,
      itemKey: ChatKeyRegistry.getKeyForScope(_keyRegistryScope, targetKeyId),
      startFromBottom: fromBottom,
      targetIndex: targetIndex,
      totalItems: entries.length,
      duration: duration,
      shouldCancel: duration == Duration.zero
          ? () => _composerFocusNode.hasFocus
          : null,
      onJumpingChanged: (isJumping) {
        if (mounted) _isJumpingToMessage.value = isJumping;
      },
    );
    if (!mounted) return;
    if (!ok) {
      if (duration != Duration.zero) {
        MekaarSnackbar.info(
          context,
          'Pesan asli tidak ditemukan atau belum dapat dimuat.',
        );
      }
      return;
    }
    if (triggerHaptic) {
      HapticService.trigger(MekaarHapticIntent.selection);
    }
    _flashId.value = targetKeyId;
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) _flashId.value = null;
    });
  }

  void _hideMessagesWithUndo(List<String> messageIds, {required String label}) {
    if (messageIds.isEmpty) return;
    final idsSet = messageIds.toSet();
    final notifier = ref.read(
      pendingHiddenMessagesProvider(widget.chatId).notifier,
    );
    notifier.state = {...notifier.state, ...idsSet};

    final timerKey = messageIds.join(',');
    Timer? commitTimer;
    commitTimer = Timer(const Duration(seconds: 5), () async {
      _pendingHideTimers.remove(timerKey);
      if (mounted) {
        MekaarSnackbar.hide(context);
      }
      for (final id in messageIds) {
        try {
          await ref
              .read(chatActionsProvider)
              .hideMessageForMe(id, roomId: widget.chatId);
        } catch (_) {}
      }
      if (mounted) {
        notifier.state = notifier.state.difference(idsSet);
      }
    });
    _pendingHideTimers[timerKey] = commitTimer;

    MekaarSnackbar.undo(
      context,
      label,
      onUndo: () {
        commitTimer?.cancel();
        _pendingHideTimers.remove(timerKey);
        notifier.state = notifier.state.difference(idsSet);
        if (mounted) {
          MekaarSnackbar.hide(context);
        }
      },
    );
  }

  void _handleDeleteMessage(Message msg) {
    _clearSelection();
    _hideMessagesWithUndo([msg.id], label: 'Pesan disembunyikan untuk Anda');
  }

  void _handleUnsendMessage(Message msg) {
    ChatDeletionDialogs.confirmUnsingleMessage(
      context,
      ref: ref,
      roomId: widget.chatId,
      message: msg,
      isGuardian: widget.isGuardian,
    );
  }

  Future<void> _handleRequestResendMessage(Message msg) async {
    if (_inFlightResendRequestIds.contains(msg.id)) return;
    final currentUserId = ref.read(authProvider).user?.id;
    final dbMessages =
        ref.read(chatMessagesProvider(widget.chatId)).valueOrNull ??
        const <Message>[];
    final pendingMessages = ref.read(pendingMessagesProvider(widget.chatId));
    final markers = GroupResendMarkerResolver.resolve(
      messages: [...dbMessages, ...pendingMessages],
      currentUserId: currentUserId,
      isGroup: _effectiveIsGroup,
      inFlightRequestedMessageIds: _inFlightResendRequestIds,
    );
    if (markers[msg.id]?.requestedByMe == true) return;
    if (msg.autoDeleteAt != null &&
        !msg.autoDeleteAt!.toUtc().isAfter(DateTime.now().toUtc())) {
      MekaarSnackbar.info(
        context,
        'Pesan sudah kedaluwarsa dan tidak dapat diminta kirim ulang.',
      );
      return;
    }

    setState(() {
      _inFlightResendRequestIds.add(msg.id);
    });
    try {
      await ref
          .read(chatActionsProvider)
          .sendMessage(
            widget.chatId,
            GroupE2eeService.groupResendRequestText,
            type: MessageType.text,
            replyToId: msg.id,
            autoDeleteHours: _autoDeleteHours,
            autoDeleteMinutes: _autoDeleteMinutes > 0
                ? _autoDeleteMinutes
                : null,
            scheduledWipeTargetAt: _scheduledWipeTargetAt,
            maxAutoDeleteAtUtc: msg.autoDeleteAt,
            isGroup: _effectiveIsGroup,
          );
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Gagal mengirim permintaan kirim ulang.');
    } finally {
      if (mounted) {
        setState(() {
          _inFlightResendRequestIds.remove(msg.id);
        });
      }
    }
  }

  final Set<String> _inFlightApproveResendIds = <String>{};

  Future<void> _handleApproveResendMessage(Message originalMsg) async {
    if (_inFlightApproveResendIds.contains(originalMsg.id)) return;
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      barrierDismissible: true,
      title: 'Kirim Ulang Pesan?',
      message: _effectiveIsGroup
          ? 'Kirim ulang isi pesan ini sebagai pesan baru agar anggota yang sempat kehilangan kunci dapat membacanya?'
          : 'Kirim ulang isi pesan ini sebagai pesan baru agar penerima dapat membacanya?',
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Kirim Ulang'),
        ),
      ],
    );
    if (confirmed != true || !mounted) return;
    if (_inFlightApproveResendIds.contains(originalMsg.id)) return;
    final currentUserId = ref.read(authProvider).user?.id;
    final dbMessages =
        ref.read(chatMessagesProvider(widget.chatId)).valueOrNull ??
        const <Message>[];
    final pendingMessages = ref.read(pendingMessagesProvider(widget.chatId));
    final markers = GroupResendMarkerResolver.resolve(
      messages: [...dbMessages, ...pendingMessages],
      currentUserId: currentUserId,
      isGroup: _effectiveIsGroup,
    );
    if (markers[originalMsg.id]?.canApprove != true) return;
    if (originalMsg.autoDeleteAt != null &&
        !originalMsg.autoDeleteAt!.toUtc().isAfter(DateTime.now().toUtc())) {
      MekaarSnackbar.info(
        context,
        'Pesan sudah kedaluwarsa dan tidak dapat dikirim ulang.',
      );
      return;
    }
    _inFlightApproveResendIds.add(originalMsg.id);
    try {
      await ref
          .read(chatActionsProvider)
          .sendMessage(
            widget.chatId,
            originalMsg.content,
            mediaUrl: originalMsg.mediaUrl,
            type: originalMsg.type,
            replyToId: originalMsg.id,
            autoDeleteHours: _autoDeleteHours,
            autoDeleteMinutes: _autoDeleteMinutes > 0
                ? _autoDeleteMinutes
                : null,
            scheduledWipeTargetAt: _scheduledWipeTargetAt,
            maxAutoDeleteAtUtc: originalMsg.autoDeleteAt,
            isGroup: _effectiveIsGroup,
          );
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Gagal mengirim ulang pesan.');
    } finally {
      _inFlightApproveResendIds.remove(originalMsg.id);
    }
  }

  void _handleReactToMessage(Message msg, String emoji) {
    ref.read(chatActionsProvider).reactToMessage(msg.id, emoji);
  }

  Future<void> _handleSaveToVault(Message msg) =>
      ChatFileActionHandler.saveToVault(
        context,
        ref: ref,
        roomId: widget.chatId,
        message: msg,
        isGroup: _effectiveIsGroup,
        participantNames: _participantNames,
        effectiveChatName: _effectiveChatName,
      );

  Future<void> _handleDownloadSelectedFiles(
    List<Message> downloadableMessages,
  ) => ChatFileActionHandler.downloadSelectedFiles(
    context,
    downloadableMessages: downloadableMessages,
    onCompleted: _clearSelection,
  );

  Future<void> _handleSaveSelectedToVault(List<Message> savableMessages) =>
      ChatFileActionHandler.saveSelectedToVault(
        context,
        ref: ref,
        roomId: widget.chatId,
        savableMessages: savableMessages,
        isGroup: _effectiveIsGroup,
        participantNames: _participantNames,
        effectiveChatName: _effectiveChatName,
        onCompleted: _clearSelection,
      );

  void _handleForwardMessage(Message msg) {
    ChatForwardSheet.show(
      context,
      ref: ref,
      currentRoomId: widget.chatId,
      messages: [msg],
    );
  }

  void _replyToSelectedMessage(List<Message> allMessages) {
    if (_selectedMessageIds.length != 1) return;
    final msgId = _selectedMessageIds.first;
    Message? targetMsg;
    for (final m in allMessages) {
      if (m.id == msgId) {
        targetMsg = m;
        break;
      }
    }
    if (targetMsg == null) return;
    _setReplyMessage(targetMsg);
    _clearSelection();
  }

  void _copySelectedMessages(List<Message> allMessages) {
    final selectedMsgs = allMessages
        .where((m) => _selectedMessageIds.contains(m.id))
        .toList();
    // Urutkan kronologis dari paling awal ke paling baru
    selectedMsgs.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final textPieces = selectedMsgs
        .where(
          (m) =>
              m.type == MessageType.text &&
              !m.isDeleted &&
              !m.isViewOnce &&
              !E2eeSentinelPresenter.isSentinel(m.content) &&
              m.content.trim().isNotEmpty,
        )
        .map((m) => m.content)
        .toList();

    if (textPieces.isEmpty) {
      MekaarSnackbar.info(context, 'Tidak ada teks yang dapat disalin.');
      _clearSelection();
      return;
    }

    unawaited(MekaarClipboardService.copySensitive(textPieces.join('\n\n')));
    HapticService.trigger(MekaarHapticIntent.selection);
    MekaarSnackbar.success(
      context,
      textPieces.length == 1
          ? 'Pesan disalin (otomatis terhapus dalam 45 dtk)'
          : '${textPieces.length} pesan disalin (otomatis terhapus dalam 45 dtk)',
    );
    _clearSelection();
  }

  void _confirmDeleteSingleCall(CallModel call) {
    _selectedMessageIds.clear();
    _selectedCallIds.clear();
    _selectedCallIds.add(call.id);
    _confirmDeleteSelectedItems([]);
  }

  void _confirmDeleteSelectedItems(List<Message> allMessages) {
    final currentUserId = ref.read(authProvider).user?.id;
    final selectedMsgs = allMessages
        .where((m) => _selectedMessageIds.contains(m.id))
        .toList();
    final canDeleteForEveryone = selectedMsgs.any(
      (m) => m.senderId == currentUserId,
    );

    // Jika seluruh pesan yang dipilih bukan milik sendiri (hanya pesan lawan bicara),
    // langsung sembunyikan dengan Undo tanpa membuka dialog konfirmasi (UX-11).
    if (!canDeleteForEveryone &&
        selectedMsgs.isNotEmpty &&
        _selectedCallIds.isEmpty) {
      final ids = selectedMsgs.map((m) => m.id).toList();
      _clearSelection();
      _hideMessagesWithUndo(
        ids,
        label: ids.length == 1
            ? 'Pesan disembunyikan untuk Anda'
            : '${ids.length} pesan disembunyikan untuk Anda',
      );
      return;
    }

    ChatDeletionDialogs.confirmDeleteSelectedItems(
      context,
      ref: ref,
      roomId: widget.chatId,
      otherParticipantName: _effectiveChatName,
      isGroup: _effectiveIsGroup,
      selectedMessages: selectedMsgs,
      selectedCallIds: _selectedCallIds,
      onHideCalls: _hideSelectedCalls,
      onSelectionCleared: _clearSelection,
      onHideMessagesWithUndo: _hideMessagesWithUndo,
    );
  }

  void _forwardSelectedMessages(
    List<Message> allMessages, {
    required RoomForwardingProtection? forwardingProtection,
  }) {
    if (forwardingProtection?.effective ?? false) {
      MekaarSnackbar.warning(
        context,
        'Penerusan pesan dibatasi di obrolan ini.',
      );
      return;
    }

    final selectedMsgs = allMessages
        .where((m) => _selectedMessageIds.contains(m.id))
        .toList();
    selectedMsgs.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    ChatForwardSheet.show(
      context,
      ref: ref,
      currentRoomId: widget.chatId,
      messages: selectedMsgs,
      onForwardCompleted: _clearSelection,
    );
  }

  Future<T?> _pushNamedWithoutActiveRoom<T>(
    String routeName, {
    Object? arguments,
  }) async {
    // Kosongkan sementara agar notifikasi pesan masuk tetap berbunyi/muncul
    // saat pengguna berada di layar anak (panggilan, setelan, detail, dsb)
    ref.read(activeRoomIdProvider.notifier).state = null;
    try {
      return await Navigator.pushNamed<T>(
        context,
        routeName,
        arguments: arguments,
      );
    } finally {
      if (mounted) {
        ref.read(activeRoomOwnerTokenProvider.notifier).state = _roomOwnerToken;
        ref.read(activeRoomIdProvider.notifier).state = widget.chatId;
      }
    }
  }

  void _handleGroupSenderTap(String senderId) {
    final currentUserId =
        ref.read(authProvider).user?.id ??
        Supabase.instance.client.auth.currentUser?.id;
    if (senderId == currentUserId) {
      _pushNamedWithoutActiveRoom(AppRoutes.profile);
      return;
    }

    final senderName = _participantNames[senderId] ?? 'Anggota';
    final initial = senderName.isNotEmpty ? senderName[0].toUpperCase() : 'U';

    final contacts = ref.read(userContactsProvider).valueOrNull ?? const [];
    final contact = contacts.cast<ContactItem?>().firstWhere(
      (c) => c?.contactUserId == senderId,
      orElse: () => null,
    );

    final dmRoomId = contact?.roomId ?? '';
    final isGuardian = contact?.isGuardian ?? false;

    _pushNamedWithoutActiveRoom(
      AppRoutes.contactSettings,
      arguments: {
        'roomId': dmRoomId,
        'chatName': senderName,
        'chatAvatar': initial,
        'otherUserId': senderId,
        'isGuardian': isGuardian,
      },
    );
  }

  void _initiateCall(String callType) {
    final currentUserId = ref.read(authProvider).user?.id;
    final otherId = _effectiveOtherUserId;
    if (currentUserId == null || otherId == null) {
      MekaarSnackbar.error(
        context,
        'Panggilan tidak tersedia untuk obrolan ini.',
      );
      return;
    }
    final claim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: widget.chatId,
      isOutgoing: true,
    );
    if (claim.isSameTarget) {
      ref.read(activeCallOverlayProvider.notifier).maximize();
      return;
    }
    if (claim.isBusy) {
      MekaarSnackbar.info(context, 'Sedang dalam panggilan lain.');
      return;
    }
    final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
      ref,
      roomId: widget.chatId,
      otherUserId: otherId,
    );
    final resolved = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: _effectiveChatName,
      rawAvatarUrl: _effectiveAvatarUrl,
      isGuestOrDecoy: ref.read(authProvider).isGuestActive,
      isAppLocked: ref.read(autoLockControllerProvider).isLockScreenActive,
      isVaultStatusKnown: vaultTri.isKnown,
      isRoomOrPeerVaulted: vaultTri.isVaulted,
      isVaultUnlockedForMaster: vaultTri.isUnlockedForMaster,
    );
    if (resolved.shouldBlockGuestVaultCall) {
      CallOwnershipCoordinator.instance.release(claim.token?.ownerId);
      MekaarSnackbar.info(context, 'Panggilan tidak tersedia pada sesi ini.');
      return;
    }
    _pushNamedWithoutActiveRoom(
      AppRoutes.call,
      arguments: {
        'roomId': widget.chatId,
        'chatName': resolved.displayName,
        'callerId': currentUserId,
        'receiverId': otherId,
        'isCaller': true,
        'callType': callType,
        'peerId': otherId,
        'isVaultStatusKnown': vaultTri.isKnown,
        'isRoomOrPeerVaulted': vaultTri.isVaulted,
        'isVaultUnlockedForMaster': vaultTri.isUnlockedForMaster,
        'isVaultMasked': resolved.isMasked,
        'ownerId': claim.token?.ownerId,
      },
    );
  }

  Future<void> _toggleMute() async {
    final targetMuted = !_isMuted;
    setState(() => _isMuted = targetMuted);
    HapticService.trigger(MekaarHapticIntent.selection);
    try {
      await ref
          .read(chatRepositoryProvider)
          .updateRoomMute(widget.chatId, targetMuted);
      ref.read(chatRoomsProvider.notifier).refreshRooms();
      if (mounted) {
        MekaarSnackbar.info(
          context,
          targetMuted
              ? 'Notifikasi obrolan dibisukan'
              : 'Notifikasi obrolan diaktifkan',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isMuted = !targetMuted);
        MekaarSnackbar.error(
          context,
          'Gagal mengubah status bisukan: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }

  void _confirmClearHistory() {
    ChatDeletionDialogs.confirmClearHistory(
      context,
      ref: ref,
      roomId: widget.chatId,
      isGuardian: widget.isGuardian,
      onCleared: () {
        if (mounted) {
          _hiddenCallsMemoryCache[widget.chatId]?.clear();
          setState(() => _hiddenCallIds.clear());
        }
      },
    );
  }

  void _confirmDeleteChat() {
    ChatDeletionDialogs.confirmDeleteChat(
      context,
      ref: ref,
      roomId: widget.chatId,
      onDeleted: () {
        if (mounted) {
          Navigator.pop(context);
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentUserId = ref.read(authProvider).user?.id;
    final actions = ref.read(chatActionsProvider);

    // Sinkronkan status Online lawan bicara secara reaktif saat sinyal read_receipt atau typing tiba
    // (tetap tunduk pada aturan privasi last_seen dari server via getLastSeen).
    if (!_effectiveIsGroup) {
      ref.listen<DateTime?>(otherParticipantLastReadProvider(widget.chatId), (
        prev,
        next,
      ) {
        if (next != null && (prev == null || next.isAfter(prev))) {
          unawaited(_controller.refreshOtherLastSeenNow());
        }
      });
      ref.listen<bool>(typingStateProvider(widget.chatId), (prev, isTyping) {
        if (isTyping && prev != true) {
          unawaited(_controller.refreshOtherLastSeenNow());
        }
      });
    }

    // Auto-read listener: saat pengguna aktif di dalam layar dan ada pesan baru masuk dari lawan bicara,
    // langsung tandai telah dibaca secara reaktif agar unread count tidak menumpuk saat keluar.
    ref.listen<AsyncValue<List<Message>>>(chatMessagesProvider(widget.chatId), (
      previous,
      next,
    ) {
      if (!mounted) return;
      final prevList = previous?.valueOrNull;
      final nextList = next.valueOrNull;
      if (nextList != null && nextList.any((m) => m.autoDeleteAt != null)) {
        _controller.syncPurgeTimerState();
      }
      if (nextList != null && nextList.isNotEmpty && currentUserId != null) {
        final hasNewMessages =
            prevList == null || nextList.length > prevList.length;
        final lastIsFromOther = nextList.last.senderId != currentUserId;
        if ((hasNewMessages && lastIsFromOther || _hasPendingAutoRead) &&
            mounted) {
          if (!_effectiveIsGroup) {
            unawaited(_controller.refreshOtherLastSeenNow());
          }
          if (prevList != null ||
              _hasCompletedEntranceReadSnapshot ||
              _hasPendingAutoRead) {
            final canAutoRead = shouldAutoMarkRoomRead(
              mounted: mounted,
              lifecycleState: WidgetsBinding.instance.lifecycleState,
              isCurrentRoute: ModalRoute.of(context)?.isCurrent == true,
            );
            if (canAutoRead) {
              _hasPendingAutoRead = false;
              actions.markRoomRead(widget.chatId);
            } else {
              _hasPendingAutoRead = true;
            }
          }
        }

        // Lompat ke pesan unread tertua saat layar pertama kali dibuka (UX-08)
        if (!_hasJumpedToUnread &&
            _entryLastReadAt != null &&
            widget.jumpToMessageId == null) {
          _tryJumpToOldestUnread(nextList, currentUserId);
        } else if (hasNewMessages && prevList != null) {
          // Auto-scroll cerdas saat pesan baru tiba di sesi obrolan aktif
          final countNew = nextList.length - prevList.length;
          if (countNew > 0) {
            final lastIsFromSelf = nextList.last.senderId == currentUserId;
            final isNearBottom =
                !_scrollController.hasClients ||
                _scrollController.position.pixels <
                    kChatNearBottomThresholdPx ||
                lastIsFromSelf;
            if (isNearBottom) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  _scrollToBottom();
                  _newMessageCount.value = 0;
                }
              });
            } else {
              _newMessageCount.value += countNew;
              _showScrollButton.value = true;
            }
          }
        }
      }
    });

    final baseTopAreaHeight =
        MediaQuery.paddingOf(context).top + kToolbarHeight + 6.0;
    final showPinnedTopOffset =
        _effectiveIsGroup &&
        !_isSearching &&
        shouldShowPinnedMessageBanner(
          pinnedMessageId: _pinnedMessageId,
          pinnedMessageCreatedAt: _pinnedMessageCreatedAt,
          myHistoryClearedAt: _myHistoryClearedAt,
          historyClearedKnown: _historyClearedKnown,
        );
    final topAreaHeight =
        baseTopAreaHeight +
        (showPinnedTopOffset ? 56.0 : 0.0) +
        _measuredLiveBannerHeight +
        _measuredKeyBannerHeight;

    final backAction = resolveChatBackAction(
      isEmojiPickerOpen: _isEmojiPickerOpen,
      isSelectionMode: _isSelectionMode,
      isSearching: _isSearching,
      hasReplyMessage: _replyMessage != null,
      hasEditingMessage: _editingMessage != null,
    );

    return PopScope(
      canPop: backAction == ChatBackAction.allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          switch (backAction) {
            case ChatBackAction.closeEmoji:
              _composerKey.currentState?.closeEmojiPicker();
              setState(() => _isEmojiPickerOpen = false);
              return;
            case ChatBackAction.clearSelection:
              _clearSelection();
              return;
            case ChatBackAction.closeSearch:
              _closeSearch();
              return;
            case ChatBackAction.cancelReply:
              _setReplyMessage(null);
              return;
            case ChatBackAction.cancelEdit:
              setState(() => _editingMessage = null);
              _textController.clear();
              return;
            case ChatBackAction.allowPop:
              return;
          }
        }
        if (didPop) {
          MekaarSnackbar.hide(context);
          // Bersihkan status kamar aktif seketika layar mulai keluar (animasi pop)
          if (ref.read(activeRoomOwnerTokenProvider) == _roomOwnerToken) {
            ref.read(activeRoomIdProvider.notifier).state = null;
            ref.read(activeRoomOwnerTokenProvider.notifier).state = null;
          }
          _didMarkReadOnPop = true;
          ref.read(chatActionsProvider).markRoomRead(widget.chatId);
          ref.read(chatRoomsProvider.notifier).refreshRooms();
          if (_burnOnExit) {
            _triggerBurnOnExit();
          }
        }
      },
      child: MekaarScaffold(
        flat: false,
        extendBodyBehindAppBar: true,
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // ──── Layer 0: Wallpaper/Background (Scoped Consumer) ────
            Consumer(
              builder: (context, ref, _) {
                final chatPref =
                    ref.watch(chatThemeProvider).valueOrNull ??
                    const ChatThemePreference();
                return _buildWallpaperBackground(chatPref);
              },
            ),

            // ──── Layer 1: Feed Pesan & Scroll Button (ChatMessageListView) ────
            Positioned.fill(
              child: ChatMessageListView(
                chatId: widget.chatId,
                isGroup: _effectiveIsGroup,
                isGuardian: widget.isGuardian,
                topAreaHeight: topAreaHeight,
                searchQuery: _searchQuery,
                isFilterMode: _isFilterMode,
                scrollController: _scrollController,
                isEmojiPickerOpen: _isEmojiPickerOpen,
                bottomAreaHeightListenable: _bottomAreaHeight,
                isJumpingListenable: _isJumpingToMessage,
                hiddenCallIds: _hiddenCallIds,
                otherLastRead: _effectiveIsGroup
                    ? null
                    : (ref.watch(
                            otherParticipantLastReadProvider(widget.chatId),
                          ) ??
                        _otherLastRead),
                selectedMessageIds: _selectedMessageIds,
                selectedCallIds: _selectedCallIds,
                reactionAnchorMessageId: _reactionAnchorMessageId,
                participantNames: _participantNames,
                participantAvatars: _participantAvatars,
                showScrollButton: _showScrollButton,
                newMessageCount: _newMessageCount,
                onScrollToBottom: _scrollToBottom,
                onToggleMessageSelection: _toggleMessageSelection,
                onMessageLongPress: _handleMessageLongPress,
                onToggleCallSelection: _toggleCallSelection,
                onCallLongPress: _handleCallLongPress,
                onInitiateCall: _initiateCall,
                onDeleteSingleCall: _confirmDeleteSingleCall,
                onDeleteMessage: _handleDeleteMessage,
                onUnsendMessage: _handleUnsendMessage,
                onReplyMessage: _setReplyMessage,
                onForwardMessage: _handleForwardMessage,
                onReactToMessage: (msg, emoji) {
                  _handleReactToMessage(msg, emoji);
                  _clearSelection();
                },
                onSaveToVault: _handleSaveToVault,
                onSenderTap: _effectiveIsGroup ? _handleGroupSenderTap : null,
                onRequestResend: _handleRequestResendMessage,
                onApproveResend: _handleApproveResendMessage,
                inFlightResendRequestIds: _inFlightResendRequestIds,
                getSenderDisplayName: _getSenderDisplayName,
                flashIdListenable: _flashId,
                onReplyTap: (id) => _jumpToMessage(id),
                entryLastReadAt: _entryLastReadAt,
                currentUserId: currentUserId,
                isLoadingOlderMessages: _isLoadingOlderMessages,
                keyRegistryScope: _keyRegistryScope,
              ),
            ),

            // ──── Layer 2: Composer Floating (ChatBottomArea) ────
            Positioned(
              left: 0,
              right: 0,
              bottom: math.max(
                MediaQuery.viewInsetsOf(context).bottom,
                MediaQuery.viewPaddingOf(context).bottom,
              ),
              child: ChatBottomArea(
                chatId: widget.chatId,
                isGroup: _effectiveIsGroup,
                isAnnouncementOnly: _isGroupAnnouncementOnly,
                canSendInAnnouncement: _canSendInGroupAnnouncement,
                mentionCandidates: _effectiveIsGroup
                    ? _mentionCandidates
                    : const [],
                composerKey: _composerKey,
                textController: _textController,
                composerFocusNode: _composerFocusNode,
                replyMessage: _replyMessage,
                replySenderName: _getSenderDisplayName(_replyMessage),
                editingMessage: _editingMessage,
                onEmojiPanelVisibilityChanged: (isOpen) {
                  if (_isEmojiPickerOpen != isOpen) {
                    setState(() => _isEmojiPickerOpen = isOpen);
                    if (isOpen) {
                      WidgetsBinding.instance.addPostFrameCallback(
                        (_) => _scrollToBottom(),
                      );
                    }
                  }
                },
                onSend: _handleSend,
                onCancelReply: () => _setReplyMessage(null),
                onCancelEdit: () {
                  setState(() => _editingMessage = null);
                  _textController.clear();
                },
                onSendMedia: _handleSendMedia,
                onSendMediaWithMeta: _handleSendMedia,
                onSendLocation: _handleSendLocation,
                onShareLiveLocation: _handleShareLiveLocation,
                onRestoreE2ee: _handleV1IdentityConflictAction,
                onShowSafetyNumber: _handleShowSafetyNumber,
                isPeerVerified:
                    _peerKeyTrust?.isVerified == true ||
                    _peerKeyTrust?.status ==
                        PeerKeyTrustStatus.changedFromVerified,
                onHeightChanged: (height) {
                  if ((_bottomAreaHeight.value - height).abs() > 0.5) {
                    _bottomAreaHeight.value = height;
                  }
                },
              ),
            ),

            // ──── Layer 4: Custom App Bar Floating Frosted Glass (ChatAppBar) ────
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Consumer(
                builder: (context, ref, _) {
                  final forwardingProtection = ref
                      .watch(roomForwardingProtectionProvider(widget.chatId))
                      .valueOrNull;

                  final messagesStream = ref.watch(
                    chatMessagesProvider(widget.chatId),
                  );
                  final rawDbMessages = messagesStream.valueOrNull ?? const [];
                  final nowUtc = DateTime.now().toUtc();
                  final activeDbMessages = rawDbMessages.where((m) {
                    if (m.autoDeleteAt != null &&
                        m.autoDeleteAt!.isBefore(nowUtc)) {
                      return false;
                    }
                    return true;
                  }).toList();
                  final pendingMessages = ref.watch(
                    pendingMessagesProvider(widget.chatId),
                  );
                  final dbIds = {for (var m in activeDbMessages) m.id};
                  final activePending = pendingMessages
                      .where(
                        (p) =>
                            !dbIds.contains(p.id) &&
                            (p.autoDeleteAt == null ||
                                p.autoDeleteAt!.isAfter(nowUtc)),
                      )
                      .toList();
                  final rawMessages = [...activeDbMessages, ...activePending];

                  int? searchResultCount;
                  List<SearchHit> searchHits = const [];
                  if (_isSearching && _searchQuery.isNotEmpty) {
                    final q = _searchQuery.toLowerCase();
                    final pendingHidden = ref.watch(
                      pendingHiddenMessagesProvider(widget.chatId),
                    );
                    searchHits = computeSearchHits(
                      messages: rawMessages,
                      query: _searchQuery,
                      hiddenMessageIds: pendingHidden,
                    );
                    final callsAsync = ref.watch(
                      chatCallsProvider(widget.chatId),
                    );
                    final rawCalls = callsAsync.valueOrNull ?? const [];
                    final searchCalls = rawCalls
                        .where((c) => !_hiddenCallIds.contains(c.id))
                        .where((c) {
                          final presented = CallHistoryPresenter.resolve(
                            c,
                            isOutgoing:
                                c.callerId == ref.read(authProvider).user?.id,
                          );
                          return c.callType.toLowerCase().contains(q) ||
                              presented.typeLabel.toLowerCase().contains(q) ||
                              presented.statusLabel.toLowerCase().contains(q);
                        });
                    searchResultCount = searchHits.length + searchCalls.length;
                  }
                  final safeHitIndex = searchHits.isEmpty
                      ? 0
                      : _activeHitIndex.clamp(0, searchHits.length - 1);

                  final appBar = ChatAppBar(
                    chatId: widget.chatId,
                    chatName: _effectiveChatName,
                    avatarInitial: _effectiveAvatarInitial,
                    avatarUrl: _effectiveAvatarUrl,
                    isGuardian: widget.isGuardian,
                    isGroup: _effectiveIsGroup,
                    otherUserId: _effectiveOtherUserId,
                    participantCount: _participantNames.length,
                    participantNames: _participantNames,
                    otherLastSeenNotifier: _otherLastSeenNotifier,
                    isMuted: _isMuted,
                    // Mode Seleksi Pesan
                    isSelectionMode: _isSelectionMode,
                    totalSelectedCount: _totalSelectedCount,
                    selectedMessageIds: _selectedMessageIds,
                    selectedCallIds: _selectedCallIds,
                    rawMessages: rawMessages,
                    forwardingProtection: forwardingProtection,
                    onClearSelection: _clearSelection,
                    onReplySelectedMessage: () =>
                        _replyToSelectedMessage(rawMessages),
                    onEditSelectedMessage: (msgToEdit) {
                      // Periksa apakah ada pembatasan (Guardian, batas waktu, dll.)
                      final actions = ref.read(chatActionsProvider);
                      final reason = actions.getEditRestrictionReason(
                        msgToEdit,
                        isGuardianRoom: widget.isGuardian,
                      );
                      if (reason != null) {
                        _clearSelection();
                        MekaarSnackbar.warning(context, reason);
                        return;
                      }
                      setState(() {
                        _editingMessage = msgToEdit;
                        _textController.text = msgToEdit.content;
                        _replyMessage = null;
                        _clearSelection();
                      });
                      _composerFocusNode.requestFocus();
                    },
                    onCopySelectedMessages: () =>
                        _copySelectedMessages(rawMessages),
                    onForwardSelectedMessages: () => _forwardSelectedMessages(
                      rawMessages,
                      forwardingProtection: forwardingProtection,
                    ),
                    onDownloadSelectedFiles: _handleDownloadSelectedFiles,
                    onSaveSelectedToVault: _handleSaveSelectedToVault,
                    onDeleteSelectedMessages: _confirmDeleteSelectedItems,
                    // Mode Pencarian
                    isSearching: _isSearching,
                    searchResultCount: searchResultCount,
                    isFilterMode: _isFilterMode,
                    onToggleFilterMode: () {
                      setState(() => _isFilterMode = !_isFilterMode);
                    },
                    currentHitIndex: safeHitIndex,
                    totalHitCount: searchHits.length,
                    onPreviousHit: () => _navigatePreviousHit(searchHits),
                    onNextHit: () => _navigateNextHit(searchHits),
                    searchQuery: _searchQuery,
                    searchController: _searchController,
                    inChatSearchFocusNode: _inChatSearchFocusNode,
                    onCloseSearch: _closeSearch,
                    onSearchChanged: (val) {
                      _searchDebounceTimer?.cancel();
                      _searchDebounceTimer = Timer(
                        const Duration(milliseconds: 180),
                        () {
                          final trimmed = val.trim();
                          if (mounted && _searchQuery != trimmed) {
                            setState(() {
                              _searchQuery = trimmed;
                              _activeHitIndex = 0;
                            });
                            if (!_isFilterMode && trimmed.isNotEmpty) {
                              final repo = ref.read(chatRepositoryProvider);
                              if (repo.hasMoreOlderMessages(widget.chatId)) {
                                unawaited(() async {
                                  await repo.loadOlderMessagesForSearch(
                                    widget.chatId,
                                    trimmed,
                                  );
                                  if (mounted &&
                                      _isSearching &&
                                      _searchQuery == trimmed) {
                                    final latestMsgs =
                                        ref
                                            .read(
                                              chatMessagesProvider(
                                                widget.chatId,
                                              ),
                                            )
                                            .valueOrNull ??
                                        rawMessages;
                                    final pendingHidden = ref.read(
                                      pendingHiddenMessagesProvider(
                                        widget.chatId,
                                      ),
                                    );
                                    final expandedHits = computeSearchHits(
                                      messages: latestMsgs,
                                      query: trimmed,
                                      hiddenMessageIds: pendingHidden,
                                    );
                                    if (expandedHits.isNotEmpty) {
                                      _jumpToMessage(
                                        expandedHits[0].messageId,
                                        fromBottom: true,
                                      );
                                    }
                                  }
                                }());
                              }
                              final pendingHidden = ref.read(
                                pendingHiddenMessagesProvider(widget.chatId),
                              );
                              final currentHits = computeSearchHits(
                                messages: rawMessages,
                                query: trimmed,
                                hiddenMessageIds: pendingHidden,
                              );
                              if (currentHits.isNotEmpty) {
                                _jumpToMessage(
                                  currentHits[0].messageId,
                                  fromBottom: true,
                                );
                              }
                            }
                          }
                        },
                      );
                    },
                    onClearSearchQuery: () {
                      _searchController.clear();
                      setState(() {
                        _searchQuery = '';
                        _activeHitIndex = 0;
                      });
                    },
                    // Aksi Menu & Kontak
                    onAvatarTap: _effectiveIsGroup
                        ? () async {
                            final res = await _pushNamedWithoutActiveRoom(
                              AppRoutes.groupDetails,
                              arguments: {
                                'roomId': widget.chatId,
                                'groupName': _effectiveChatName,
                                'groupAvatarUrl': _effectiveAvatarUrl,
                              },
                            );
                            if (mounted) {
                              _loadGroupParticipants();
                              _loadRoomSettings();
                              if (res == 'search') {
                                setState(() => _isSearching = true);
                                WidgetsBinding.instance.addPostFrameCallback((
                                  _,
                                ) {
                                  if (mounted &&
                                      _inChatSearchFocusNode.canRequestFocus) {
                                    _inChatSearchFocusNode.requestFocus();
                                  }
                                });
                              }
                            }
                          }
                        : (_effectiveOtherUserId != null &&
                                  widget.chatId != 'room_welcome_mekaar'
                              ? () async {
                                  final res = await _pushNamedWithoutActiveRoom(
                                    AppRoutes.contactSettings,
                                    arguments: {
                                      'roomId': widget.chatId,
                                      'chatName': _effectiveChatName,
                                      'chatAvatar': _effectiveAvatarInitial,
                                      'otherUserId': _effectiveOtherUserId!,
                                      'isGuardian': widget.isGuardian,
                                    },
                                  );
                                  if (mounted && res == 'room_deleted') {
                                    Navigator.of(this.context).pop();
                                  }
                                }
                              : () {}),
                    onInitiateCall: _initiateCall,
                    canPinMessages:
                        _myGroupRole == 'owner' || _myGroupRole == 'admin',
                    pinnedMessageId: _pinnedMessageId,
                    onPinToggleMessage: _handleTogglePinMessage,
                    onMenuActionSelected: (value) async {
                      if (value == 'info') {
                        // Navigasi ke Info Grup atau Info Kontak
                        if (_effectiveIsGroup) {
                          final res = await _pushNamedWithoutActiveRoom(
                            AppRoutes.groupDetails,
                            arguments: {
                              'roomId': widget.chatId,
                              'groupName': _effectiveChatName,
                              'groupAvatarUrl': _effectiveAvatarUrl,
                            },
                          );
                          if (mounted) {
                            _loadGroupParticipants();
                            _loadRoomSettings();
                            if (res == 'search') {
                              setState(() => _isSearching = true);
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted &&
                                    _inChatSearchFocusNode.canRequestFocus) {
                                  _inChatSearchFocusNode.requestFocus();
                                }
                              });
                            }
                          }
                        } else if (_effectiveOtherUserId != null &&
                            widget.chatId != 'room_welcome_mekaar') {
                          final res = await _pushNamedWithoutActiveRoom(
                            AppRoutes.contactSettings,
                            arguments: {
                              'roomId': widget.chatId,
                              'chatName': _effectiveChatName,
                              'chatAvatar': _effectiveAvatarInitial,
                              'otherUserId': _effectiveOtherUserId!,
                              'isGuardian': widget.isGuardian,
                            },
                          );
                          if (mounted && res == 'room_deleted') {
                            Navigator.of(this.context).pop();
                          }
                        }
                      } else if (value == 'search') {
                        setState(() => _isSearching = true);
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted &&
                              _inChatSearchFocusNode.canRequestFocus) {
                            _inChatSearchFocusNode.requestFocus();
                          }
                        });
                      } else if (value == 'mute') {
                        _toggleMute();
                      } else if (value == 'theme') {
                        _pushNamedWithoutActiveRoom(
                          AppRoutes.chatThemeSettings,
                        );
                      } else if (value == 'privacy_settings') {
                        ChatRoomPrivacySheet.show(
                          context,
                          roomId: widget.chatId,
                          isGroup: _effectiveIsGroup,
                          onSettingsChanged: () {
                            if (mounted) _loadRoomSettings();
                          },
                        );
                      } else if (value == 'clear') {
                        _confirmClearHistory();
                      } else if (value == 'delete') {
                        _confirmDeleteChat();
                      }
                    },
                  );

                  final activeLive = ref.watch(activeLiveLocationProvider);
                  Message? activeLiveMsg;
                  LocationPayload? activeLivePayload;
                  for (final msg in rawMessages.reversed) {
                    if (msg.type != MessageType.location) continue;
                    final parsed = LocationPayload.tryParse(
                      msg.content,
                      messageCreatedAt: msg.createdAt,
                    );
                    if (parsed != null &&
                        parsed.isLive &&
                        !parsed.isExpiredAt(nowUtc)) {
                      activeLiveMsg = msg;
                      activeLivePayload = parsed;
                      break;
                    }
                  }

                  Widget? liveBanner;
                  if (activeLive != null &&
                      activeLive.roomId == widget.chatId &&
                      activeLive.expiresAtUtc.isAfter(nowUtc)) {
                    liveBanner = MekaarLiveLocationBanner(
                      sharerLabel: 'Anda',
                      expiresAtUtc: activeLive.expiresAtUtc,
                      canStop: true,
                      onTap: () {
                        Navigator.pushNamed(
                          context,
                          AppRoutes.map,
                          arguments: {
                            'latitude': activeLive.latitude,
                            'longitude': activeLive.longitude,
                            'locationName': 'Lokasi Live',
                            'roomId': widget.chatId,
                            'messageId': activeLive.messageId,
                            'isLive': true,
                            'isMe': true,
                          },
                        );
                      },
                      onStop: () async {
                        final choice =
                            await MekaarDialog.showStopLiveLocationDialog(
                          context: context,
                        );
                        if (choice == null || !mounted) return;
                        final actions = ref.read(chatActionsProvider);
                        try {
                          if (choice == StopLiveLocationAction.stopAndDelete) {
                            await actions.deleteMessageForEveryone(
                              activeLive.messageId,
                              roomId: widget.chatId,
                            );
                          } else {
                            await actions.stopLiveLocationShare();
                          }
                        } catch (e) {
                          if (!mounted) return;
                          MekaarSnackbar.error(
                            context,
                            'Gagal menghentikan lokasi live: ${ErrorResolver.resolve(e)}',
                          );
                        }
                      },
                    );
                  } else if (activeLiveMsg != null &&
                      activeLivePayload != null &&
                      activeLivePayload.expiresAtUtc != null) {
                    final msg = activeLiveMsg;
                    final payload = activeLivePayload;
                    final isMine = msg.senderId == currentUserId;
                    final senderLabel = isMine
                        ? 'Anda'
                        : _getSenderDisplayName(msg);
                    liveBanner = MekaarLiveLocationBanner(
                      sharerLabel: senderLabel,
                      expiresAtUtc: payload.expiresAtUtc!,
                      canStop: isMine,
                      onTap: () {
                        Navigator.pushNamed(
                          context,
                          AppRoutes.map,
                          arguments: {
                            'latitude': payload.latitude,
                            'longitude': payload.longitude,
                            'locationName': 'Lokasi Live',
                            'roomId': widget.chatId,
                            'messageId': msg.id,
                            'isLive': true,
                            'isMe': isMine,
                            'senderName': senderLabel,
                          },
                        );
                      },
                      onStop: isMine
                          ? () async {
                              final choice =
                                  await MekaarDialog.showStopLiveLocationDialog(
                                context: context,
                              );
                              if (choice == null || !mounted) return;
                              final actions = ref.read(chatActionsProvider);
                              try {
                                if (choice ==
                                    StopLiveLocationAction.stopAndDelete) {
                                  await actions.deleteMessageForEveryone(
                                    msg.id,
                                    roomId: widget.chatId,
                                  );
                                } else {
                                  await actions.endLiveLocationMessage(
                                    messageId: msg.id,
                                    latitude: payload.latitude,
                                    longitude: payload.longitude,
                                  );
                                }
                              } catch (e) {
                                if (!mounted) return;
                                MekaarSnackbar.error(
                                  context,
                                  'Gagal menghentikan lokasi live: ${ErrorResolver.resolve(e)}',
                                );
                              }
                            }
                          : null,
                    );
                  }

                  Widget? keyChangedBanner;
                  final isV2PeerFrozen =
                      !_effectiveIsGroup &&
                      _effectiveOtherUserId != null &&
                      _effectiveOtherUserId!.isNotEmpty &&
                      ProtocolV2Service.instance.isEnabled &&
                      ProtocolV2Service.instance.isPeerFrozen(
                        _effectiveOtherUserId!,
                      );
                  if (_peerKeyTrust?.shouldShowBanner == true ||
                      isV2PeerFrozen) {
                    final eval = _peerKeyTrust;
                    final isVerifiedChange =
                        eval?.status ==
                            PeerKeyTrustStatus.changedFromVerified ||
                        (isV2PeerFrozen && eval?.isVerified == true);
                    final isDanger = isV2PeerFrozen || isVerifiedChange;
                    final onlyEdChanged =
                        !isV2PeerFrozen &&
                        eval != null &&
                        eval.hasEd25519Changed &&
                        eval.status != PeerKeyTrustStatus.changedFromVerified &&
                        eval.status != PeerKeyTrustStatus.changedFromUnverified;
                    final bannerColor = isDanger
                        ? MekaarColors.sosCoral
                        : MekaarColors.warnAmber;
                    void openContactKeyInfo() {
                      if (!_effectiveIsGroup &&
                          ProtocolV2Service.instance.isEnabled &&
                          ProtocolV2Service.instance.isEngineReady) {
                        unawaited(_handleShowSafetyNumber());
                        return;
                      }
                      final peerId = _effectiveOtherUserId ?? '';
                      if (peerId.isEmpty) return;
                      Navigator.pushNamed(
                        context,
                        AppRoutes.contactSettings,
                        arguments: {
                          'roomId': widget.chatId,
                          'chatName': _effectiveChatName,
                          'chatAvatar': _effectiveAvatarInitial,
                          'otherUserId': peerId,
                          'isGuardian': widget.isGuardian,
                        },
                      ).then((res) {
                        if (!mounted) return;
                        if (res == 'room_deleted') {
                          Navigator.of(this.context).pop();
                          return;
                        }
                        _checkPeerKeyTrust();
                      });
                    }

                    keyChangedBanner = MekaarBanner(
                      key: const ValueKey('e2ee_key_changed_banner'),
                      color: bannerColor,
                      icon: isDanger
                          ? SolarIconsBold.shieldWarning
                          : SolarIconsOutline.shieldWarning,
                      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      onTap: openContactKeyInfo,
                      content: Semantics(
                        button: true,
                        excludeSemantics: true,
                        onTap: openContactKeyInfo,
                        label:
                            'Periksa perubahan kunci keamanan $_effectiveChatName',
                        child: Text(
                          onlyEdChanged
                              ? 'Kunci identitas grup $_effectiveChatName berubah. Ketuk untuk memeriksa sidik jari.'
                              : (isVerifiedChange
                                    ? 'Kunci keamanan terverifikasi $_effectiveChatName telah berubah. Ketuk untuk memverifikasi ulang.'
                                    : (isV2PeerFrozen
                                          ? 'Kunci keamanan $_effectiveChatName berubah (pengiriman dibekukan). Ketuk untuk meninjau.'
                                          : 'Kunci keamanan $_effectiveChatName berubah. Ketuk untuk memeriksa sidik jari.')),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                      ),
                      action: isV2PeerFrozen
                          ? TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 48),
                                foregroundColor: MekaarColors.sosCoral,
                              ),
                              onPressed: openContactKeyInfo,
                              child: const Text('Tinjau'),
                            )
                          : IconButton(
                              icon: Icon(
                                SolarIconsOutline.closeCircle,
                                size: 20,
                                color: MekaarColors.textMutedOf(context),
                              ),
                              tooltip: 'Tutup peringatan',
                              padding: const EdgeInsets.all(12),
                              constraints: const BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              onPressed: () =>
                                  _confirmAndDismissKeyChangedBanner(
                                    isDanger: isDanger,
                                    onConfirmed: _dismissKeyChangedBanner,
                                  ),
                            ),
                    );
                  } else if (_effectiveIsGroup &&
                      _changedGroupMemberKeys.isNotEmpty) {
                    final hasVerifiedChange = _changedGroupMemberKeys.any(
                      (item) =>
                          item.evaluation.status ==
                          PeerKeyTrustStatus.changedFromVerified,
                    );
                    final hasActiveQuarantine = _changedGroupMemberKeys.any(
                      (item) => item.hasActiveQuarantine,
                    );
                    final blockDismiss =
                        hasVerifiedChange || hasActiveQuarantine;
                    final bannerColor = hasVerifiedChange
                        ? MekaarColors.sosCoral
                        : MekaarColors.warnAmber;
                    final firstItem = _changedGroupMemberKeys.first;
                    final bannerText = _changedGroupMemberKeys.length == 1
                        ? 'Kunci identitas ${firstItem.displayName} berubah. Ketuk untuk verifikasi & pulihkan.'
                        : '${_changedGroupMemberKeys.length} anggota grup mengalami perubahan kunci identitas. Ketuk untuk verifikasi & pulihkan.';

                    Future<void> openMemberRecoverySheet(
                      ({
                        String userId,
                        String displayName,
                        PeerKeyEvaluation evaluation,
                        int? preferredKeyId,
                        bool hasActiveQuarantine,
                      })
                      item,
                    ) async {
                      final ownerId = ref.read(authProvider).user?.id ?? '';
                      if (ownerId.isEmpty) return;
                      final res = await GroupKeyRecoverySheet.show(
                        context,
                        groupId: widget.chatId,
                        ownerUserId: ownerId,
                        memberUserId: item.userId,
                        memberDisplayName: item.displayName,
                        x25519Fingerprint: item.evaluation.currentFingerprint,
                        ed25519Fingerprint:
                            item.evaluation.currentEd25519Fingerprint ?? '',
                        chatRepository: ref.read(chatRepositoryProvider),
                        preferredKeyId: item.preferredKeyId,
                      );
                      if (!context.mounted) return;
                      if (res != null) {
                        final summary = res.buildHonestSummary(
                          item.displayName,
                        );
                        if (res.isSuccess) {
                          MekaarSnackbar.success(context, summary);
                        } else {
                          MekaarSnackbar.warning(context, summary);
                        }
                        unawaited(_loadGroupParticipants());
                      }
                    }

                    void openGroupKeyInfo() {
                      if (_changedGroupMemberKeys.length == 1) {
                        unawaited(openMemberRecoverySheet(firstItem));
                        return;
                      }
                      // C20 / R7: Ketika N>1 anggota terdampak, tampilkan seluruh daftar.
                      final members = List.of(_changedGroupMemberKeys);
                      unawaited(
                        MekaarBottomSheet.show<void>(
                          context: context,
                          title: 'Perubahan Kunci Anggota',
                          builder: (sheetContext) => Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final item in members)
                                ListTile(
                                  title: Text(item.displayName),
                                  subtitle: Text(
                                    item.hasActiveQuarantine
                                        ? 'Ada kunci pesan menunggu verifikasi'
                                        : 'Kunci identitas berubah',
                                  ),
                                  trailing: const Text('Tinjau'),
                                  onTap: () {
                                    Navigator.of(sheetContext).pop();
                                    unawaited(openMemberRecoverySheet(item));
                                  },
                                ),
                            ],
                          ),
                        ),
                      );
                    }

                    keyChangedBanner = MekaarBanner(
                      key: const ValueKey('group_e2ee_key_changed_banner'),
                      color: bannerColor,
                      icon: blockDismiss
                          ? SolarIconsBold.shieldWarning
                          : SolarIconsOutline.shieldWarning,
                      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      onTap: openGroupKeyInfo,
                      content: Semantics(
                        button: true,
                        excludeSemantics: true,
                        onTap: openGroupKeyInfo,
                        label: bannerText,
                        child: Text(
                          bannerText,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                      ),
                      action: blockDismiss
                          ? TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 48),
                                foregroundColor: hasVerifiedChange
                                    ? MekaarColors.sosCoral
                                    : MekaarColors.warnAmber,
                              ),
                              onPressed: openGroupKeyInfo,
                              child: const Text('Tinjau'),
                            )
                          : IconButton(
                              icon: Icon(
                                SolarIconsOutline.closeCircle,
                                size: 20,
                                color: MekaarColors.textMutedOf(context),
                              ),
                              tooltip: 'Tutup peringatan',
                              padding: const EdgeInsets.all(12),
                              constraints: const BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              onPressed: () =>
                                  _confirmAndDismissKeyChangedBanner(
                                    isDanger: hasVerifiedChange,
                                    onConfirmed: _dismissGroupKeyChangedBanner,
                                  ),
                            ),
                    );
                  }

                  _scheduleBannerHeightMeasurement(
                    hasLiveBanner: liveBanner != null,
                    hasKeyBanner: keyChangedBanner != null,
                  );

                  Message? pinnedMsg;
                  if (_pinnedMessageId != null &&
                      _pinnedMessageId!.isNotEmpty) {
                    for (final m in rawMessages) {
                      if (m.id == _pinnedMessageId) {
                        pinnedMsg = m;
                        break;
                      }
                    }
                  }
                  final showPinnedBar =
                      _effectiveIsGroup &&
                      !_isSearching &&
                      shouldShowPinnedMessageBanner(
                        pinnedMessageId: _pinnedMessageId,
                        pinnedMessageCreatedAt: _pinnedMessageCreatedAt,
                        myHistoryClearedAt: _myHistoryClearedAt,
                        historyClearedKnown: _historyClearedKnown,
                      ) &&
                      (pinnedMsg == null ||
                          (!pinnedMsg.isDeleted && !pinnedMsg.isSilentDeleted));
                  final pinnedSenderName = pinnedMsg != null
                      ? _participantNames[pinnedMsg.senderId]
                      : null;

                  return ValueListenableBuilder<Set<String>>(
                    valueListenable:
                        ProtocolV2Service.instance.frozenVerifiedPeersNotifier,
                    builder: (context, frozenPeers, _) {
                      Widget? reactiveBanner = keyChangedBanner;
                      final directPeerId = _effectiveOtherUserId;
                      final nowFrozen =
                          !_effectiveIsGroup &&
                          directPeerId != null &&
                          directPeerId.isNotEmpty &&
                          ProtocolV2Service.instance.isEnabled &&
                          frozenPeers.contains(directPeerId);
                      if (nowFrozen && !isV2PeerFrozen) {
                        reactiveBanner = MekaarBanner(
                          key: const ValueKey('e2ee_key_changed_banner'),
                          color: MekaarColors.sosCoral,
                          icon: SolarIconsBold.shieldWarning,
                          margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          onTap: () => unawaited(_handleShowSafetyNumber()),
                          content: Semantics(
                            button: true,
                            excludeSemantics: true,
                            onTap: () => unawaited(_handleShowSafetyNumber()),
                            label:
                                'Periksa perubahan kunci keamanan $_effectiveChatName',
                            child: Text(
                              'Kunci keamanan $_effectiveChatName berubah (pengiriman dibekukan). Ketuk untuk meninjau.',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: MekaarColors.textPrimaryOf(context),
                              ),
                            ),
                          ),
                          action: TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              foregroundColor: MekaarColors.sosCoral,
                            ),
                            onPressed: () =>
                                unawaited(_handleShowSafetyNumber()),
                            child: const Text('Tinjau'),
                          ),
                        );
                      } else if (!nowFrozen &&
                          isV2PeerFrozen &&
                          _peerKeyTrust?.shouldShowBanner != true) {
                        reactiveBanner = null;
                      }
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          appBar,
                          if (showPinnedBar && _pinnedMessageId != null)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                              child: MekaarPinnedMessageBar(
                                previewText: formatPinnedMessagePreview(
                                  pinnedMsg,
                                ),
                                senderName: pinnedSenderName,
                                canUnpin:
                                    _myGroupRole == 'owner' ||
                                    _myGroupRole == 'admin',
                                onTap: () => _jumpToMessage(
                                  _pinnedMessageId!,
                                  fromBottom: true,
                                ),
                                onUnpin: _confirmUnpinMessage,
                              ),
                            ),
                          if (liveBanner != null)
                            KeyedSubtree(
                              key: _liveBannerKey,
                              child: liveBanner,
                            ),
                          if (reactiveBanner != null)
                            KeyedSubtree(
                              key: _keyChangedBannerKey,
                              child: reactiveBanner,
                            ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),

            // ──── Layer 5: Floating Privacy Indicators Capsule (Frosted Glass Capsule) ────
            Positioned(
              top: topAreaHeight + 4,
              left: 0,
              right: 0,
              child: Consumer(
                builder: (context, ref, _) {
                  final protectionAsync = ref.watch(
                    roomScreenProtectionProvider(widget.chatId),
                  );
                  final forwardingAsync = ref.watch(
                    roomForwardingProtectionProvider(widget.chatId),
                  );
                  final isScreenProtected =
                      protectionAsync.valueOrNull?.effective ?? true;
                  final isForwardingProtected =
                      forwardingAsync.valueOrNull?.effective ?? false;

                  final activeItems = <RoomPrivacyIndicatorItem>[];
                  if (isScreenProtected) {
                    activeItems.add(
                      RoomPrivacyIndicatorItem(
                        iconWidget: MekaarCameraOffIcon(
                          size: 14,
                          color: MekaarColors.primaryOf(context),
                          style: MekaarSolarIconStyle.bold,
                        ),
                        color: MekaarColors.primaryOf(context),
                      ),
                    );
                  }
                  if (isForwardingProtected) {
                    activeItems.add(
                      RoomPrivacyIndicatorItem(
                        icon: SolarIconsBold.forbiddenCircle,
                        color: MekaarColors.primaryOf(context),
                      ),
                    );
                  }
                  if (_isViewOnce) {
                    activeItems.add(
                      RoomPrivacyIndicatorItem(
                        icon: SolarIconsBold.eyeClosed,
                        color: MekaarColors.primaryOf(context),
                      ),
                    );
                  }
                  if (_autoDeleteHours > 0) {
                    activeItems.add(
                      RoomPrivacyIndicatorItem(
                        icon: SolarIconsBold.hourglass,
                        color: MekaarColors.primaryOf(context),
                      ),
                    );
                  }
                  if (_scheduledWipeMode != 'off') {
                    activeItems.add(
                      RoomPrivacyIndicatorItem(
                        icon: SolarIconsBold.clockCircle,
                        color: MekaarColors.primaryOf(context),
                      ),
                    );
                  }
                  if (_burnOnExit) {
                    activeItems.add(
                      const RoomPrivacyIndicatorItem(
                        icon: SolarIconsBold.fire,
                        color: MekaarColors.sosRed,
                      ),
                    );
                  }

                  if (activeItems.isEmpty) return const SizedBox.shrink();

                  return Center(
                    child: RoomPrivacyIndicatorCapsule(
                      items: activeItems,
                      onTap: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        ChatRoomPrivacySheet.show(
                          context,
                          roomId: widget.chatId,
                          isGroup: _effectiveIsGroup,
                          onSettingsChanged: () {
                            if (mounted) {
                              _loadRoomSettings();
                            }
                          },
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWallpaperBackground(ChatThemePreference pref) {
    return ChatPresetResolver.buildWallpaper(pref, context);
  }
}
