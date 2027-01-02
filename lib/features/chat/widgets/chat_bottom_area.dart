import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/chat_text_formatter.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../../data/models/message_model.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/e2ee_room_status_provider.dart';
import 'chat_composer.dart';

/// Sub-komponen modular untuk Floating Bottom Docking Area pada ChatScreen.
/// Mengisolasi integrasi komposer, status kesiapan E2EE kamar, pengetikan realtime lawan,
/// dan pengiriman media/lokasi/audio.
/// Gerbang composer satu sumber (R2/R3): private v2 yang sedang
/// menyiapkan/gagal bootstrap tetap boleh mencoba kirim agar
/// repository menjalankan bootstrap-dulu; flag-mati, grup v2,
/// frozen, dan pending-approval tetap ditahan.
bool composerCanSendForStatus({
  required bool isGroup,
  required E2eeRoomStatus status,
  required bool ownIdentityBlocked,
}) {
  if (isGroup) {
    return !ownIdentityBlocked && status != E2eeRoomStatus.groupV2Blocked;
  }
  return status.isE2ee ||
      status == E2eeRoomStatus.v2Preparing ||
      status == E2eeRoomStatus.v2BootstrapFailed;
}

class ChatBottomArea extends ConsumerWidget {
  final String chatId;
  final bool isGroup;
  final GlobalKey<ChatComposerState> composerKey;
  final TextEditingController textController;
  final FocusNode composerFocusNode;
  final Message? replyMessage;
  final String? replySenderName;
  final Message? editingMessage;
  final VoidCallback onSend;
  final VoidCallback onCancelReply;
  final VoidCallback onCancelEdit;
  final Future<void> Function(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
  }) onSendMedia;
  final Future<void> Function(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
    String? mediaKind,
    bool preSanitized,
  })? onSendMediaWithMeta;
  final Future<void> Function({double? latitude, double? longitude})?
  onSendLocation;
  final Future<void> Function(int durationMinutes)? onShareLiveLocation;
  final bool isAnnouncementOnly;
  final bool canSendInAnnouncement;
  final List<GroupMentionCandidate> mentionCandidates;
  final ValueChanged<bool>? onEmojiPanelVisibilityChanged;
  final VoidCallback onRestoreE2ee;
  final VoidCallback? onShowSafetyNumber;
  final bool isPeerVerified;
  final ValueChanged<double>? onHeightChanged;

  const ChatBottomArea({
    super.key,
    required this.chatId,
    required this.isGroup,
    this.isAnnouncementOnly = false,
    this.canSendInAnnouncement = true,
    this.mentionCandidates = const [],
    required this.composerKey,
    required this.textController,
    required this.composerFocusNode,
    this.replyMessage,
    this.replySenderName,
    this.editingMessage,
    required this.onSend,
    required this.onCancelReply,
    required this.onCancelEdit,
    required this.onSendMedia,
    this.onSendMediaWithMeta,
    this.onSendLocation,
    this.onShareLiveLocation,
    this.onEmojiPanelVisibilityChanged,
    required this.onRestoreE2ee,
    this.onShowSafetyNumber,
    this.isPeerVerified = false,
    this.onHeightChanged,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chatPref = ref.watch(chatThemeProvider).valueOrNull ??
        const ChatThemePreference();
    final roomThemeSpec = ChatPresetResolver.getRoomThemeSpec(
      chatPref,
      context,
    );
    final e2eeStatus = ref.watch(e2eeRoomStatusProvider(chatId));
    final isOwnIdentityBlocked = e2eeStatus == E2eeRoomStatus.v1IdentityConflict ||
        e2eeStatus == E2eeRoomStatus.v1PublishPending ||
        e2eeStatus == E2eeRoomStatus.v1IdentityUnconfirmed ||
        e2eeStatus == E2eeRoomStatus.v1StorageUnavailable;
    // R2: status v2Preparing/v2BootstrapFailed tidak menahan kirim teks
    // biasa; repository menjalankan bootstrap-dulu lalu menolak berkode
    // sebab bila tetap gagal. Flag-mati (v2DowngradeBlocked), grup v2,
    // frozen, dan pending-approval tetap ditahan.
    final isComposerEnabled = composerCanSendForStatus(
      isGroup: isGroup,
      status: e2eeStatus,
      ownIdentityBlocked: isOwnIdentityBlocked,
    );
    final isOtherTyping = ref.watch(typingStateProvider(chatId));

    final Widget content;
    if (isGroup && isAnnouncementOnly && !canSendInAnnouncement) {
      content = Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: MekaarColors.surfaceOf(context).withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(MekaarRadius.lg),
          border: Border.all(
            color: MekaarColors.borderOf(context).withValues(alpha: 0.2),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 10,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              SolarIconsBold.lock,
              size: 16,
              color: MekaarColors.textMutedOf(context),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                'Hanya admin yang dapat mengirim pesan di grup ini.',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: MekaarColors.textMutedOf(context),
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      );
    } else {
      content = ChatComposer(
        key: composerKey,
        chatId: chatId,
        isOtherTyping: isOtherTyping,
        e2eeStatus: e2eeStatus,
        onRetryE2ee: () => ref
            .read(e2eeRoomStatusProvider(chatId).notifier)
            .retry(isGroup: isGroup),
        onRestoreE2ee: onRestoreE2ee,
        onShowSafetyNumber: onShowSafetyNumber,
        isPeerVerified: isPeerVerified,
        controller: textController,
        focusNode: composerFocusNode,
        replyMessage: replyMessage,
        replySenderName: replySenderName,
        editingMessage: editingMessage,
        mentionCandidates: mentionCandidates,
        enabled: true,
        canSend: isComposerEnabled,
        roomThemeSpec: roomThemeSpec,
        onEmojiPanelVisibilityChanged: onEmojiPanelVisibilityChanged,
        onSend: onSend,
        onCancelReply: onCancelReply,
        onCancelEdit: onCancelEdit,
        onSendMedia: onSendMedia,
        onSendMediaWithMeta: onSendMediaWithMeta,
        onSendLocation: onSendLocation,
        onShareLiveLocation: onShareLiveLocation,
      );
    }

    if (onHeightChanged == null) {
      return content;
    }

    return _MeasuredHeightBox(
      onHeightChanged: onHeightChanged!,
      child: content,
    );
  }
}

/// Mengukur tinggi aktual [ChatBottomArea] setiap kali layout berubah (B5).
class _MeasuredHeightBox extends SingleChildRenderObjectWidget {
  final ValueChanged<double> onHeightChanged;

  const _MeasuredHeightBox({
    required this.onHeightChanged,
    required super.child,
  });

  @override
  _MeasureHeightRenderObject createRenderObject(BuildContext context) {
    return _MeasureHeightRenderObject(onHeightChanged);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _MeasureHeightRenderObject renderObject,
  ) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _MeasureHeightRenderObject extends RenderProxyBox {
  ValueChanged<double> onHeightChanged;
  double? _lastReportedHeight;

  _MeasureHeightRenderObject(this.onHeightChanged);

  @override
  void performLayout() {
    super.performLayout();
    final newHeight = size.height;
    if (_lastReportedHeight == null ||
        (newHeight - _lastReportedHeight!).abs() > 0.5) {
      _lastReportedHeight = newHeight;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onHeightChanged(newHeight);
      });
    }
  }
}
