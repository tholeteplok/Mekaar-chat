import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/constants/icons.dart';
import '../../../core/utils/call_history_presenter.dart';
import '../../../core/utils/message_preview_resolver.dart';
import '../../../core/widgets/bubbles/read_receipt_icon.dart';
import '../../../core/widgets/mekaar_selection_indicator.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/supabase_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/privacy_provider.dart';
import '../providers/chat_draft_provider.dart';

/// Menentukan status laporan baca (read receipt) untuk cuplikan pesan di daftar obrolan.
ReadReceiptStatus? resolveChatListReceiptStatus({
  required bool isMe,
  required bool isGroup,
  required bool isSending,
  required bool showReadReceipts,
  required DateTime? messageTime,
  required DateTime? otherLastReadAt,
}) {
  if (!isMe) return null;
  if (isSending) return ReadReceiptStatus.pending;
  // Di obrolan grup, pesan kita ditampilkan sebagai terkirim/tersampaikan (delivered)
  if (isGroup) return ReadReceiptStatus.delivered;
  // Jika opsi bukti baca dimatikan pengguna atau belum ada data waktu baca lawan bicara
  if (!showReadReceipts || otherLastReadAt == null || messageTime == null) {
    return ReadReceiptStatus.delivered;
  }
  final msgUtc = messageTime.toUtc();
  final otherUtc = otherLastReadAt.toUtc();
  if (msgUtc.isBefore(otherUtc) || msgUtc.isAtSameMomentAs(otherUtc)) {
    return ReadReceiptStatus.read;
  }
  return ReadReceiptStatus.delivered;
}

class ChatListTile extends StatelessWidget {
  final Map<String, dynamic> room;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onMarkRead;
  final VoidCallback? onMute;
  final VoidCallback? onDelete;
  final VoidCallback? onArchive;
  final bool isHidden;
  final bool isSelectionMode;
  final bool isSelected;
  final bool isPinned;

  const ChatListTile({
    super.key,
    required this.room,
    required this.onTap,
    this.onLongPress,
    this.onMarkRead,
    this.onMute,
    this.onDelete,
    this.onArchive,
    this.isHidden = false,
    this.isSelectionMode = false,
    this.isSelected = false,
    this.isPinned = false,
  });

  @override
  Widget build(BuildContext context) {
    final roomId = (room['id'] ?? room['room_id'] ?? '') as String;
    final isGuardian =
        (room['isGuardian'] ?? room['is_guardian']) as bool? ?? false;
    final isGroup = (room['isGroup'] ?? room['is_group']) as bool? ?? false;
    final rawTimestamp = room['timestamp'];
    final DateTime? timestamp = rawTimestamp is DateTime
        ? rawTimestamp
        : (rawTimestamp is String ? DateTime.tryParse(rawTimestamp) : null);
    final unreadCount =
        (room['unreadCount'] ?? room['unread_count']) as int? ?? 0;
    final name = (room['name'] ?? room['chat_name']) as String? ?? 'User';
    final isMuted = (room['isMuted'] ?? room['is_muted']) as bool? ?? false;
    final nameColor = MekaarColors.textPrimaryOf(context);

    return Consumer(
      builder: (context, ref, _) {
        final isStealth = ref.watch(stealthChatPreviewProvider);
        final draft = ref.watch(chatDraftsProvider.select((m) => m[roomId]));
        final hasDraft = draft != null && draft.content.trim().isNotEmpty;

        String displayDraftSnippet = '';
        if (hasDraft) {
          final draftText = draft.content.trim().replaceAll('\n', ' ');
          displayDraftSnippet = isStealth ? '••••••••' : draftText;
        }

        final rawLast = room['lastMessage'] ?? room['last_message'];
        final String? rawLastMsg =
            rawLast is Message ? rawLast.content : rawLast?.toString();
        final hasMessages = timestamp != null;

        final displayLastMsg = MessagePreviewResolver.sanitizeLastMessage(
          rawLastMsg,
          isStealth: isStealth && hasMessages,
        );
        final isDots = displayLastMsg == '••••••••';

        final currentUserId =
            ref.watch(authProvider.select((s) => s.user?.id)) ??
            (SupabaseService.isInitialized
                ? Supabase.instance.client.auth.currentUser?.id
                : null);
        final lastMsgSenderId = room['lastMessageSenderId'] as String? ??
            (rawLast is Message ? rawLast.senderId : null);
        final isMe = currentUserId != null &&
            lastMsgSenderId != null &&
            lastMsgSenderId == currentUserId;
        final isSending = room['lastMessageIsSending'] == true ||
            (rawLast is Message && rawLast.isSending);

        final showReadReceipts = ref.watch(readReceiptsProvider);
        final rawOtherLastRead = room['otherLastReadAt'];
        final DateTime? otherLastReadAt = rawOtherLastRead is DateTime
            ? rawOtherLastRead
            : (rawOtherLastRead is String
                ? DateTime.tryParse(rawOtherLastRead)?.toLocal()
                : null);

        final isCallPreview = !isStealth && (room['lastMessageIsCall'] == true);
        final rawCallDir = room['lastMessageCallDirection'] as String?;
        final CallHistoryDirection? callDirection = rawCallDir == null
            ? null
            : CallHistoryDirection.values
                .where((d) => d.name == rawCallDir)
                .firstOrNull;

        final receiptStatus = (!isCallPreview && !hasDraft && hasMessages && isMe)
            ? resolveChatListReceiptStatus(
                isMe: isMe,
                isGroup: isGroup,
                isSending: isSending,
                showReadReceipts: showReadReceipts,
                messageTime: timestamp,
                otherLastReadAt: otherLastReadAt,
              )
            : null;

        final previewSemantic = hasDraft
            ? (isStealth ? 'Draf tersembunyi' : 'Draf: $displayDraftSnippet')
            : (isStealth && hasMessages
                ? 'Pesan tersembunyi'
                : (displayLastMsg.isNotEmpty ? displayLastMsg : null));
        final formattedTime = timestamp != null ? _formatTimestamp(timestamp) : null;

        final semanticParts = <String>[
          name,
          if (isGuardian) 'Guardian',
          if (isGroup) 'Grup',
          if (isMuted) 'Dibisukan',
          if (isPinned) 'Disematkan',
          if (unreadCount > 0) '$unreadCount belum dibaca',
          ?previewSemantic,
          ?formattedTime,
        ];

        final Widget previewWidget;
        if (hasDraft) {
          previewWidget = Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: 'Draf: ',
                  style: TextStyle(
                    color: MekaarColors.errorTextOf(context),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                TextSpan(
                  text: displayDraftSnippet,
                  style: TextStyle(
                    color: MekaarColors.textMutedOf(context),
                    fontWeight: FontWeight.w400,
                    letterSpacing: isStealth ? 2.0 : null,
                  ),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: MekaarTypography.labelLG.copyWith(
              color: MekaarColors.textMutedOf(context),
            ),
          );
        } else {
          final previewTextStyle = MekaarTypography.subtitle.copyWith(
            fontSize: 13.5,
            fontWeight: unreadCount > 0 ? FontWeight.w600 : FontWeight.w400,
            letterSpacing: isDots ? 2.0 : null,
            color: unreadCount > 0
                ? MekaarColors.textPrimaryOf(context)
                : MekaarColors.textSecondaryOf(context),
          );
          if (isCallPreview) {
            final effectiveDirection =
                callDirection ?? CallHistoryDirection.outgoing;
            final isAlertCall =
                effectiveDirection == CallHistoryDirection.missed ||
                effectiveDirection == CallHistoryDirection.declined;
            final Color iconColor;
            if (isAlertCall) {
              iconColor = MekaarColors.errorTextOf(context);
            } else if (effectiveDirection == CallHistoryDirection.incoming) {
              iconColor = MekaarColors.successTextOf(context);
            } else {
              iconColor = MekaarColors.textMutedOf(context);
            }
            final callTextStyle = isAlertCall
                ? previewTextStyle.copyWith(
                    color: MekaarColors.errorTextOf(context),
                  )
                : previewTextStyle;
            previewWidget = Row(
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 5),
                  child: MekaarIcons.callDirectionWidget(
                    key: ValueKey('chat_list_call_svg_${effectiveDirection.name}'),
                    assetPath: CallHistoryPresenter.directionSvgAssetFor(
                      effectiveDirection,
                    ),
                    size: 16,
                    color: iconColor,
                  ),
                ),
                Expanded(
                  child: Text(
                    displayLastMsg,
                    style: callTextStyle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            );
          } else if (receiptStatus != null) {
            previewWidget = Row(
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: ReadReceiptIcon(
                    status: receiptStatus,
                    color: MekaarColors.textMutedOf(context),
                  ),
                ),
                Expanded(
                  child: Text(
                    displayLastMsg,
                    style: previewTextStyle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            );
          } else {
            previewWidget = Text(
              displayLastMsg,
              style: previewTextStyle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            );
          }
        }

        return Semantics(
          selected: isSelectionMode ? isSelected : null,
          excludeSemantics: true,
          button: true,
          label: semanticParts.join(', '),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Material(
            color: MekaarSelectionColors.rowHighlight(
              context,
              isSelected: isSelectionMode && isSelected,
            ),
            child: InkWell(
              onTap: onTap,
              onLongPress: onLongPress,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                child: Row(
                  children: [
                    MekaarSelectionAvatar(
                      initial: (room['avatar'] as String?)?.isNotEmpty == true
                          ? room['avatar'] as String
                          : (name.isNotEmpty ? name[0] : 'U'),
                      imageUrl:
                          (room['avatarUrl'] ?? room['avatar_url']) as String?,
                      size: MekaarSizes.avatarLg,
                      isGuardian: isGuardian,
                      heroTag: roomId.isNotEmpty ? 'avatar-room-$roomId' : null,
                      isSelectionMode: isSelectionMode,
                      isSelected: isSelected,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  name,
                                  style: MekaarTypography.bodyMD.copyWith(
                                    fontSize: 16,
                                    fontWeight: unreadCount > 0
                                        ? FontWeight.w700
                                        : FontWeight.w600,
                                    color: nameColor,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (formattedTime != null) ...[
                                SizedBox(width: MekaarSpacing.sm),
                                Text(
                                  formattedTime,
                                  style: MekaarTypography.bodySM.copyWith(
                                    color: unreadCount > 0
                                        ? MekaarColors.accentTextOf(context)
                                        : MekaarColors.textMutedOf(context),
                                    fontWeight: unreadCount > 0
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: MekaarSpacing.xs),
                          Row(
                            children: [
                              if (isGuardian) ...[
                                Icon(
                                  MekaarIcons.shieldOutline,
                                  size: 13,
                                  color: MekaarColors.safeTextOf(context),
                                ),
                                const SizedBox(width: MekaarSpacing.xs),
                              ],
                              if (isGroup) ...[
                                Icon(
                                  MekaarIcons.groupsOutline,
                                  size: 14,
                                  color: MekaarColors.errorTextOf(context),
                                ),
                                const SizedBox(width: MekaarSpacing.xs),
                              ],
                              if (isMuted) ...[
                                Icon(
                                  MekaarIcons.notificationsOff,
                                  size: 13,
                                  color: MekaarColors.textSecondaryOf(context),
                                ),
                                const SizedBox(width: MekaarSpacing.xs),
                              ],
                              Expanded(child: previewWidget),
                              if (isPinned) ...[
                                const SizedBox(width: MekaarSpacing.sm),
                                Icon(
                                  MekaarIcons.pin,
                                  key: ValueKey('chat_tile_pin_$roomId'),
                                  size: 14,
                                  color: MekaarColors.textMutedOf(context),
                                ),
                              ],
                              if (unreadCount > 0) ...[
                                SizedBox(
                                  width: isPinned
                                      ? MekaarSpacing.xs
                                      : MekaarSpacing.sm,
                                ),
                                _UnreadBadge(
                                  count: unreadCount,
                                  isMuted: isMuted,
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _UnreadBadge extends StatelessWidget {
  final int count;
  final bool isMuted;

  const _UnreadBadge({required this.count, this.isMuted = false});

  @override
  Widget build(BuildContext context) {
    final badgeColor = isMuted
        ? MekaarColors.textMutedOf(context)
        : MekaarColors.accentOf(context);
    return Container(
      constraints: const BoxConstraints(minWidth: 20),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: badgeColor,
        borderRadius: BorderRadius.circular(MekaarRadius.pill),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: MekaarColors.textOnBlue,
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}

final DateFormat _chatListTimeFormat = DateFormat('HH:mm');
DateFormat? _chatListDayMonthFormat;
DateFormat? _chatListDayMonthYearFormat;

String _formatTimestamp(DateTime dt) {
  try {
    final localDt = dt.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final msgDate = DateTime(localDt.year, localDt.month, localDt.day);

    if (msgDate == today) return _chatListTimeFormat.format(localDt);
    if (msgDate == today.subtract(const Duration(days: 1))) return 'Kemarin';

    final diff = today.difference(msgDate).inDays;
    if (diff < 7) {
      const days = ['Min', 'Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab'];
      return days[msgDate.weekday % 7];
    }

    if (localDt.year == now.year) {
      _chatListDayMonthFormat ??= DateFormat('d MMM', 'id_ID');
      return _chatListDayMonthFormat!.format(localDt);
    }
    _chatListDayMonthYearFormat ??= DateFormat('d MMM yy', 'id_ID');
    return _chatListDayMonthYearFormat!.format(localDt);
  } catch (_) {
    // Fallback defensif jika terjadi kendala format lokal
    return '${dt.day}/${dt.month}/${dt.year}';
  }
}
