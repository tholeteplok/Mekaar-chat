import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/haptic_service.dart';
import '../widgets/mekaar_snackbar.dart';

/// MekaarPublicUrlLauncher — Pembuka tautan eksternal & email resmi terpusat
/// dengan fallback aman serta hook pengujian (`testLaunchOverride`).
class MekaarPublicUrlLauncher {
  MekaarPublicUrlLauncher._();

  @visibleForTesting
  static Future<bool> Function(Uri uri)? testLaunchOverride;

  static Future<bool> open(
    BuildContext context,
    Uri uri, {
    Future<bool> Function(Uri uri, LaunchMode mode)? launcherOverride,
    bool showErrorSnackbar = true,
  }) async {
    HapticService.trigger(MekaarHapticIntent.selection);

    final override = testLaunchOverride;
    if (override != null) {
      return override(uri);
    }

    final launcher = launcherOverride ??
        (Uri target, LaunchMode mode) => launchUrl(target, mode: mode);
    final isMail = uri.scheme.toLowerCase() == 'mailto';

    try {
      if (await launcher(uri, LaunchMode.externalApplication)) {
        return true;
      }
      if (await launcher(uri, LaunchMode.platformDefault)) {
        return true;
      }
      if (!isMail && await launcher(uri, LaunchMode.inAppBrowserView)) {
        return true;
      }
    } catch (_) {
      try {
        if (await launcher(uri, LaunchMode.platformDefault)) {
          return true;
        }
      } catch (_) {}
    }

    if (showErrorSnackbar && context.mounted) {
      MekaarSnackbar.error(
        context,
        isMail
            ? 'Tidak dapat membuka aplikasi email di perangkat ini.'
            : 'Tidak dapat membuka tautan. Periksa koneksi internet atau browser Anda.',
      );
    }
    return false;
  }
}
