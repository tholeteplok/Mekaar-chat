import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../constants/colors.dart';
import '../constants/motion.dart';
import '../constants/typography.dart';
import '../routes/app_routes.dart';
import '../services/haptic_service.dart';
import 'mekaar_bottom_sheet.dart';
import 'mekaar_pin_dots_indicator.dart';
import 'mekaar_pin_keypad.dart';
import '../../data/services/database_key_service.dart';
import '../../data/services/local_vault_database.dart';
import '../../features/auth/providers/auth_provider.dart';

/// Sheet verifikasi PIN 6-digit terpusat untuk mengamankan akses fitur sensitif
/// seperti Brankas Berkas dan Arsip Percakapan.
class MekaarPinVerificationSheet extends ConsumerStatefulWidget {
  final String title;
  final String subtitle;
  final bool allowDuress;
  final bool allowDecoy;
  final bool bindToActiveSession;
  final bool returnVerifiedPin;
  final String? targetUserId;

  const MekaarPinVerificationSheet({
    super.key,
    required this.title,
    required this.subtitle,
    this.allowDuress = true,
    this.allowDecoy = false,
    this.bindToActiveSession = false,
    this.returnVerifiedPin = false,
    this.targetUserId,
  });

  /// Menampilkan sheet verifikasi PIN modal.
  /// Mengembalikan `true` jika PIN terverifikasi dengan benar, atau `false` jika dibatalkan.
  static Future<bool> verify(
    BuildContext context, {
    String title = 'Verifikasi PIN Keamanan',
    String subtitle = 'Masukkan 6 digit PIN untuk melanjutkan',
    bool allowDuress = true,
    bool allowDecoy = false,
    bool bindToActiveSession = false,
    String? targetUserId,
  }) async {
    final result = await MekaarBottomSheet.show<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => MekaarPinVerificationSheet(
        title: title,
        subtitle: subtitle,
        allowDuress: allowDuress,
        allowDecoy: allowDecoy,
        bindToActiveSession: bindToActiveSession,
        targetUserId: targetUserId,
      ),
    );
    return result ?? false;
  }

  /// Menampilkan sheet verifikasi PIN modal dan mengembalikan PIN 6-digit yang
  /// terverifikasi (atau `null` jika dibatalkan) untuk kebutuhan derivasi Keystore sesaat.
  static Future<String?> verifyAndReturnPin(
    BuildContext context, {
    String title = 'Verifikasi PIN Utama',
    String subtitle = 'Masukkan 6 digit PIN Utama untuk melanjutkan',
    bool allowDuress = false,
    bool allowDecoy = false,
    bool bindToActiveSession = false,
  }) {
    return MekaarBottomSheet.show<String>(
      context: context,
      isScrollControlled: true,
      builder: (_) => MekaarPinVerificationSheet(
        title: title,
        subtitle: subtitle,
        allowDuress: allowDuress,
        allowDecoy: allowDecoy,
        bindToActiveSession: bindToActiveSession,
        returnVerifiedPin: true,
      ),
    );
  }

  @override
  ConsumerState<MekaarPinVerificationSheet> createState() =>
      _MekaarPinVerificationSheetState();
}

class _MekaarPinVerificationSheetState
    extends ConsumerState<MekaarPinVerificationSheet> {
  String _pin = '';
  static const int _pinLength = 6;
  bool _isVerifying = false;
  String? _errorMessage;

  void _handleKey(String key) {
    if (_isVerifying) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    if (key == '⌫') {
      if (_pin.isNotEmpty) {
        setState(() {
          _pin = _pin.substring(0, _pin.length - 1);
          _errorMessage = null;
        });
      }
      return;
    }

    if (_pin.length < _pinLength) {
      setState(() {
        _pin += key;
        _errorMessage = null;
      });
      if (_pin.length == _pinLength) {
        _submitPin();
      }
    }
  }

  Future<void> _submitPin() async {
    setState(() => _isVerifying = true);
    final stopwatch = Stopwatch()..start();

    try {
      final notifier = ref.read(authProvider.notifier);
      final isValid = widget.bindToActiveSession
          ? await notifier.verifyActiveSessionPin(
              _pin,
              userId: widget.targetUserId,
            )
          : await notifier.validatePIN(
              _pin,
              allowDuress: widget.allowDuress,
              allowDecoy: widget.allowDecoy,
            );

      if (!mounted) return;

      if (isValid) {
        final authState = ref.read(authProvider);
        final vaultSpace = authState.vaultSpace;
        try {
          final vaultKey = await DatabaseKeyService.instance.deriveVaultKey(
            _pin,
            space: vaultSpace,
          );
          DatabaseKeyService.instance.setActiveVaultKey(
            vaultKey,
            space: vaultSpace,
          );
          await LocalVaultDatabase.instance.openVault(
            key: vaultKey,
            space: vaultSpace,
            pin: _pin,
          );
        } catch (_) {}

        if (!mounted) return;

        // Anti-Timing Attack Floor: Samarkan durasi eksekusi
        final elapsed = stopwatch.elapsedMilliseconds;
        if (elapsed < 450 && !context.reduceMotion) {
          await Future.delayed(Duration(milliseconds: 450 - elapsed));
        }

        if (!mounted) return;
        HapticService.trigger(MekaarHapticIntent.success);
        Navigator.of(context).pop(widget.returnVerifiedPin ? _pin : true);
      } else {
        final elapsed = stopwatch.elapsedMilliseconds;
        if (elapsed < 450 && !context.reduceMotion) {
          await Future.delayed(Duration(milliseconds: 450 - elapsed));
        }

        if (!mounted) return;
        HapticService.trigger(MekaarHapticIntent.destructive);
        setState(() {
          _pin = '';
          _isVerifying = false;
          _errorMessage = 'PIN salah. Silakan coba lagi.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pin = '';
        _isVerifying = false;
        _errorMessage = 'Terjadi kesalahan saat memverifikasi PIN.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final isPinSet = authState.isPinSet || widget.targetUserId != null;
    final isLocked = authState.isPinLocked;

    if (!isPinSet) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: MekaarColors.warnAmber.withValues(alpha: 0.15),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                SolarIconsOutline.shieldWarning,
                color: MekaarColors.warnAmber,
                size: 36,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'PIN Keamanan Belum Diatur',
              style: MekaarTypography.headingMD.copyWith(
                color: MekaarColors.textPrimaryOf(context),
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Anda perlu membuat PIN 6 digit terlebih dahulu untuk mengamankan brankas dan arsip.',
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: MekaarColors.primaryOf(context),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () {
                  Navigator.pop(context, false);
                  Navigator.pushNamed(context, AppRoutes.pin, arguments: true);
                },
                child: const Text('Atur PIN Sekarang'),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      );
    }

    if (isLocked) {
      final rem = authState.remainingLockMinutes;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: MekaarColors.sosRed.withValues(alpha: 0.15),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                SolarIconsOutline.lockPassword,
                color: MekaarColors.sosRed,
                size: 36,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Akses PIN Terkunci Sementara',
              style: MekaarTypography.headingMD.copyWith(
                color: MekaarColors.sosRed,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Terlalu banyak percobaan PIN yang salah. Demi keamanan, silakan tunggu $rem menit sebelum mencoba lagi.',
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Tutup'),
            ),
            const SizedBox(height: 12),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 24, left: 16, right: 16, top: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: MekaarColors.primaryOf(context).withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(
              SolarIconsOutline.safeSquare,
              color: MekaarColors.primaryOf(context),
              size: 28,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            widget.title,
            style: MekaarTypography.headingMD.copyWith(
              color: MekaarColors.textPrimaryOf(context),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          Text(
            widget.subtitle,
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.textSecondaryOf(context),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),

          // Indikator 6-digit dots (MekaarPinDotsIndicator)
          MekaarPinDotsIndicator(
            pinLength: _pinLength,
            enteredLength: _pin.length,
            isValidating: _isVerifying,
            hasError: _errorMessage != null,
            dotSize: 14.0,
            dotSpacing: 16.0,
            activeColor: MekaarColors.primaryOf(context),
            errorColor: MekaarColors.sosRed,
          ),

          if (_errorMessage != null) ...[
            const SizedBox(height: 12),
            Text(
              _errorMessage!,
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.sosRed,
                fontWeight: FontWeight.bold,
              ),
            ),
          ] else
            const SizedBox(height: 24),

          // Keypad numerik
          MekaarPinKeypad(
            onKeyTap: _handleKey,
            disabled: _isVerifying,
            buttonHeight: 62,
          ),
        ],
      ),
    );
  }
}
