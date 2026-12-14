import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/typography.dart';
import 'animations.dart';

/// Baris kontak resmi "Apa yang Baru" di daftar obrolan, sejajar dengan [ChatListTile].
///
/// Mengikuti urutan waktu rilis terbaru (`publishedAt`), menampilkan avatar logo
/// Mekaar, nama sesuai bahasa aplikasi ("Apa yang Baru" / "What's New"),
/// pratinjau "Yang baru di `v<versi>`", serta badge "Baru" hingga timeline dibuka.
class WhatsNewChatListTile extends StatelessWidget {
  final String releaseTitle;
  final String version;
  final bool showNewBadge;
  final DateTime? publishedAt;
  final VoidCallback onTap;

  const WhatsNewChatListTile({
    super.key,
    this.releaseTitle = '',
    required this.version,
    required this.showNewBadge,
    this.publishedAt,
    required this.onTap,
  });

  static final DateFormat _timeFormat = DateFormat('HH:mm');
  static final DateFormat _dateFormat = DateFormat('dd/MM');

  String _formatTimestamp(DateTime dt, {required bool isEn}) {
    final local = dt.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final target = DateTime(local.year, local.month, local.day);
    final diffDays = today.difference(target).inDays;
    if (diffDays == 0) return _timeFormat.format(local);
    if (diffDays == 1) return isEn ? 'Yesterday' : 'Kemarin';
    return _dateFormat.format(local);
  }

  @override
  Widget build(BuildContext context) {
    final isEn = Localizations.localeOf(context).languageCode == 'en';
    final displayName = isEn ? "What's New" : 'Apa yang Baru';
    final previewText = isEn
        ? "What's new in v$version"
        : 'Yang baru di v$version';
    final badgeText = isEn ? 'New' : 'Baru';
    final primary = MekaarColors.primaryOf(context);
    final formattedTime = publishedAt != null
        ? _formatTimestamp(publishedAt!, isEn: isEn)
        : null;

    final semanticLabel = showNewBadge
        ? '$displayName, $badgeText, $previewText'
        : '$displayName, $previewText';

    return Semantics(
      button: true,
      excludeSemantics: true,
      label: semanticLabel,
      onTap: onTap,
      child: MekaarFocusable(
        borderRadius: BorderRadius.zero,
        onActivate: onTap,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('whats_new_chat_list_tile'),
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 64),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Container(
                      width: MekaarSizes.avatarLg,
                      height: MekaarSizes.avatarLg,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: primary.withValues(alpha: 0.12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.asset(
                        'assets/logo/app_icon.webp',
                        width: MekaarSizes.avatarLg,
                        height: MekaarSizes.avatarLg,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => Icon(
                          Icons.campaign_rounded,
                          color: primary,
                          size: 24,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MekaarTypography.bodyMD.copyWith(
                                    fontSize: 16,
                                    fontWeight: showNewBadge
                                        ? FontWeight.w700
                                        : FontWeight.w600,
                                    color: MekaarColors.textPrimaryOf(context),
                                  ),
                                ),
                              ),
                              if (formattedTime != null) ...[
                                SizedBox(width: MekaarSpacing.sm),
                                Text(
                                  formattedTime,
                                  style: MekaarTypography.bodySM.copyWith(
                                    color: showNewBadge
                                        ? MekaarColors.accentTextOf(context)
                                        : MekaarColors.textMutedOf(context),
                                    fontWeight: showNewBadge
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
                              Expanded(
                                child: Text(
                                  previewText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MekaarTypography.bodySM.copyWith(
                                    color: MekaarColors.textSecondaryOf(context),
                                    fontWeight: showNewBadge
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                  ),
                                ),
                              ),
                              if (showNewBadge) ...[
                                SizedBox(width: MekaarSpacing.sm),
                                Container(
                                  key: const Key('whats_new_unread_badge'),
                                  constraints: const BoxConstraints(minWidth: 20),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: MekaarColors.accentOf(context),
                                    borderRadius: BorderRadius.circular(
                                      MekaarRadius.pill,
                                    ),
                                  ),
                                  child: Text(
                                    badgeText,
                                    textAlign: TextAlign.center,
                                    style: MekaarTypography.labelSM.copyWith(
                                      color: MekaarColors.pickContrastingInk(
                                        MekaarColors.accentOf(context),
                                        null,
                                        Colors.white,
                                        MekaarColors.nearBlackInk,
                                      ),
                                    ),
                                  ),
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
        ),
      ),
    );
  }
}
