import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../services/haptic_service.dart';

/// MekaarSnackbar — Snackbar terpusat bergaya MEKAAR.
///
/// Gantikan semua [ScaffoldMessenger.showSnackBar] dengan helper statis ini.
/// Tampilan: floating, radius pill, ikon Solar semantik, haptic ringan.
///
/// Contoh:
/// ```dart
/// MekaarSnackbar.success(context, 'Pesan terkirim');
/// MekaarSnackbar.error(context, 'Gagal mengirim');
/// MekaarSnackbar.info(context, 'Mode Sekali Lihat aktif');
/// ```
class MekaarSnackbar {
  MekaarSnackbar._();

  static const Duration _durationShort = Duration(milliseconds: 3500);
  static const Duration _durationLong = Duration(seconds: 5);
  static const Duration _durationUndo = Duration(seconds: 6);

  static Duration get defaultShortDuration => _durationShort;
  static Duration get defaultLongDuration => _durationLong;
  static Duration get defaultUndoDuration => _durationUndo;

  /// Sukses — teal kontras tinggi, ikon ceklis.
  static void success(
    BuildContext context,
    String message, {
    Duration duration = _durationShort,
  }) {
    HapticService.trigger(MekaarHapticIntent.success);
    _show(
      context,
      message,
      MekaarColors.safeTextOf(context),
      SolarIconsOutline.checkCircle,
      duration,
    );
  }

  /// Info netral — biru/cyan kontras tinggi, ikon info.
  static void info(
    BuildContext context,
    String message, {
    Duration duration = _durationShort,
  }) {
    HapticService.trigger(MekaarHapticIntent.selection);
    _show(
      context,
      message,
      MekaarColors.accentTextOf(context),
      SolarIconsOutline.infoCircle,
      duration,
    );
  }

  /// Error / destruktif — coral/merah kontras tinggi, ikon warning.
  static void error(
    BuildContext context,
    String message, {
    Duration duration = _durationLong,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    HapticService.trigger(MekaarHapticIntent.destructive);
    _show(
      context,
      message,
      MekaarColors.errorTextOf(context),
      SolarIconsOutline.dangerCircle,
      duration,
      action: (actionLabel != null && onAction != null)
          ? SnackBarAction(
              label: actionLabel,
              textColor: MekaarColors.accentTextOf(context),
              onPressed: () {
                HapticService.trigger(MekaarHapticIntent.selection);
                onAction();
              },
            )
          : null,
    );
  }

  /// Peringatan — amber kontras tinggi, ikon segitiga.
  static void warning(
    BuildContext context,
    String message, {
    Duration duration = _durationShort,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    HapticService.trigger(MekaarHapticIntent.warning);
    _show(
      context,
      message,
      MekaarColors.warnTextOf(context),
      SolarIconsOutline.dangerTriangle,
      duration,
      action: (actionLabel != null && onAction != null)
          ? SnackBarAction(
              label: actionLabel,
              textColor: MekaarColors.accentTextOf(context),
              onPressed: () {
                HapticService.trigger(MekaarHapticIntent.selection);
                onAction();
              },
            )
          : null,
    );
  }

  /// Menyembunyikan snackbar aktif seketika tanpa menunggu timer selesai.
  static void hide(BuildContext context) {
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
  }

  /// Urungkan (Undo) — aksi dapat dibalik, durasi 6 detik, aksi SnackBarAction.
  static void undo(
    BuildContext context,
    String message, {
    required VoidCallback onUndo,
    Duration duration = _durationUndo,
    String actionLabel = 'Urungkan',
  }) {
    HapticService.trigger(MekaarHapticIntent.selection);
    _show(
      context,
      message,
      MekaarColors.accentTextOf(context),
      SolarIconsOutline.infoCircle,
      duration,
      action: SnackBarAction(
        label: actionLabel,
        textColor: MekaarColors.accentTextOf(context),
        onPressed: () {
          HapticService.trigger(MekaarHapticIntent.success);
          onUndo();
        },
      ),
    );
  }

  static void _show(
    BuildContext context,
    String message,
    Color accentColor,
    IconData icon,
    Duration duration, {
    SnackBarAction? action,
  }) {
    final messenger = ScaffoldMessenger.of(context);
    // Hapus snackbar existing agar tidak bertumpuk
    messenger.hideCurrentSnackBar();

    messenger.showSnackBar(
      SnackBar(
        persist: false,
        dismissDirection: DismissDirection.horizontal,
        action: action,
        content: Semantics(
          liveRegion: true,
          container: true,
          label: message,
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: accentColor, size: 20),
              ),
              const SizedBox(width: MekaarSpacing.md),
              Expanded(
                child: Text(
                  message,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurface,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
        duration: duration,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(
          MekaarSpacing.lg,
          0,
          MekaarSpacing.lg,
          MekaarSpacing.lg + 90, // Di atas nav bar
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.lg,
          vertical: MekaarSpacing.md,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MekaarRadius.lg),
        ),
        backgroundColor: MekaarColors.surfaceOf(context),
        elevation: 8,
      ),
    );
  }
}
