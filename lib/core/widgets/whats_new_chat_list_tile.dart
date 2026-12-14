import 'package:flutter/material.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/typography.dart';
import 'animations.dart';

/// Baris khusus paling atas daftar chat untuk Feed "Apa yang Baru" Mekaar.
///
/// Menyerupai kontak semu: avatar logo Mekaar, nama "Apa yang Baru",
/// cuplikan judul rilis terbaru, penanda "Baru" sampai dibuka, dan tetap
/// bertahan di daftar sesudah dibaca.
class WhatsNewChatListTile extends StatelessWidget {
  final String releaseTitle;
  final String version;
  final bool showNewBadge;
  final VoidCallback onTap;

  const WhatsNewChatListTile({
    super.key,
    required this.releaseTitle,
    required this.version,
    required this.showNewBadge,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = MekaarColors.isDarkContext(context);
    final primary = MekaarColors.primaryOf(context);
    final surface = MekaarColors.surfaceOf(context);
    final borderColor = MekaarColors.borderOf(context).withValues(
      alpha: isDark ? 0.45 : 0.65,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Semantics(
        button: true,
        label: showNewBadge
            ? 'Apa yang Baru, Baru, $releaseTitle, ketuk untuk melihat'
            : 'Apa yang Baru, $releaseTitle, ketuk untuk melihat',
        onTap: onTap,
        child: MekaarFocusable(
          borderRadius: BorderRadius.circular(MekaarRadius.lg),
          onActivate: onTap,
          child: Material(
            color: surface,
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            child: InkWell(
              key: const Key('whats_new_chat_list_tile'),
              onTap: onTap,
              borderRadius: BorderRadius.circular(MekaarRadius.lg),
              child: Container(
                constraints: const BoxConstraints(minHeight: 64),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(MekaarRadius.lg),
                  border: Border.all(color: borderColor, width: 1),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: primary.withValues(alpha: 0.12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.asset(
                        'assets/logo/app_icon.webp',
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => Icon(
                          Icons.campaign_rounded,
                          color: primary,
                          size: 24,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  'Apa yang Baru',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MekaarTypography.bodySM.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: MekaarColors.textPrimaryOf(context),
                                  ),
                                ),
                              ),
                              if (showNewBadge) ...[
                                const SizedBox(width: 8),
                                Container(
                                  key: const Key('whats_new_unread_badge'),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: primary,
                                    borderRadius: BorderRadius.circular(
                                      MekaarRadius.pill,
                                    ),
                                  ),
                                  child: Text(
                                    'Baru',
                                    style: MekaarTypography.labelSM.copyWith(
                                      color: MekaarColors.pickContrastingInk(
                                        primary,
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
                          const SizedBox(height: 3),
                          Text(
                            releaseTitle.isNotEmpty
                                ? releaseTitle
                                : 'Pembaruan Mekaar v$version',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: MekaarTypography.subtitle.copyWith(
                              color: MekaarColors.textSecondaryOf(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: MekaarColors.textSecondaryOf(context),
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
