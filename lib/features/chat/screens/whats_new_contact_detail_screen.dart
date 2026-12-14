import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../data/services/database_key_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/whats_new_feed_provider.dart';

/// Halaman detail kontak resmi "Apa yang Baru" / "What's New".
///
/// Menampilkan logo resmi Mekaar, nama sesuai bahasa aplikasi, keterangan resmi,
/// versi rilis terbaru, serta tautan catatan rilis di GitHub — tanpa aksi
/// panggilan atau pesan.
class WhatsNewContactDetailScreen extends ConsumerWidget {
  const WhatsNewContactDetailScreen({super.key});

  Future<void> _openGithubUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authState = ref.watch(authProvider);
    final feedState = ref.watch(whatsNewFeedProvider);
    final isEn = Localizations.localeOf(context).languageCode == 'en';

    if (authState.vaultSpace == VaultSpace.duress) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
      return const SizedBox.shrink();
    }

    final displayName = isEn ? "What's New" : 'Apa yang Baru';
    final officialBadge = isEn ? 'Official Mekaar Account' : 'Akun Resmi Mekaar';
    final descriptionText = isEn
        ? 'Official Mekaar channel for feature updates, security improvements, and release highlights. Replies are disabled because this is a one-way announcement feed.'
        : 'Akun resmi Mekaar untuk informasi pembaruan fitur, peningkatan keamanan, dan ringkasan rilis. Balasan dinonaktifkan karena saluran ini bersifat satu arah.';
    final latestRelease = feedState.release;
    final primary = MekaarColors.primaryOf(context);

    return MekaarScaffold(
      appBar: CustomAppBar(
        title: isEn ? 'Official Info' : 'Info Resmi',
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
        children: [
          Center(
            child: ClipOval(
              child: ColoredBox(
                color: primary.withValues(alpha: 0.12),
                child: SizedBox(
                  width: 96,
                  height: 96,
                  child: Image.asset(
                    'assets/logo/app_icon.webp',
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Icon(
                      Icons.campaign_rounded,
                      color: primary,
                      size: 44,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            displayName,
            textAlign: TextAlign.center,
            style: MekaarTypography.headingMD.copyWith(
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            officialBadge,
            textAlign: TextAlign.center,
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.accentTextOf(context),
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 20),
          CustomCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isEn ? 'About' : 'Keterangan Resmi',
                  style: MekaarTypography.labelLG.copyWith(
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  descriptionText,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                    height: 1.45,
                  ),
                ),
                if (latestRelease != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    isEn
                        ? 'Latest release: v${latestRelease.version}'
                        : 'Rilis terbaru: v${latestRelease.version}',
                    style: MekaarTypography.labelSM.copyWith(
                      color: MekaarColors.textMutedOf(context),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (latestRelease != null &&
              latestRelease.githubUrl.startsWith('https://')) ...[
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: ElevatedButton.icon(
                key: const Key('whats_new_detail_github_button'),
                onPressed: () => _openGithubUrl(latestRelease.githubUrl),
                icon: const Icon(MekaarIcons.forward, size: 18),
                label: Text(
                  isEn
                      ? 'Read Release Notes on GitHub'
                      : 'Lihat Catatan Rilis di GitHub',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
