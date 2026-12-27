import 'package:flutter/foundation.dart';

import '../constants/public_urls.dart';
import '../services/opt_in_diagnostics_service.dart';

/// Kelas lingkungan perangkat kasar untuk prefill laporan bug.
/// Sengaja tidak memuat identitas, URL server, kontak, pesan, merek mentah,
/// maupun mode sesi PIN.
@immutable
class BugReportEnvironment {
  final String? appVersion;
  final String? platform;
  final String? osBucket;
  final String? ramBucket;

  const BugReportEnvironment({
    this.appVersion,
    this.platform,
    this.osBucket,
    this.ramBucket,
  });

  static const BugReportEnvironment unknown = BugReportEnvironment();
}

@immutable
class BugReportContent {
  final String title;
  final String body;

  const BugReportContent({
    required this.title,
    required this.body,
  });
}

@immutable
class BugReportChannels {
  final Uri githubIssueUri;
  final Uri supportEmailUri;
  final String clipboardText;

  const BugReportChannels({
    required this.githubIssueUri,
    required this.supportEmailUri,
    required this.clipboardText,
  });
}

/// Pembangun teks laporan bug murni (tanpa widget) yang dipakai bersama oleh
/// seluruh saluran: GitHub Issue, email dukungan, dan salin teks.
class BugReportBuilder {
  BugReportBuilder._();

  static const String defaultTitle = '[Bug]: ';
  static const String unknownLabel = 'Tidak diketahui';

  static String formatVersion(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return unknownLabel;
    final clean = trimmed.toLowerCase().startsWith('v')
        ? trimmed.substring(1).trim()
        : trimmed;
    if (clean.isEmpty || clean == '0.0.0') return unknownLabel;
    return 'v$clean';
  }

  static String formatPlatform(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'android':
        return 'Android';
      case 'ios':
        return 'iOS';
      default:
        return 'Lainnya';
    }
  }

  static String formatOsBucket(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'lte_11':
        return 'Android <= 11';
      case '12_13':
        return 'Android 12-13';
      case '14_plus':
        return 'Android 14+';
      case 'ios_lte_16':
        return 'iOS <= 16';
      case 'ios_17_plus':
        return 'iOS 17+';
      default:
        return unknownLabel;
    }
  }

  static String formatRamBucket(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'lte_4gb':
        return '<= 4 GB';
      case '6_8gb':
        return '6-8 GB';
      case 'gte_12gb':
        return '>= 12 GB';
      default:
        return unknownLabel;
    }
  }

  static BugReportContent build({
    String? appVersion,
    String? platform,
    String? osBucket,
    String? ramBucket,
    String? titleOverride,
  }) {
    final versionText = formatVersion(appVersion);
    final platformText = formatPlatform(platform);
    final osText = formatOsBucket(osBucket);
    final ramText = formatRamBucket(ramBucket);
    final title = (titleOverride != null && titleOverride.trim().isNotEmpty)
        ? titleOverride.trim()
        : defaultTitle;

    final body = [
      '## Ringkasan Masalah',
      '(Jelaskan secara singkat bug yang terjadi)',
      '',
      '## Langkah Reproduksi',
      '1. ...',
      '2. ...',
      '',
      '## Perilaku yang Diharapkan',
      '(Jelaskan apa yang seharusnya terjadi)',
      '',
      '## Perilaku Aktual',
      '(Jelaskan apa yang benar-benar terjadi)',
      '',
      '## Lingkungan',
      '- Versi aplikasi: $versionText',
      '- Platform: $platformText',
      '- Kelas perangkat: OS $osText, RAM $ramText',
    ].join('\n');

    return BugReportContent(title: title, body: body);
  }

  static BugReportChannels buildChannels({
    String? appVersion,
    String? platform,
    String? osBucket,
    String? ramBucket,
    String? titleOverride,
  }) {
    final content = build(
      appVersion: appVersion,
      platform: platform,
      osBucket: osBucket,
      ramBucket: ramBucket,
      titleOverride: titleOverride,
    );
    return BugReportChannels(
      githubIssueUri: MekaarPublicUrls.bugReportGithubIssue(
        title: content.title,
        body: content.body,
      ),
      supportEmailUri: MekaarPublicUrls.supportMailto(
        subject: content.title,
        body: content.body,
      ),
      clipboardText: content.body,
    );
  }

  /// Membaca kelas perangkat kasar secara lokal (tanpa jaringan & tanpa memakai
  /// persetujuan/pengiriman log diagnostik opt-in).
  static Future<BugReportEnvironment> loadCurrentEnvironment() async {
    try {
      final tier = await OptInDiagnosticsService.instance.resolveDeviceTier();
      return BugReportEnvironment(
        appVersion: tier.appVersion,
        platform: tier.platform,
        osBucket: tier.osBucket,
        ramBucket: tier.ramBucket,
      );
    } catch (_) {
      return BugReportEnvironment.unknown;
    }
  }
}
