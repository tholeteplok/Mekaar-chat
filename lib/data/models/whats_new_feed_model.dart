import 'package:flutter/foundation.dart';

import '../services/database_key_service.dart';

enum WhatsNewAudience {
  all('all'),
  masterOnly('master_only');

  final String wireValue;
  const WhatsNewAudience(this.wireValue);

  static WhatsNewAudience fromWire(String? raw) {
    return raw == 'master_only'
        ? WhatsNewAudience.masterOnly
        : WhatsNewAudience.all;
  }
}

enum WhatsNewMediaType {
  image('image'),
  lottie('lottie'),
  video('video');

  final String wireValue;
  const WhatsNewMediaType(this.wireValue);

  static WhatsNewMediaType fromWire(String? raw) {
    switch (raw) {
      case 'lottie':
        return WhatsNewMediaType.lottie;
      case 'video':
        return WhatsNewMediaType.video;
      case 'image':
      default:
        return WhatsNewMediaType.image;
    }
  }
}

@immutable
class WhatsNewCard {
  final String id;
  final String releaseId;
  final int sortOrder;
  final WhatsNewAudience audience;
  final WhatsNewMediaType mediaType;
  final String mediaUrl;
  final String sha256;
  final int bytes;
  final String captionId;
  final String captionEn;
  final String? localFilePath;

  const WhatsNewCard({
    required this.id,
    required this.releaseId,
    required this.sortOrder,
    required this.audience,
    required this.mediaType,
    required this.mediaUrl,
    required this.sha256,
    required this.bytes,
    required this.captionId,
    required this.captionEn,
    this.localFilePath,
  });

  String get fileExtension {
    switch (mediaType) {
      case WhatsNewMediaType.image:
        return 'webp';
      case WhatsNewMediaType.lottie:
        return 'json';
      case WhatsNewMediaType.video:
        return 'mp4';
    }
  }

  WhatsNewCard copyWith({
    String? id,
    String? releaseId,
    int? sortOrder,
    WhatsNewAudience? audience,
    WhatsNewMediaType? mediaType,
    String? mediaUrl,
    String? sha256,
    int? bytes,
    String? captionId,
    String? captionEn,
    String? localFilePath,
    bool clearLocalFilePath = false,
  }) {
    return WhatsNewCard(
      id: id ?? this.id,
      releaseId: releaseId ?? this.releaseId,
      sortOrder: sortOrder ?? this.sortOrder,
      audience: audience ?? this.audience,
      mediaType: mediaType ?? this.mediaType,
      mediaUrl: mediaUrl ?? this.mediaUrl,
      sha256: sha256 ?? this.sha256,
      bytes: bytes ?? this.bytes,
      captionId: captionId ?? this.captionId,
      captionEn: captionEn ?? this.captionEn,
      localFilePath: clearLocalFilePath
          ? null
          : (localFilePath ?? this.localFilePath),
    );
  }

  factory WhatsNewCard.fromJson(Map<String, dynamic> json) {
    return WhatsNewCard(
      id: json['id']?.toString() ?? '',
      releaseId: json['release_id']?.toString() ?? '',
      sortOrder: (json['sort_order'] as num?)?.toInt() ?? 0,
      audience: WhatsNewAudience.fromWire(json['audience']?.toString()),
      mediaType: WhatsNewMediaType.fromWire(json['media_type']?.toString()),
      mediaUrl: json['media_url']?.toString() ?? '',
      sha256: (json['sha256']?.toString() ?? '').toLowerCase(),
      bytes: (json['bytes'] as num?)?.toInt() ?? 0,
      captionId: json['caption_id']?.toString() ?? '',
      captionEn: json['caption_en']?.toString() ?? '',
      localFilePath: json['local_file_path']?.toString(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'release_id': releaseId,
      'sort_order': sortOrder,
      'audience': audience.wireValue,
      'media_type': mediaType.wireValue,
      'media_url': mediaUrl,
      'sha256': sha256,
      'bytes': bytes,
      'caption_id': captionId,
      'caption_en': captionEn,
      if (localFilePath != null) 'local_file_path': localFilePath,
    };
  }
}

@immutable
class WhatsNewRelease {
  final String id;
  final String version;
  final String titleId;
  final String titleEn;
  final DateTime publishedAt;
  final String githubUrl;
  final bool isActive;
  final List<WhatsNewCard> cards;

  const WhatsNewRelease({
    required this.id,
    required this.version,
    required this.titleId,
    required this.titleEn,
    required this.publishedAt,
    required this.githubUrl,
    required this.isActive,
    required this.cards,
  });

  WhatsNewRelease copyWith({
    String? id,
    String? version,
    String? titleId,
    String? titleEn,
    DateTime? publishedAt,
    String? githubUrl,
    bool? isActive,
    List<WhatsNewCard>? cards,
  }) {
    return WhatsNewRelease(
      id: id ?? this.id,
      version: version ?? this.version,
      titleId: titleId ?? this.titleId,
      titleEn: titleEn ?? this.titleEn,
      publishedAt: publishedAt ?? this.publishedAt,
      githubUrl: githubUrl ?? this.githubUrl,
      isActive: isActive ?? this.isActive,
      cards: cards ?? this.cards,
    );
  }

  factory WhatsNewRelease.fromJson(
    Map<String, dynamic> json, {
    List<WhatsNewCard>? cardsOverride,
  }) {
    final rawCards = (json['cards'] as List<dynamic>?) ?? const [];
    final parsedCards =
        cardsOverride ??
        rawCards
            .whereType<Map>()
            .map(
              (c) => WhatsNewCard.fromJson(Map<String, dynamic>.from(c)),
            )
            .toList()
          ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

    return WhatsNewRelease(
      id: json['id']?.toString() ?? '',
      version: json['version']?.toString() ?? '',
      titleId: json['title_id']?.toString() ?? '',
      titleEn: json['title_en']?.toString() ?? '',
      publishedAt: json['published_at'] != null
          ? (DateTime.tryParse(json['published_at'].toString()) ??
                DateTime.now().toUtc())
          : DateTime.now().toUtc(),
      githubUrl: json['github_url']?.toString() ?? '',
      isActive: json['is_active'] as bool? ?? false,
      cards: parsedCards,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'version': version,
      'title_id': titleId,
      'title_en': titleEn,
      'published_at': publishedAt.toUtc().toIso8601String(),
      'github_url': githubUrl,
      'is_active': isActive,
      'cards': cards.map((c) => c.toJson()).toList(),
    };
  }
}

@immutable
class WhatsNewFeedState {
  final WhatsNewRelease? release;
  final List<WhatsNewCard> verifiedCards;
  final List<WhatsNewRelease> historyReleases;
  final bool hasUnreadBadge;
  final bool isLoading;
  final bool isOfflineFallback;
  final bool shouldAutoOpenOnce;

  const WhatsNewFeedState({
    this.release,
    this.verifiedCards = const [],
    this.historyReleases = const [],
    this.hasUnreadBadge = false,
    this.isLoading = false,
    this.isOfflineFallback = false,
    this.shouldAutoOpenOnce = false,
  });

  static const empty = WhatsNewFeedState();

  bool get hasVisibleFeed => release != null && verifiedCards.isNotEmpty;

  /// Mengembalikan daftar rilis yang layak tampil sesuai [space] (urut terlama -> terbaru).
  /// - `duress`: selalu kosong.
  /// - `guest`: hanya kartu `audience == all`; rilis tanpa kartu tersisa dihilangkan.
  /// - `master`: semua rilis dengan minimal 1 kartu terverifikasi.
  List<WhatsNewRelease> visibleReleasesFor(VaultSpace space) {
    if (space == VaultSpace.duress) return const [];
    final source = historyReleases.isNotEmpty
        ? historyReleases
        : (hasVisibleFeed
              ? [release!.copyWith(cards: verifiedCards)]
              : const <WhatsNewRelease>[]);
    final result = <WhatsNewRelease>[];
    for (final rel in source) {
      final filteredCards = space == VaultSpace.guest
          ? rel.cards
                .where((c) => c.audience == WhatsNewAudience.all)
                .toList()
          : rel.cards;
      if (filteredCards.isNotEmpty) {
        result.add(rel.copyWith(cards: filteredCards));
      }
    }
    return result;
  }

  WhatsNewFeedState copyWith({
    WhatsNewRelease? release,
    bool clearRelease = false,
    List<WhatsNewCard>? verifiedCards,
    List<WhatsNewRelease>? historyReleases,
    bool? hasUnreadBadge,
    bool? isLoading,
    bool? isOfflineFallback,
    bool? shouldAutoOpenOnce,
  }) {
    return WhatsNewFeedState(
      release: clearRelease ? null : (release ?? this.release),
      verifiedCards: verifiedCards ?? this.verifiedCards,
      historyReleases: historyReleases ?? this.historyReleases,
      hasUnreadBadge: hasUnreadBadge ?? this.hasUnreadBadge,
      isLoading: isLoading ?? this.isLoading,
      isOfflineFallback: isOfflineFallback ?? this.isOfflineFallback,
      shouldAutoOpenOnce: shouldAutoOpenOnce ?? this.shouldAutoOpenOnce,
    );
  }
}
