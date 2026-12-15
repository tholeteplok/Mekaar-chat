import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/motion.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/pin_verifier_service.dart';
import '../../../core/widgets/mekaar_pin_dots_indicator.dart';
import '../../../core/widgets/mekaar_pin_keypad.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../providers/auth_provider.dart';

/// Layar memblokir penuh (Keputusan #2 = A) bagi pengguna hanya-master untuk
/// menetapkan PIN kedua satu kali di sesi master.
/// Teks netral tanpa tombol tutup atau lewati.
class GuestPinSetupGateScreen extends ConsumerStatefulWidget {
  const GuestPinSetupGateScreen({super.key});

  @override
  ConsumerState<GuestPinSetupGateScreen> createState() =>
      _GuestPinSetupGateScreenState();
}

class _GuestPinSetupGateScreenState
    extends ConsumerState<GuestPinSetupGateScreen> {
  static const int _pinLength = 6;

  String _pin = '';
  String _firstPin = '';
  bool _isConfirming = false;
  bool _isSubmitting = false;
  bool _hasError = false;
  bool _obscurePin = true;
  String _statusMessage =
      'Buat PIN kedua (6 digit) untuk digunakan saat membuka aplikasi di depan orang lain.';

  void _handleKeyPress(String key) {
    if (_isSubmitting) return;
    if (_pin.length >= _pinLength && key != '⌫') return;

    if (key == '⌫') {
      if (_pin.isNotEmpty) {
        HapticService.trigger(MekaarHapticIntent.selection);
        setState(() {
          _pin = _pin.substring(0, _pin.length - 1);
          _hasError = false;
        });
      }
      return;
    }

    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      _pin += key;
      _hasError = false;
    });

    if (_pin.length == _pinLength) {
      _processPin();
    }
  }

  Future<void> _processPin() async {
    if (!_isConfirming) {
      if (PinPolicyValidator.isWeakPin(_pin)) {
        HapticService.trigger(MekaarHapticIntent.destructive);
        setState(() {
          _pin = '';
          _hasError = true;
          _statusMessage = PinPolicyValidator.genericRejectedMessage;
        });
        return;
      }
      final authRepo = ref.read(authRepositoryProvider);
      final collidesMaster = await authRepo.validatePIN(_pin);
      if (!mounted) return;
      if (collidesMaster) {
        HapticService.trigger(MekaarHapticIntent.destructive);
        setState(() {
          _pin = '';
          _hasError = true;
          _statusMessage = PinPolicyValidator.genericRejectedMessage;
        });
        return;
      }

      HapticService.trigger(MekaarHapticIntent.selection);
      setState(() {
        _firstPin = _pin;
        _pin = '';
        _isConfirming = true;
        _statusMessage = 'Masukkan PIN kedua sekali lagi untuk konfirmasi.';
      });
      return;
    }

    if (_pin != _firstPin) {
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _pin = '';
        _firstPin = '';
        _isConfirming = false;
        _hasError = true;
        _statusMessage = 'PIN kedua tidak cocok. Mulai dari awal.';
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _hasError = false;
      _statusMessage = 'Menyimpan PIN kedua...';
    });

    try {
      await ref.read(authProvider.notifier).setupDecoyPIN(_pin);
      await ref.read(authRepositoryProvider).clearPinSetupInProgress();
      if (!mounted) return;
      HapticService.trigger(MekaarHapticIntent.success);
      MekaarSnackbar.success(context, 'PIN kedua berhasil ditetapkan.');
      final authState = ref.read(authProvider);
      if (authState.needsUsername) {
        Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
      } else {
        Navigator.pushReplacementNamed(context, AppRoutes.home);
      }
    } catch (_) {
      if (!mounted) return;
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _isSubmitting = false;
        _pin = '';
        _firstPin = '';
        _isConfirming = false;
        _hasError = true;
        _statusMessage = PinPolicyValidator.genericRejectedMessage;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);
    final animationsDisabled = MediaQuery.of(context).disableAnimations;

    return PopScope(
      canPop: false,
      child: MekaarScaffold(
        flat: true,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  children: [
                    const SizedBox(height: 16),
                    Container(
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.blue.withValues(alpha: isDark ? 0.2 : 0.1),
                      ),
                      child: const Center(
                        child: Icon(
                          SolarIconsOutline.keyMinimalisticSquare,
                          color: AppColors.blue,
                          size: 34,
                        ),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      _isConfirming ? 'Konfirmasi PIN Kedua' : 'Buat PIN Kedua',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: textPrimary,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 8),
                    AnimatedSwitcher(
                      duration: animationsDisabled
                          ? Duration.zero
                          : MekaarMotion.fast,
                      child: Text(
                        _statusMessage,
                        key: ValueKey(_statusMessage),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          fontSize: 13,
                          color: _hasError ? MekaarColors.sosCoral : textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                Column(
                  children: [
                    IconButton(
                      icon: Icon(
                        _obscurePin
                            ? SolarIconsOutline.eyeClosed
                            : SolarIconsOutline.eye,
                        size: 22,
                        color: textSecondary,
                      ),
                      onPressed: _isSubmitting
                          ? null
                          : () => setState(() => _obscurePin = !_obscurePin),
                    ),
                    const SizedBox(height: 8),
                    MekaarPinDotsIndicator(
                      pinLength: _pinLength,
                      enteredLength: _pin.length,
                      isValidating: _isSubmitting,
                      hasError: _hasError,
                      obscurePin: _obscurePin,
                      pinText: _pin,
                      dotSize: 20.0,
                      dotSpacing: 10.0,
                      activeColor: AppColors.blue,
                      errorColor: MekaarColors.sosCoral,
                    ),
                  ],
                ),
                MekaarPinKeypad(
                  onKeyTap: _handleKeyPress,
                  disabled: _isSubmitting,
                  buttonHeight: 68,
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
