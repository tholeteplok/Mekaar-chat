import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lottie/lottie.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/models/whats_new_feed_model.dart';
import '../../data/services/database_key_service.dart';
import '../../data/services/video_playback_lifecycle_service.dart';
import '../../data/services/whats_new_feed_service.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/chat/providers/whats_new_feed_provider.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';
import 'mekaar_bottom_sheet.dart';
import 'video/mekaar_video_player_controller.dart';
import 'video/mekaar_video_player_screen.dart';

/// Penampil kartu geser Feed "Apa yang Baru" Mekaar.
///
/// Mendukung kartu gambar (WebP), animasi Lottie (JSON), serta video MP4 pendek
/// melalui pemutar internal [MekaarVideoPlayerScreen]. Kartu terakhir memuat
/// tombol tautan catatan rilis lengkap ke GitHub.
class WhatsNewFeedViewerSheet extends ConsumerStatefulWidget {
  final MekaarVideoAdapterFactory? videoAdapterFactory;
  final VideoPlaybackLifecycleService? videoLifecycleService;
  final Future<bool> Function(Uri uri)? launchUrlOverride;
  final VoidCallback? onPresented;

  const WhatsNewFeedViewerSheet({
    super.key,
    this.videoAdapterFactory,
    this.videoLifecycleService,
    this.launchUrlOverride,
    this.onPresented,
  });

  static Future<void> show(
    BuildContext context, {
    MekaarVideoAdapterFactory? videoAdapterFactory,
    VideoPlaybackLifecycleService? videoLifecycleService,
    Future<bool> Function(Uri uri)? launchUrlOverride,
    VoidCallback? onPresented,
  }) {
    return MekaarBottomSheet.show<void>(
      context: context,
      showDragHandle: true,
      showCloseButton: false,
      isScrollControlled: true,
      padding: EdgeInsets.zero,
      builder: (_) => WhatsNewFeedViewerSheet(
        videoAdapterFactory: videoAdapterFactory,
        videoLifecycleService: videoLifecycleService,
        launchUrlOverride: launchUrlOverride,
        onPresented: onPresented,
      ),
    );
  }

  @override
  ConsumerState<WhatsNewFeedViewerSheet> createState() =>
      _WhatsNewFeedViewerSheetState();
}

class _WhatsNewFeedViewerSheetState
    extends ConsumerState<WhatsNewFeedViewerSheet> {
  late final PageController _pageController;
  int _currentPage = 0;
  bool _presentedNotified = false;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _openGithubRelease(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') return;
    final launcher = widget.launchUrlOverride;
    if (launcher != null) {
      await launcher(uri);
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _openInternalVideo(WhatsNewCard card) async {
    final path = card.localFilePath;
    if (path == null || path.isEmpty) return;
    final lifecycle =
        widget.videoLifecycleService ?? VideoPlaybackLifecycleService.instance;
    final playable = await lifecycle.preparePlayableFile(
      mediaId: 'whats_new_${card.id}',
      sourceFile: File(path),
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
    await MekaarVideoPlayerScreen.open(
      context,
      file: playable,
      kind: VideoPlaybackKind.viewOnce,
      title: card.captionId,
      caption: card.captionId,
      adapterFactory: widget.videoAdapterFactory,
      lifecycleService: lifecycle,
      onClosed: (f, k) => lifecycle.onPlayerClosed(playbackFile: f, kind: k),
    );
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final feedState = ref.watch(whatsNewFeedProvider);

    // Interleaving pengaman: jika mode berubah ke Duress atau feed kosong saat terbuka, tutup sheet.
    if (authState.vaultSpace == VaultSpace.duress || !feedState.hasVisibleFeed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
      return const SizedBox.shrink();
    }

    final release = feedState.release!;
    final cards = feedState.verifiedCards
        .where(
          (c) =>
              authState.vaultSpace == VaultSpace.master ||
              c.audience == WhatsNewAudience.all,
        )
        .take(WhatsNewFeedService.maxCardsPerRelease)
        .toList();

    if (cards.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
      return const SizedBox.shrink();
    }

    if (!_presentedNotified) {
      _presentedNotified = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onPresented?.call();
        }
      });
    }

    final safeIndex = _currentPage.clamp(0, cards.length - 1);
    final isLastCard = safeIndex == cards.length - 1;
    final primary = MekaarColors.primaryOf(context);
    final maxHeight = MediaQuery.of(context).size.height * 0.82;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Apa yang Baru • v${release.version}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.headingSM.copyWith(
                          color: MekaarColors.textPrimaryOf(context),
                        ),
                      ),
                      if (release.titleId.isNotEmpty)
                        Text(
                          release.titleId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: MekaarTypography.subtitle.copyWith(
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  key: const Key('whats_new_close_button'),
                  tooltip: 'Tutup',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(
                    MekaarIcons.close,
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: PageView.builder(
              controller: _pageController,
              itemCount: cards.length,
              onPageChanged: (index) => setState(() => _currentPage = index),
              itemBuilder: (context, index) {
                final card = cards[index];
                return SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildMediaStage(context, card, primary),
                      const SizedBox(height: 14),
                      ..._buildCaptionWidgets(context, card.captionId),
                    ],
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(
                    cards.length,
                    (i) => Container(
                      width: i == safeIndex ? 18 : 8,
                      height: 8,
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      decoration: BoxDecoration(
                        color: i == safeIndex
                            ? primary
                            : MekaarColors.borderOf(context),
                        borderRadius: BorderRadius.circular(MekaarRadius.pill),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (safeIndex > 0)
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          child: OutlinedButton.icon(
                            onPressed: () {
                              _pageController.previousPage(
                                duration: const Duration(milliseconds: 240),
                                curve: Curves.easeOutCubic,
                              );
                            },
                            icon: const Icon(MekaarIcons.back, size: 18),
                            label: const Text('Sebelumnya'),
                          ),
                        )
                      else
                        const SizedBox(width: 48),
                      if (isLastCard)
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          child: ElevatedButton.icon(
                            key: const Key('whats_new_github_button'),
                            onPressed: () =>
                                _openGithubRelease(release.githubUrl),
                            icon: const Icon(MekaarIcons.forward, size: 18),
                            label: const Text('Lihat Catatan di GitHub'),
                          ),
                        )
                      else
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          child: ElevatedButton.icon(
                            key: const Key('whats_new_next_button'),
                            onPressed: () {
                              _pageController.nextPage(
                                duration: const Duration(milliseconds: 240),
                                curve: Curves.easeOutCubic,
                              );
                            },
                            icon: const Icon(MekaarIcons.forward, size: 18),
                            label: const Text('Berikutnya'),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMediaStage(
    BuildContext context,
    WhatsNewCard card,
    Color primary,
  ) {
    final path = card.localFilePath;
    final bg = MekaarColors.surface2Of(context);
    final border = MekaarColors.borderOf(context).withValues(alpha: 0.5);

    Widget content;
    if (path == null || path.isEmpty) {
      content = Icon(MekaarIcons.brokenImage, size: 40, color: primary);
    } else {
      switch (card.mediaType) {
        case WhatsNewMediaType.image:
          content = Image.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Icon(MekaarIcons.brokenImage, size: 40, color: primary),
          );
        case WhatsNewMediaType.lottie:
          content = Lottie.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Icon(MekaarIcons.play, size: 40, color: primary),
          );
        case WhatsNewMediaType.video:
          content = InkWell(
            key: Key('whats_new_video_play_${card.id}'),
            onTap: () => _openInternalVideo(card),
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: primary,
                      shape: BoxShape.circle,
                    ),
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
                  const SizedBox(height: 10),
                  Text(
                    'Putar Video',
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

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 240),
      child: AspectRatio(
        aspectRatio: 4 / 3,
        child: Container(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            border: Border.all(color: border),
          ),
          clipBehavior: Clip.antiAlias,
          child: Center(child: content),
        ),
      ),
    );
  }

  List<Widget> _buildCaptionWidgets(BuildContext context, String rawCaption) {
    final trimmed = rawCaption.trim();
    final newlineIdx = trimmed.indexOf('\n');
    if (newlineIdx <= 0) {
      return [
        Text(
          trimmed,
          style: MekaarTypography.bodyMD.copyWith(
            color: MekaarColors.textPrimaryOf(context),
          ),
        ),
      ];
    }
    final headline = trimmed.substring(0, newlineIdx).trim();
    final body = trimmed.substring(newlineIdx + 1).trim();
    return [
      Text(
        headline,
        style: MekaarTypography.headingSM.copyWith(
          color: MekaarColors.textPrimaryOf(context),
        ),
      ),
      if (body.isNotEmpty) ...[
        const SizedBox(height: 6),
        Text(
          body,
          style: MekaarTypography.bodyMD.copyWith(
            color: MekaarColors.textSecondaryOf(context),
          ),
        ),
      ],
    ];
  }
}
