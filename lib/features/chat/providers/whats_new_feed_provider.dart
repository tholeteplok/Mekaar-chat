import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/whats_new_card_filter.dart';
import '../../../data/models/whats_new_feed_model.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/whats_new_feed_service.dart';
import '../../auth/providers/auth_provider.dart';

final whatsNewFeedServiceProvider = Provider<WhatsNewFeedService>((ref) {
  return WhatsNewFeedService();
});

final whatsNewFeedProvider =
    StateNotifierProvider<WhatsNewFeedNotifier, WhatsNewFeedState>((ref) {
  final service = ref.watch(whatsNewFeedServiceProvider);
  final authState = ref.watch(authProvider);
  return WhatsNewFeedNotifier(
    service: service,
    initialSpace: authState.vaultSpace,
    initialLocked: authState.isPinLocked,
  );
});

class WhatsNewFeedNotifier extends StateNotifier<WhatsNewFeedState> {
  final WhatsNewFeedService _service;
  VaultSpace _space;
  bool _isLocked;
  int _generation = 0;

  WhatsNewFeedNotifier({
    required WhatsNewFeedService service,
    required VaultSpace initialSpace,
    required bool initialLocked,
  }) : _service = service,
       _space = initialSpace,
       _isLocked = initialLocked,
       super(WhatsNewFeedState.empty) {
    if (!_isLocked) {
      refresh();
    }
  }

  VaultSpace get currentSpace => _space;
  bool get isLocked => _isLocked;

  /// Dipanggil saat kunci aplikasi atau perpindahan mode (`master`/`guest`/`duress`) terjadi.
  /// - Saat terkunci atau `duress`: membatalkan unduhan aktif (`_generation++`) dan mengosongkan state.
  /// - Saat beralih ke `guest`: langsung menyaring kartu `master_only` dari state aktif
  ///   serta mematikan `shouldAutoOpenOnce` tanpa mengonsumsi penanda Master.
  void handleLifecycleOrModeChange({
    required VaultSpace space,
    required bool isLocked,
  }) {
    final prevSpace = _space;
    final prevLocked = _isLocked;
    _space = space;
    _isLocked = isLocked;

    if (isLocked) {
      _generation++;
      if (state != WhatsNewFeedState.empty) {
        state = WhatsNewFeedState.empty;
      }
      return;
    }

    if (space == VaultSpace.guest && state.release != null) {
      _generation++;
      final guestCards = state.verifiedCards
          .where((c) => c.audience == WhatsNewAudience.all)
          .toList();
      final filteredRelease = state.release!.copyWith(
        cards: state.release!.cards
            .where((c) => c.audience == WhatsNewAudience.all)
            .toList(),
      );
      final guestHistory = state.visibleReleasesFor(VaultSpace.guest);
      state = state.copyWith(
        release: filteredRelease,
        verifiedCards: guestCards,
        historyReleases: guestHistory,
        isLoading: false,
      );
      return;
    }

    if (prevLocked != isLocked || prevSpace != space) {
      refresh();
    }
  }

  Future<void> refresh() async {
    if (_isLocked) {
      _generation++;
      state = WhatsNewFeedState.empty;
      return;
    }

    final myGen = ++_generation;
    final targetSpace = _space;
    state = state.copyWith(isLoading: true);

    final catalogResult = await _service.fetchCatalog(space: targetSpace);
    if (!mounted || myGen != _generation || _isLocked) {
      return;
    }

    final release = catalogResult.release;
    final installedVersion = await _service.getInstalledAppVersion();
    if (!mounted || myGen != _generation || _isLocked) {
      return;
    }

    final eligibleLatest =
        (release != null &&
            _service.isReleaseEligibleForVersion(release, installedVersion))
        ? release.copyWith(
            cards: release.cards
                .where(
                  (c) => !isWhatsNewGithubNotesCard(
                    captionId: c.captionId,
                    captionEn: c.captionEn,
                  ),
                )
                .toList(),
          )
        : null;

    final verifiedCards = eligibleLatest == null
        ? const <WhatsNewCard>[]
        : await _service.resolveVerifiedCards(
            eligibleLatest,
            space: targetSpace,
            installedVersion: installedVersion,
            isCancelled: () => !mounted || myGen != _generation || _isLocked,
          );
    if (!mounted || myGen != _generation || _isLocked) {
      return;
    }

    final historyReleases = await _service.loadVerifiedHistory(
      latestRelease: eligibleLatest,
      latestVerifiedCards: verifiedCards,
      space: targetSpace,
      installedVersion: installedVersion,
      isCancelled: () => !mounted || myGen != _generation || _isLocked,
    );
    if (!mounted || myGen != _generation || _isLocked) {
      return;
    }

    final activeRelease = (eligibleLatest != null && verifiedCards.isNotEmpty)
        ? eligibleLatest
        : (historyReleases.isNotEmpty ? historyReleases.last : null);
    if (activeRelease == null) {
      state = WhatsNewFeedState.empty;
      return;
    }
    final activeCards = (eligibleLatest != null && verifiedCards.isNotEmpty)
        ? verifiedCards
        : activeRelease.cards;

    final unread = await _service.hasUnreadForRelease(
      releaseVersion: activeRelease.version,
      space: targetSpace,
    );
    if (!mounted || myGen != _generation) return;

    state = WhatsNewFeedState(
      release: activeRelease,
      verifiedCards: activeCards,
      historyReleases: historyReleases,
      hasUnreadBadge: unread,
      isLoading: false,
      isOfflineFallback: catalogResult.isOfflineFallback,
      shouldAutoOpenOnce: unread && activeCards.isNotEmpty,
    );
  }

  Future<void> markOpened() async {
    final release = state.release;
    if (release == null) return;
    await _service.markReleaseOpened(version: release.version, space: _space);
    if (!mounted) return;
    state = state.copyWith(
      hasUnreadBadge: false,
      shouldAutoOpenOnce: false,
    );
  }

  Future<bool> isAutoShowEligible() async {
    final release = state.release;
    if (release == null || state.verifiedCards.isEmpty) return false;
    return _service.isAutoShowEligible(
      releaseVersion: release.version,
      space: _space,
    );
  }

  Future<bool> isAutoShowEligibleOnUpgrade() async {
    final release = state.release;
    if (release == null || state.verifiedCards.isEmpty) return false;
    final installedVersion = await _service.getInstalledAppVersion();
    if (installedVersion == null || installedVersion.isEmpty) return false;
    return _service.isAutoShowEligibleOnUpgrade(
      installedVersion: installedVersion,
      releaseVersion: release.version,
      space: _space,
    );
  }

  Future<void> markAutoShown() async {
    final release = state.release;
    if (release == null) return;
    final installedVersion = await _service.getInstalledAppVersion();
    await _service.markAutoShown(
      releaseVersion: release.version,
      space: _space,
      installedVersion: installedVersion,
    );
    if (mounted) {
      state = state.copyWith(shouldAutoOpenOnce: false);
    }
  }

  Future<bool> consumeAutoShowIfEligible() async {
    final release = state.release;
    if (release == null || state.verifiedCards.isEmpty) return false;
    final allowed = await _service.consumeAutoShowIfEligible(
      releaseVersion: release.version,
      space: _space,
    );
    if (allowed && mounted) {
      state = state.copyWith(shouldAutoOpenOnce: false);
    }
    return allowed;
  }
}
