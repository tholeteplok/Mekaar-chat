import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:lottie/lottie.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/video/mekaar_video_player_controller.dart';
import '../../../core/widgets/video/mekaar_video_player_screen.dart';
import '../../../data/models/whats_new_feed_model.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/whats_new_feed_provider.dart';

/// Ruang timeline resmi "Apa yang Baru" / "What's New" (pola akun resmi WhatsApp).
///
/// - Menampilkan kartu rilis terbaru di bagian bawah, dan rilis sebelumnya di atas
///   (`ListView.builder(reverse: true)`) sehingga pengguna dapat menggulir ke atas
///   untuk meninjau pembaruan terdahulu.
/// - Tanpa komposer pesan; menampilkan label jujur di bagian bawah.
/// - Menutup otomatis jika mode beralih ke `Duress` dan menyaring kartu `master_only`
///   saat beralih ke `Guest`.
class WhatsNewTimelineScreen extends ConsumerStatefulWidget {
  final MekaarVideoAdapterFactory? videoAdapterFactory;

  const WhatsNewTimelineScreen({super.key, this.videoAdapterFactory});

  @override
  ConsumerState<WhatsNewTimelineScreen> createState() =>
      _WhatsNewTimelineScreenState();
}

class _WhatsNewTimelineScreenState
    extends ConsumerState<WhatsNewTimelineScreen> {
  static final DateFormat _releaseDateFormat = DateFormat('dd MMM yyyy');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final space = ref.read(authProvider).vaultSpace;
      if (space == VaultSpace.master) {
        ref.read(whatsNewFeedProvider.notifier).markOpened();
      }
    });
  }

  void _openContactDetail() {
    Navigator.of(context).pushNamed(AppRoutes.whatsNewDetail);
  }

  Future<void> _openGithubUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _openInternalVideo(
    WhatsNewCard card, {
    required bool isEn,
  }) async {
    final path = card.localFilePath;
    if (path == null || path.isEmpty) return;
    final file = File(path);
    if (!await file.exists() || !mounted) return;

    final lifecycle = VideoPlaybackLifecycleService.instance;
    final playable = await lifecycle.preparePlayableFile(
      mediaId: 'whats_new_${card.id}',
      sourceFile: file,
      kind: VideoPlaybackKind.viewOnce,
      shredSourceIfCopied: false,
    );
    if (!mounted) {
      await lifecycle.onPlayerClosed(
        playbackFile: playable,
        kind: VideoPlaybackKind.viewOnce,
      );
      return;
    }
    final title = isEn ? "What's New" : 'Apa yang Baru';
    final caption = isEn && card.captionEn.isNotEmpty
        ? card.captionEn
        : card.captionId;
    await MekaarVideoPlayerScreen.open(
      context,
      file: playable,
      kind: VideoPlaybackKind.viewOnce,
      title: title,
      caption: caption,
      adapterFactory: widget.videoAdapterFactory,
      lifecycleService: lifecycle,
      onClosed: (f, k) => lifecycle.onPlayerClosed(playbackFile: f, kind: k),
    );
  }

  ({String title, String body}) _splitCaption(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (title: '', body: '');
    final idx = trimmed.indexOf('\n');
    if (idx < 0) return (title: '', body: trimmed);
    return (
      title: trimmed.substring(0, idx).trim(),
      body: trimmed.substring(idx + 1).trim(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final feedState = ref.watch(whatsNewFeedProvider);
    final isEn = Localizations.localeOf(context).languageCode == 'en';

    final visibleReleases = feedState.visibleReleasesFor(authState.vaultSpace);
    if (authState.vaultSpace == VaultSpace.duress || visibleReleases.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
      return const SizedBox.shrink();
    }

    // Terbaru di bawah, terlama di atas (reverse: true memetakan index 0 ke bawah)
    final reversedReleases = visibleReleases.reversed.toList();
    final displayName = isEn ? "What's New" : 'Apa yang Baru';
    final officialSubtitle =
        isEn ? 'Official Mekaar Account' : 'Akun Resmi Mekaar';
    final readonlyNotice = isEn
        ? 'Only Mekaar can send messages'
        : 'Hanya Mekaar yang bisa mengirim pesan';

    return MekaarScaffold(
      appBar: CustomAppBar(
        title: displayName,
        subtitle: officialSubtitle,
        avatarInitial: 'M',
        onAvatarTap: _openContactDetail,
        actions: [
          IconButton(
            key: const Key('whats_new_timeline_header'),
            tooltip: isEn ? 'Official info' : 'Info resmi',
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            icon: const Icon(MekaarIcons.info),
            onPressed: _openContactDetail,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              reverse: true,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              itemCount: reversedReleases.length,
              itemBuilder: (context, index) {
                final release = reversedReleases[index];
                return _buildReleaseBlock(
                  context,
                  release: release,
                  isEn: isEn,
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: MekaarColors.surfaceOf(context),
                border: Border(
                  top: BorderSide(
                    color: MekaarColors.borderOf(context).withValues(alpha: 0.4),
                  ),
                ),
              ),
              child: Padding(
                key: const Key('whats_new_readonly_footer'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 14,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      MekaarIcons.shieldOutline,
                      size: 16,
                      color: MekaarColors.textMutedOf(context),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        readonlyNotice,
                        textAlign: TextAlign.center,
                        style: MekaarTypography.bodySM.copyWith(
                          color: MekaarColors.textMutedOf(context),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReleaseBlock(
    BuildContext context, {
    required WhatsNewRelease release,
    required bool isEn,
  }) {
    final releaseTitle = isEn && release.titleEn.isNotEmpty
        ? release.titleEn
        : release.titleId;
    final dateText = _releaseDateFormat.format(release.publishedAt.toLocal());

    return Padding(
      key: Key('whats_new_release_block_${release.version}'),
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: CustomCard(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              borderRadius: MekaarRadius.pill,
              child: Text(
                'v${release.version} • $dateText',
                style: MekaarTypography.labelSM.copyWith(
                  color: MekaarColors.textSecondaryOf(context),
                ),
              ),
            ),
          ),
          if (releaseTitle.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              releaseTitle,
              textAlign: TextAlign.center,
              style: MekaarTypography.headingSM.copyWith(
                color: MekaarColors.textPrimaryOf(context),
              ),
            ),
          ],
          const SizedBox(height: 12),
          for (final card in release.cards) ...[
            _buildTimelineCard(context, card: card, isEn: isEn),
            const SizedBox(height: 12),
          ],
          if (release.githubUrl.startsWith('https://'))
            Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                child: OutlinedButton.icon(
                  key: Key('whats_new_github_${release.version}'),
                  onPressed: () => _openGithubUrl(release.githubUrl),
                  icon: const Icon(MekaarIcons.forward, size: 16),
                  label: Text(
                    isEn
                        ? 'Release Notes v${release.version}'
                        : 'Catatan Rilis v${release.version}',
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTimelineCard(
    BuildContext context, {
    required WhatsNewCard card,
    required bool isEn,
  }) {
    final primary = MekaarColors.primaryOf(context);
    final rawCaption = isEn && card.captionEn.isNotEmpty
        ? card.captionEn
        : card.captionId;
    final parsed = _splitCaption(rawCaption);
    final path = card.localFilePath;

    Widget mediaContent;
    if (path == null || path.isEmpty) {
      mediaContent = Icon(MekaarIcons.brokenImage, size: 40, color: primary);
    } else {
      switch (card.mediaType) {
        case WhatsNewMediaType.image:
          mediaContent = Image.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Icon(MekaarIcons.brokenImage, size: 40, color: primary),
          );
        case WhatsNewMediaType.lottie:
          mediaContent = Lottie.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Icon(MekaarIcons.play, size: 40, color: primary),
          );
        case WhatsNewMediaType.video:
          mediaContent = InkWell(
            key: Key('whats_new_timeline_video_${card.id}'),
            onTap: () => _openInternalVideo(card, isEn: isEn),
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: primary,
                      shape: BoxShape.circle,
                    ),
                    child: SizedBox(
                      width: 56,
                      height: 56,
                      child: Icon(
                        MekaarIcons.playBold,
                        color: MekaarColors.pickContrastingInk(
                          primary,
                          null,
                          Colors.white,
                          MekaarColors.nearBlackInk,
                        ),
                        size: 28,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    isEn ? 'Play Video' : 'Putar Video',
                    style: MekaarTypography.labelLG.copyWith(
                      color: MekaarColors.textPrimaryOf(context),
                    ),
                  ),
                ],
              ),
            ),
          );
      }
    }

    return CustomCard(
      key: Key('whats_new_timeline_card_${card.id}'),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: AspectRatio(
              aspectRatio: 4 / 3,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                child: ColoredBox(
                  color: MekaarColors.surface2Of(context),
                  child: Center(child: mediaContent),
                ),
              ),
            ),
          ),
          if (parsed.title.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              parsed.title,
              style: MekaarTypography.headingSM.copyWith(
                color: MekaarColors.textPrimaryOf(context),
              ),
            ),
          ],
          if (parsed.body.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              parsed.body,
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textSecondaryOf(context),
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
