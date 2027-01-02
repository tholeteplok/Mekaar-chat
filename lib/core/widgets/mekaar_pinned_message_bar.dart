import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../data/models/message_model.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';
import '../utils/e2ee_sentinel_presenter.dart';
import '../utils/group_resend_marker_resolver.dart';
import 'bubbles/bubble_media_helper.dart';
import 'mekaar_glass_blur_container.dart';

/// Apakah [msg] layak disematkan di obrolan grup.
/// Menolak pesan terhapus, sistem, kontrol, view-once, sending, sentinel E2EE,
/// dan pesan permintaan kirim ulang.
bool isMessageEligibleForPin(Message msg) {
  if (msg.isDeleted || msg.isSilentDeleted) return false;
  if (msg.type == MessageType.system) return false;
  if (msg.isControlEvent) return false;
  if (msg.isViewOnce) return false;
  if (msg.isSending) return false;
  if (E2eeSentinelPresenter.isSentinel(msg.content)) return false;
  if (GroupResendMarkerResolver.isResendRequestMessage(msg)) return false;
  return true;
}

/// Gate visibilitas banner pesan disematkan (Opsi A — E2EE murni).
/// Menyembunyikan banner untuk anggota baru bila pesan dibuat pada atau sebelum
/// batas `history_cleared_at` miliknya, meskipun admin menyematkan ulang pesan itu.
bool shouldShowPinnedMessageBanner({
  required String? pinnedMessageId,
  required DateTime? pinnedMessageCreatedAt,
  required DateTime? myHistoryClearedAt,
  bool historyClearedKnown = true,
}) {
  if (pinnedMessageId == null || pinnedMessageId.isEmpty) return false;
  // C29: metadata cutoff tak diketahui -> fail-closed.
  if (!historyClearedKnown) return false;
  if (myHistoryClearedAt != null) {
    // C29 / R10: Fail-closed bila cutoff aktif tetapi waktu pembuatan pin tidak diketahui.
    if (pinnedMessageCreatedAt == null) return false;
    if (!pinnedMessageCreatedAt.toUtc().isAfter(myHistoryClearedAt.toUtc())) {
      return false;
    }
  }
  return true;
}

/// Menghasilkan cuplikan 1 baris yang aman untuk banner pesan disematkan.
/// Tidak pernah membocorkan sentinel E2EE mentah atau ciphertext `[E2EE:...]`.
String formatPinnedMessagePreview(Message? message) {
  if (message == null) return 'Ketuk untuk melihat pesan disematkan';
  if (message.isDeleted || message.isSilentDeleted) {
    return 'Pesan telah dihapus';
  }
  final raw = message.content.trim();
  if (E2eeSentinelPresenter.isSentinel(raw) || raw.startsWith('[E2EE:')) {
    return 'Pesan disematkan';
  }
  switch (message.type) {
    case MessageType.image:
      final caption = parseMediaPayload(message).caption.trim();
      return caption.isNotEmpty ? 'Foto: $caption' : 'Foto';
    case MessageType.video:
      final caption = parseMediaPayload(message).caption.trim();
      return caption.isNotEmpty ? 'Video: $caption' : 'Video';
    case MessageType.voice:
      return 'Pesan suara';
    case MessageType.file:
      return 'Berkas';
    case MessageType.location:
      return 'Lokasi';
    case MessageType.system:
      return 'Pesan sistem';
    case MessageType.text:
      return raw.isEmpty ? 'Pesan disematkan' : raw.replaceAll('\n', ' ');
  }
}

/// Bar terpusat untuk menampilkan 1 pesan disematkan aktif pada obrolan grup.
class MekaarPinnedMessageBar extends StatelessWidget {
  final String previewText;
  final String? senderName;
  final bool canUnpin;
  final VoidCallback onTap;
  final VoidCallback? onUnpin;
  final Color? accentColor;
  final Color? textColor;
  final Color? subtitleColor;
  final Color? glassBackgroundColor;
  final Border? glassBorder;

  const MekaarPinnedMessageBar({
    super.key,
    required this.previewText,
    this.senderName,
    this.canUnpin = false,
    required this.onTap,
    this.onUnpin,
    this.accentColor,
    this.textColor,
    this.subtitleColor,
    this.glassBackgroundColor,
    this.glassBorder,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveAccent = accentColor ?? MekaarColors.accentTextOf(context);
    final effectiveText = textColor ?? MekaarColors.textPrimaryOf(context);
    final effectiveSubtitle =
        subtitleColor ?? MekaarColors.textSecondaryOf(context);
    final title = (senderName != null && senderName!.trim().isNotEmpty)
        ? 'Pesan Disematkan • ${senderName!.trim()}'
        : 'Pesan Disematkan';

    return MekaarGlassBlurContainer(
      borderRadius: BorderRadius.circular(MekaarRadius.md),
      customColor: glassBackgroundColor,
      border: glassBorder,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey('pinned_message_bar_body'),
          borderRadius: BorderRadius.circular(MekaarRadius.md),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.sm,
              vertical: MekaarSpacing.xs,
            ),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 32,
                  decoration: BoxDecoration(
                    color: effectiveAccent,
                    borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  ),
                ),
                const SizedBox(width: MekaarSpacing.sm),
                Icon(MekaarIcons.pin, size: 16, color: effectiveAccent),
                const SizedBox(width: MekaarSpacing.xs),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.caption.copyWith(
                          color: effectiveAccent,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        previewText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.caption.copyWith(
                          color: effectiveSubtitle,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
                if (canUnpin && onUnpin != null)
                  IconButton(
                    key: const ValueKey('pinned_message_unpin_button'),
                    icon: Icon(
                      SolarIconsOutline.closeCircle,
                      size: 18,
                      color: effectiveText,
                    ),
                    tooltip: 'Lepas Sematan',
                    visualDensity: VisualDensity.compact,
                    onPressed: onUnpin,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
