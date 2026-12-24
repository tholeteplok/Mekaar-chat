import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../data/services/supabase_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/mecha_theme_tokens.dart';
import '../../../core/constants/themes.dart';
import '../../../core/constants/typography.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/e2ee_sentinel_presenter.dart';
import '../../../core/widgets/bubbles/bubble_media_helper.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/mekaar_glass_blur_container.dart';
import '../../../core/widgets/mekaar_pinned_message_bar.dart';
import '../../../data/models/chat_theme_model.dart';
import '../../../data/models/message_model.dart';
import '../../../data/repositories/forwarding_protection_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../providers/chat_provider.dart';
import 'chat_selection_app_bar.dart';

/// Sub-komponen modular untuk Floating App Bar pada ChatScreen.
/// Mendukung 3 mode tampilan:
/// 1. [ChatSelectionAppBar] saat mode seleksi pesan aktif (_isSelectionMode).
/// 2. In-Chat Search Bar saat pencarian pesan aktif (_isSearching).
/// 3. [CustomAppBar] normal dengan indikator presence real-time, status mengetik,
///    tombol panggilan langsung, dan popup menu tindakan.
class ChatAppBar extends ConsumerWidget {
  final String chatId;
  final String chatName;
  final String avatarInitial;
  final String? avatarUrl;
  final bool isGuardian;
  final bool isGroup;
  final String? otherUserId;
  final int participantCount;
  final Map<String, String> participantNames;
  final ValueNotifier<DateTime?> otherLastSeenNotifier;
  final bool isMuted;

  // Mode Seleksi Pesan
  final bool isSelectionMode;
  final int totalSelectedCount;
  final Set<String> selectedMessageIds;
  final Set<String> selectedCallIds;
  final List<Message> rawMessages;
  final RoomForwardingProtection? forwardingProtection;
  final VoidCallback onClearSelection;
  final VoidCallback onReplySelectedMessage;
  final void Function(Message msg) onEditSelectedMessage;
  final VoidCallback onCopySelectedMessages;
  final VoidCallback onForwardSelectedMessages;
  final void Function(List<Message> files) onDownloadSelectedFiles;
  final void Function(List<Message> media) onSaveSelectedToVault;
  final void Function(List<Message> allMessages) onDeleteSelectedMessages;

  // Mode Pencarian Dalam Obrolan
  final bool isSearching;
  final String searchQuery;
  final TextEditingController searchController;
  final FocusNode inChatSearchFocusNode;
  final VoidCallback onCloseSearch;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onClearSearchQuery;
  final int? searchResultCount;
  final bool isFilterMode;
  final VoidCallback? onToggleFilterMode;
  final int currentHitIndex;
  final int totalHitCount;
  final VoidCallback? onPreviousHit;
  final VoidCallback? onNextHit;

  // Aksi Header & Menu
  final VoidCallback onAvatarTap;
  final void Function(String callType) onInitiateCall;
  final ValueChanged<String> onMenuActionSelected;
  final bool canPinMessages;
  final String? pinnedMessageId;
  final void Function(Message msg)? onPinToggleMessage;

  const ChatAppBar({
    super.key,
    required this.chatId,
    required this.chatName,
    required this.avatarInitial,
    this.avatarUrl,
    required this.isGuardian,
    required this.isGroup,
    this.otherUserId,
    this.participantCount = 0,
    this.participantNames = const {},
    required this.otherLastSeenNotifier,
    required this.isMuted,
    // Selection
    required this.isSelectionMode,
    required this.totalSelectedCount,
    required this.selectedMessageIds,
    required this.selectedCallIds,
    required this.rawMessages,
    this.forwardingProtection,
    required this.onClearSelection,
    required this.onReplySelectedMessage,
    required this.onEditSelectedMessage,
    required this.onCopySelectedMessages,
    required this.onForwardSelectedMessages,
    required this.onDownloadSelectedFiles,
    required this.onSaveSelectedToVault,
    required this.onDeleteSelectedMessages,
    // Search
    required this.isSearching,
    required this.searchQuery,
    required this.searchController,
    required this.inChatSearchFocusNode,
    required this.onCloseSearch,
    required this.onSearchChanged,
    required this.onClearSearchQuery,
    this.searchResultCount,
    this.isFilterMode = false,
    this.onToggleFilterMode,
    this.currentHitIndex = 0,
    this.totalHitCount = 0,
    this.onPreviousHit,
    this.onNextHit,
    // Actions
    required this.onAvatarTap,
    required this.onInitiateCall,
    required this.onMenuActionSelected,
    this.canPinMessages = false,
    this.pinnedMessageId,
    this.onPinToggleMessage,
  });

  bool _isCurrentlyOnline(DateTime? otherLastSeen) {
    if (otherLastSeen == null) return false;
    return DateTime.now().difference(otherLastSeen).inMinutes < 2;
  }

  String _formatPresenceSubtitle(DateTime? otherLastSeen) {
    if (otherLastSeen == null) return 'Terakhir dilihat baru-baru ini';

    final now = DateTime.now();
    final lastSeen = otherLastSeen.toLocal();
    final diff = now.difference(lastSeen);

    if (diff.inMinutes < 2) {
      return 'Daring';
    }

    final isSameDay =
        now.year == lastSeen.year &&
        now.month == lastSeen.month &&
        now.day == lastSeen.day;

    final yesterday = now.subtract(const Duration(days: 1));
    final isYesterday =
        yesterday.year == lastSeen.year &&
        yesterday.month == lastSeen.month &&
        yesterday.day == lastSeen.day;

    final hourStr = lastSeen.hour.toString().padLeft(2, '0');
    final minuteStr = lastSeen.minute.toString().padLeft(2, '0');
    final timeStr = '$hourStr:$minuteStr';

    if (isSameDay) {
      return 'Terakhir dilihat $timeStr';
    } else if (isYesterday) {
      return 'Terakhir kemarin $timeStr';
    } else if (diff.inDays < 7) {
      const days = [
        'Senin',
        'Selasa',
        'Rabu',
        'Kamis',
        'Jumat',
        'Sabtu',
        'Minggu',
      ];
      final dayName = days[lastSeen.weekday - 1];
      return 'Terakhir $dayName $timeStr';
    } else if (now.year == lastSeen.year) {
      const monthNames = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'Mei',
        'Jun',
        'Jul',
        'Agu',
        'Sep',
        'Okt',
        'Nov',
        'Des',
      ];
      final monthName = monthNames[lastSeen.month - 1];
      return 'Terakhir ${lastSeen.day} $monthName';
    } else {
      final dayStr = lastSeen.day.toString().padLeft(2, '0');
      final monthStr = lastSeen.month.toString().padLeft(2, '0');
      final yearShort = lastSeen.year.toString().substring(2);
      return 'Terakhir $dayStr/$monthStr/$yearShort';
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ?? const ChatThemePreference();
    final roomThemeSpec = ChatPresetResolver.getRoomThemeSpec(
      chatPref,
      context,
    );

    // ──────────────────────────────────────────
    // 1. Mode Seleksi Pesan (Contextual Action Bar)
    // ──────────────────────────────────────────
    if (isSelectionMode) {
      final isSingle = totalSelectedCount == 1;
      final isForwardProtected = forwardingProtection?.effective ?? false;
      // Resolusi ID pengguna saat ini: gunakan fallback ke Supabase auth langsung
      // agar tombol edit tidak menghilang saat state Riverpod belum sinkron penuh.
      final currentUserId =
          ref.watch(authProvider).user?.id ??
          (SupabaseService.isInitialized
              ? Supabase.instance.client.auth.currentUser?.id
              : null);

      final canReply = isSingle && selectedMessageIds.length == 1;
      final singleSelectedMsg = isSingle && selectedMessageIds.length == 1
          ? rawMessages.cast<Message?>().firstWhere(
              (m) => m?.id == selectedMessageIds.first,
              orElse: () => null,
            )
          : null;
      // Tampilkan tombol edit untuk pesan teks milik pengirim sendiri.
      // Pembatasan Guardian & batas waktu 30 menit ditangani secara transparan
      // melalui snackbar edukasi saat tombol diketuk (bukan disembunyikan).
      final canEdit =
          singleSelectedMsg != null &&
          currentUserId != null &&
          singleSelectedMsg.senderId == currentUserId &&
          singleSelectedMsg.type == MessageType.text &&
          !singleSelectedMsg.isDeleted &&
          !E2eeSentinelPresenter.isSentinel(singleSelectedMsg.content);
      final hasCopyableText = rawMessages.any(
        (m) =>
            selectedMessageIds.contains(m.id) &&
            m.type == MessageType.text &&
            !m.isDeleted &&
            !E2eeSentinelPresenter.isSentinel(m.content) &&
            m.content.trim().isNotEmpty,
      );
      final canForward =
          !isForwardProtected &&
          selectedCallIds.isEmpty &&
          selectedMessageIds.isNotEmpty;

      final savableMediaMessages = rawMessages
          .where(
            (m) =>
                selectedMessageIds.contains(m.id) &&
                isMessageEligibleForVault(m),
          )
          .toList();
      final canSaveToVault =
          savableMediaMessages.isNotEmpty && selectedCallIds.isEmpty;

      final downloadableFileMessages = rawMessages
          .where(
            (m) =>
                selectedMessageIds.contains(m.id) &&
                !m.isDeleted &&
                !m.isSilentDeleted &&
                !m.isViewOnce &&
                (m.type == MessageType.file ||
                    m.type == MessageType.image ||
                    m.type == MessageType.video ||
                    m.type == MessageType.voice) &&
                m.mediaUrl != null &&
                m.mediaUrl!.isNotEmpty,
          )
          .toList();
      final canDownload =
          downloadableFileMessages.isNotEmpty && selectedCallIds.isEmpty;
      final canPin =
          isGroup &&
          canPinMessages &&
          isSingle &&
          singleSelectedMsg != null &&
          isMessageEligibleForPin(singleSelectedMsg);
      final isSelectedPinned =
          singleSelectedMsg != null && singleSelectedMsg.id == pinnedMessageId;

      return ChatSelectionAppBar(
        selectedCount: totalSelectedCount,
        canReply: canReply,
        canEdit: canEdit,
        hasCopyableText: hasCopyableText,
        canForward: canForward,
        canDownload: canDownload,
        canSaveToVault: canSaveToVault,
        canPin: canPin,
        isPinned: isSelectedPinned,
        surfaceColor: roomThemeSpec.glassBackgroundColor,
        textColor: roomThemeSpec.textColor,
        iconColor: roomThemeSpec.iconColor,
        onClose: onClearSelection,
        onReply: onReplySelectedMessage,
        onEdit: canEdit ? () => onEditSelectedMessage(singleSelectedMsg) : null,
        onCopy: onCopySelectedMessages,
        onForward: onForwardSelectedMessages,
        onDownload: () => onDownloadSelectedFiles(downloadableFileMessages),
        onSaveToVault: () => onSaveSelectedToVault(savableMediaMessages),
        onPinToggle: canPin && onPinToggleMessage != null
            ? () => onPinToggleMessage!(singleSelectedMsg)
            : null,
        onDelete: () => onDeleteSelectedMessages(rawMessages),
      );
    }

    final isDark = MekaarColors.isDarkContext(context);
    final frostedBg = MekaarColors.frostedSurfaceOf(context);
    final frostedBorder = MekaarColors.frostedBorderOf(context);
    final textPrimary = MekaarColors.textPrimaryOf(context);

    // ──────────────────────────────────────────
    // 2. Mode Pencarian Dalam Obrolan
    // ──────────────────────────────────────────
    if (isSearching) {
      final topPadding = MediaQuery.of(context).padding.top;
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final searchBlur = MekaarGlassBlurContainer(
        constraints: const BoxConstraints(minHeight: 52),
        borderRadius: roomThemeSpec.isMecha
            ? BorderRadius.zero
            : BorderRadius.circular(MekaarRadius.pill),
        border: roomThemeSpec.isMecha
            ? null
            : Border.all(color: frostedBorder, width: 1),
        customColor: frostedBg,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
            children: [
              IconButton(
                tooltip: 'Tutup pencarian',
                icon: Icon(
                  MekaarIcons.back,
                  color: roomThemeSpec.iconColor,
                  size: 20,
                ),
                onPressed: onCloseSearch,
              ),
              Expanded(
                child: TextField(
                  key: const ValueKey('in_chat_search_input'),
                  controller: searchController,
                  focusNode: inChatSearchFocusNode,
                  textInputAction: TextInputAction.search,
                  style: TextStyle(color: textPrimary, fontSize: 14),
                  decoration: MekaarTheme.borderlessInputDecoration(
                    hintText: 'Cari dalam obrolan...',
                    hintStyle: TextStyle(
                      color: MekaarColors.textMutedOf(context),
                      fontSize: 14,
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onChanged: onSearchChanged,
                ),
              ),
              if (searchQuery.isNotEmpty) ...[
                if (onToggleFilterMode != null)
                  IconButton(
                    icon: Icon(
                      isFilterMode
                          ? SolarIconsOutline.list
                          : SolarIconsOutline.magnifier,
                      color: isFilterMode
                          ? roomThemeSpec.primaryAccentColor
                          : MekaarColors.textMutedOf(context),
                      size: 18,
                    ),
                    tooltip: isFilterMode
                        ? 'Beralih ke mode sorot & lompat'
                        : 'Beralih ke mode saring',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onToggleFilterMode,
                  ),
                if (!isFilterMode) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    margin: const EdgeInsets.only(right: 2),
                    decoration: BoxDecoration(
                      color: roomThemeSpec.primaryAccentColor.withValues(
                        alpha: 0.15,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      totalHitCount > 0
                          ? '${currentHitIndex + 1}/$totalHitCount'
                          : '0/0',
                      style: MekaarTypography.labelSM.copyWith(
                        color: roomThemeSpec.textColor,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('search_prev_hit_button'),
                    icon: const Icon(SolarIconsOutline.altArrowUp, size: 16),
                    tooltip: 'Hasil lebih lama',
                    color: roomThemeSpec.iconColor,
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onPreviousHit,
                  ),
                  IconButton(
                    key: const ValueKey('search_next_hit_button'),
                    icon: const Icon(SolarIconsOutline.altArrowDown, size: 16),
                    tooltip: 'Hasil lebih baru',
                    color: roomThemeSpec.iconColor,
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onNextHit,
                  ),
                ] else if (searchResultCount != null) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    margin: const EdgeInsets.only(right: 4),
                    decoration: BoxDecoration(
                      color: roomThemeSpec.primaryAccentColor.withValues(
                        alpha: 0.15,
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$searchResultCount hasil',
                      style: MekaarTypography.labelSM.copyWith(
                        color: roomThemeSpec.textColor,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                IconButton(
                  tooltip: 'Hapus kata pencarian',
                  icon: Icon(
                    SolarIconsOutline.closeCircle,
                    color: MekaarColors.textMutedOf(context),
                    size: 18,
                  ),
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: onClearSearchQuery,
                ),
              ],
            ],
          ),
      );

      return Padding(
        padding: EdgeInsets.only(top: topPadding + 4, left: 12, right: 12),
        child: roomThemeSpec.isMecha
            ? ClipPath(
                clipper: const MechaChamferClipper(
                  chamfer: MechaThemeTokens.taillessChamfer,
                ),
                child: CustomPaint(
                  foregroundPainter: MechaChamferBorderPainter(
                    chamfer: MechaThemeTokens.taillessChamfer,
                    borderColor: isDark
                        ? MechaThemeTokens.armorWhite
                        : MechaThemeTokens.navy,
                    bottomAccentColor: MechaThemeTokens.redAccent,
                    strokeWidth: 1.0,
                  ),
                  child: searchBlur,
                ),
              )
            : searchBlur,
      );
    }

    // ──────────────────────────────────────────
    // 3. CustomAppBar Normal (Floating Glass)
    // ──────────────────────────────────────────
    final typingUsers = ref.watch(typingUsersProvider(chatId));
    final isTyping = typingUsers.isNotEmpty;
    final groupTypingLabel = isGroup && isTyping
        ? formatGroupTypingLabel(typingUsers.keys, participantNames)
        : null;

    return ValueListenableBuilder<DateTime?>(
      valueListenable: otherLastSeenNotifier,
      builder: (context, lastSeen, _) {
        final isOnline = _isCurrentlyOnline(lastSeen);
        final showCalls =
            !isGroup &&
            chatId != 'room_welcome_mekaar';

        return CustomAppBar(
          isMaterialHeader: true,
          isComic: roomThemeSpec.isComic,
          isMecha: roomThemeSpec.isMecha,
          isPixel: roomThemeSpec.isPixel,
          isNeuro: roomThemeSpec.isNeuro,
          isCandy: roomThemeSpec.isCandy,
          isEco: roomThemeSpec.isEco,
          title: chatName,
          avatarInitial: avatarInitial,
          avatarUrl: avatarUrl,
          avatarHeroTag: 'avatar-room-$chatId',
          isGuardian: isGuardian,
          showOnlineIndicator: !isGroup,
          isOnline: !isGroup && (isOnline || isTyping),
          subtitle: isGroup
              ? (groupTypingLabel != null && groupTypingLabel.isNotEmpty
                    ? groupTypingLabel
                    : (participantCount > 0
                          ? '$participantCount anggota'
                          : null))
              : (isTyping
                    ? 'sedang mengetik...'
                    : _formatPresenceSubtitle(lastSeen)),
          glassBorder: roomThemeSpec.glassBorder,
          glassBackgroundColor: roomThemeSpec.glassBackgroundColor,
          iconColor: roomThemeSpec.iconColor,
          textColor: roomThemeSpec.textColor,
          subtitleColor: roomThemeSpec.isMecha && isTyping
              ? (Theme.of(context).brightness == Brightness.dark
                    ? MechaThemeTokens.cyanHud
                    : MechaThemeTokens.cyanLight)
              : roomThemeSpec.subtitleColor,
          onAvatarTap: onAvatarTap,
          actions: [
            if (isGroup && !showCalls)
              IconButton(
                key: const ValueKey('group_header_search_button'),
                icon: Icon(
                  MekaarIcons.search,
                  color: roomThemeSpec.iconColor,
                  size: 22,
                ),
                tooltip: 'Cari Pesan',
                onPressed: () => onMenuActionSelected('search'),
              ),
            if (showCalls) ...[
              IconButton(
                icon: Icon(
                  SolarIconsOutline.videocamera,
                  color: roomThemeSpec.iconColor,
                  size: 22,
                ),
                tooltip: 'Panggilan Video',
                onPressed: () => onInitiateCall('video'),
              ),
              IconButton(
                icon: Icon(
                  SolarIconsOutline.phoneRounded,
                  color: roomThemeSpec.iconColor,
                  size: 22,
                ),
                tooltip: 'Panggilan Suara',
                onPressed: () => onInitiateCall('voice'),
              ),
            ],
            PopupMenuButton<String>(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                side: BorderSide(color: frostedBorder, width: 1),
              ),
              color: frostedBg,
              surfaceTintColor: Colors.transparent,
              elevation: 10,
              shadowColor: Colors.black.withValues(alpha: isDark ? 0.45 : 0.18),
              padding: EdgeInsets.zero,
              icon: Icon(
                SolarIconsOutline.menuDots,
                color: roomThemeSpec.iconColor,
              ),
              onSelected: onMenuActionSelected,
              itemBuilder: (BuildContext context) => [
                PopupMenuItem<String>(
                  value: 'info',
                  child: Row(
                    children: [
                      Icon(
                        isGroup
                            ? SolarIconsOutline.usersGroupTwoRounded
                            : SolarIconsOutline.user,
                        size: 20,
                        color: textPrimary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          isGroup ? 'Info Grup' : 'Info Kontak',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'search',
                  child: Row(
                    children: [
                      Icon(
                        SolarIconsOutline.magnifier,
                        size: 20,
                        color: textPrimary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Cari Pesan',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'mute',
                  child: Row(
                    children: [
                      Icon(
                        isMuted
                            ? SolarIconsOutline.volumeLoud
                            : SolarIconsOutline.volumeCross,
                        size: 20,
                        color: textPrimary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          isMuted ? 'Bunyikan Notifikasi' : 'Bisukan Notifikasi',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'theme',
                  child: Row(
                    children: [
                      Icon(
                        SolarIconsOutline.palette,
                        size: 20,
                        color: textPrimary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Tema & Wallpaper Chat',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'privacy_settings',
                  child: Row(
                    children: [
                      Icon(
                        SolarIconsOutline.incognito,
                        size: 20,
                        color: textPrimary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Pengaturan Privasi Obrolan',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  value: 'clear',
                  child: Row(
                    children: [
                      Icon(
                        SolarIconsOutline.eraser,
                        size: 20,
                        color: MekaarColors.warning,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Bersihkan Riwayat (Hanya Saya)',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(
                        MekaarIcons.delete,
                        size: 20,
                        color: MekaarColors.sosRed,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Hapus Obrolan (Hanya Saya)',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: MekaarColors.sosRed,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}
