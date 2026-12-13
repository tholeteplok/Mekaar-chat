import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import 'animations.dart';

/// Keypad numerik PIN 3×4 tersentralisasi untuk seluruh alur PIN MEKAAR
/// (buka kunci utama, brankas, verifikasi PIN, ubah PIN, PIN tamu, PIN darurat,
/// serta tukar guardian).
///
/// Memenuhi seluruh lebar wadah dengan target tekan lebar (`>= 56dp` tinggi &
/// lebar penuh kolom), jarak antar-tombol rapat wajar (`8–10dp`), tombol
/// hapus berukuran identik dengan tombol angka, umpan balik taktil
/// [PressableScale] (`0.92`), serta aman di skala teks `2.0x`.
class MekaarPinKeypad extends StatelessWidget {
  /// Dipanggil dengan karakter digit `'0'`–`'9'` atau [backspaceKey] (`'⌫'`).
  final ValueChanged<String> onKeyTap;

  /// Menonaktifkan seluruh tombol (misal saat validasi sedang berjalan).
  final bool disabled;

  /// Nilai string yang diteruskan ke [onKeyTap] saat tombol hapus ditekan.
  final String backspaceKey;

  /// Label opsional di slot kiri bawah (misal `'Lupa\nPIN?'` atau `'Batal'`).
  final String? bottomLeftLabel;

  /// Label semantik opsional untuk slot kiri bawah.
  final String? bottomLeftSemanticLabel;

  /// Callback saat slot kiri bawah ditekan.
  final VoidCallback? onBottomLeftTap;

  /// Tinggi tombol minimum (selalu dijepit minimal `56.0dp`).
  final double buttonHeight;

  /// Jarak horizontal antar-kolom.
  final double horizontalGap;

  /// Jarak vertikal antar-baris.
  final double verticalGap;

  const MekaarPinKeypad({
    super.key,
    required this.onKeyTap,
    this.disabled = false,
    this.backspaceKey = '⌫',
    this.bottomLeftLabel,
    this.bottomLeftSemanticLabel,
    this.onBottomLeftTap,
    this.buttonHeight = 64.0,
    this.horizontalGap = 10.0,
    this.verticalGap = 8.0,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveHeight = buttonHeight < 56.0 ? 56.0 : buttonHeight;
    final rows = <List<String>>[
      ['1', '2', '3'],
      ['4', '5', '6'],
      ['7', '8', '9'],
      [
        bottomLeftLabel != null && onBottomLeftTap != null ? '__left__' : '',
        '0',
        backspaceKey,
      ],
    ];

    return ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: 56.0 * 3 + horizontalGap * 2,
        maxWidth: 120.0 * 3 + horizontalGap * 2,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (int r = 0; r < rows.length; r++) ...[
            if (r > 0) SizedBox(height: verticalGap),
            Row(
              children: [
                for (int c = 0; c < 3; c++) ...[
                  if (c > 0) SizedBox(width: horizontalGap),
                  Expanded(
                    child: _buildKeyCell(
                      context,
                      keyValue: rows[r][c],
                      height: effectiveHeight,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildKeyCell(
    BuildContext context, {
    required String keyValue,
    required double height,
  }) {
    if (keyValue.isEmpty) {
      return SizedBox(height: height);
    }

    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);
    final surface2 = MekaarColors.surface2Of(context);
    final cardBorder = MekaarColors.cardBorderOf(context);

    if (keyValue == '__left__') {
      final label = bottomLeftLabel!;
      final semantic = bottomLeftSemanticLabel ?? label.replaceAll('\n', ' ');
      return Semantics(
        button: true,
        enabled: !disabled,
        label: semantic,
        onTap: disabled ? null : onBottomLeftTap,
        child: ExcludeSemantics(
          child: PressableScale(
            scale: 0.92,
            haptic: false,
            onTap: disabled ? null : onBottomLeftTap,
            child: SizedBox(
              width: double.infinity,
              height: height,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      style: TextStyle(
                        color: disabled
                            ? textSecondary.withValues(alpha: 0.4)
                            : textSecondary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final isBackspace = keyValue == backspaceKey;
    final radius = BorderRadius.circular(height / 2);

    return Semantics(
      button: true,
      enabled: !disabled,
      label: isBackspace ? 'Hapus digit terakhir' : 'Angka $keyValue',
      onTap: disabled ? null : () => onKeyTap(keyValue),
      child: ExcludeSemantics(
        child: PressableScale(
          scale: 0.92,
          haptic: false,
          onTap: disabled ? null : () => onKeyTap(keyValue),
          child: Container(
            width: double.infinity,
            height: height,
            decoration: BoxDecoration(
              borderRadius: radius,
              color: isBackspace ? Colors.transparent : surface2,
              border: Border.all(
                color: isBackspace
                    ? Colors.transparent
                    : cardBorder.withValues(alpha: 0.4),
                width: 1,
              ),
            ),
            alignment: Alignment.center,
            child: isBackspace
                ? Icon(
                    SolarIconsOutline.backspace,
                    color: disabled
                        ? textPrimary.withValues(alpha: 0.4)
                        : textPrimary,
                    size: 24,
                  )
                : FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      keyValue,
                      style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w500,
                        color: disabled
                            ? textPrimary.withValues(alpha: 0.4)
                            : textPrimary,
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
