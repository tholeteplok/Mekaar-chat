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
import '../../../data/services/deep_link_service.dart';
import '../../../main.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';
import '../services/master_session_bootstrap.dart';
import 'new_device_onboarding_screen.dart';

/// Layar penetapan PIN kedua satu kali di sesi utama bagi pengguna lama
/// yang baru memiliki satu PIN.
/// Menyediakan jalan keluar untuk mengunci aplikasi kembali ke layar PIN.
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
      'Buat PIN kedua (6 digit) untuk digunakan saat membuka aplikasi di depan orang lain. Jika lupa, PIN kedua tidak dapat dipulihkan dari sesi lain.';

  void _lockAndExit() {
    if (_isSubmitting) return;
    HapticService.trigger(MekaarHapticIntent.selection);
    ref.read(autoLockControllerProvider).lockApplication(ref);
  }

  void _handleKeyPress(String key) {
    if (_isSubmitting || ref.read(authProvider).isPinLocked) return;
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
    final authRepo = ref.read(authRepositoryProvider);
    final verifier = LocalPinVerifierService(authRepo);

    if (!_isConfirming) {
      final check = await verifier.validateNewPinForActiveSession(
        newPin: _pin,
        isGuestSession: true,
      );
      if (!mounted) return;

      if (!check.accepted) {
        ref
            .read(authProvider.notifier)
            .syncPinLockoutState(
              attempts: check.attempts,
              lockedUntil: check.lockedUntil,
            );
        HapticService.trigger(MekaarHapticIntent.destructive);
        setState(() {
          _pin = '';
          _hasError = true;
          _statusMessage =
              check.errorMessage ?? PinPolicyValidator.genericRejectedMessage;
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
      await authRepo.clearPinSetupInProgress();
      await authRepo.clearPinLockout();
      if (!mounted) return;
      ref
          .read(authProvider.notifier)
          .syncPinLockoutState(attempts: 0, lockedUntil: null);
      HapticService.trigger(MekaarHapticIntent.success);
      MekaarSnackbar.success(context, 'PIN kedua berhasil ditetapkan.');
      final authState = ref.read(authProvider);
      // C25 / R10: Evaluasi onboarding perangkat baru sebelum masuk ke Home.
      if (!authState.isGuestActive) {
        var onboardingDecision = await shouldShowNewDeviceOnboarding(
          authState: authState,
          fetchServerTimeStrict: ref
              .read(authRepositoryProvider)
              .getServerTimeStrict,
        );
        while (isCleanSlateBlockedDecision(onboardingDecision) && mounted) {
          final retry = await showNewDeviceStorageErrorRetryDialog(context);
          if (!mounted || !retry) return;
          onboardingDecision = await shouldShowNewDeviceOnboarding(
            authState: authState,
            fetchServerTimeStrict: ref
                .read(authRepositoryProvider)
                .getServerTimeStrict,
          );
        }
        if (!mounted) return;
        if (onboardingDecision == NewDeviceOnboardingDecision.showOnboarding ||
            onboardingDecision ==
                NewDeviceOnboardingDecision.needsManualChoice) {
          Navigator.pushReplacementNamed(
            context,
            AppRoutes.newDeviceOnboarding,
            arguments:
                onboardingDecision ==
                NewDeviceOnboardingDecision.needsManualChoice,
          );
          return;
        }
        final uid = authState.user?.id;
        if (uid != null && uid.isNotEmpty) {
          final durable = await ensureCleanSlateDecisionDurableBeforeHome(
            context,
            uid,
          );
          if (!durable || !mounted) return;
        }
      }
      // C25 / R10: Gerbang PIN kedua sesi master wajib prepareSession
      // sebelum home (vault master, cache room, draft, purge) — jalur
      // ini sebelumnya masuk home tanpa persiapan sesi sama sekali.
      // Bila ternyata sesi guest, prepare decoy menutup vault master.
      final sessionTeardownConfirmed =
          await MasterSessionBootstrap.prepareSession(
        ref,
        isDecoy: authState.isGuestActive,
        isDuress: false,
        reloadLocalRooms: true,
        triggerPurge: true,
      );
      if (!mounted) return;
      if (!sessionTeardownConfirmed) {
        // C6: teardown guest belum terkonfirmasi memblokir masuk;
        // kembali ke PIN untuk mengulang, bukan navigasi home.
        Navigator.pushReplacementNamed(
          context,
          AppRoutes.pin,
          arguments: false,
        );
        return;
      }
      ref.read(autoLockControllerProvider).markAppUnlocked(ref: ref);
      if (authState.needsUsername) {
        Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
      } else if (DeepLinkService.consumePendingPasswordRecovery()) {
        Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
      } else {
        final pendingRoutes = ref
            .read(autoLockControllerProvider)
            .consumePendingRoutes();
        Navigator.pushReplacementNamed(context, AppRoutes.home);
        if (pendingRoutes.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            for (final route in pendingRoutes) {
              handleNotificationRoute(route, bypassLockCheck: true);
            }
          });
        }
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
    final authState = ref.watch(authProvider);
    final isLocked = authState.isPinLocked;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _lockAndExit();
        }
      },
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
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        key: const ValueKey('guest_pin_gate_lock_exit_button'),
                        onPressed: _isSubmitting ? null : _lockAndExit,
                        icon: Icon(
                          SolarIconsOutline.lockKeyhole,
                          size: 18,
                          color: textSecondary,
                        ),
                        label: Text(
                          'Kunci Aplikasi',
                          style: TextStyle(color: textSecondary),
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.blue.withValues(
                          alpha: isDark ? 0.2 : 0.1,
                        ),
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
                        isLocked
                            ? 'Terlalu banyak percobaan salah. Terkunci ${authState.remainingLockMinutes} menit.'
                            : _statusMessage,
                        key: ValueKey(isLocked ? 'locked' : _statusMessage),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          fontSize: 13,
                          color: (isLocked || _hasError)
                              ? MekaarColors.sosCoral
                              : textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                Column(
                  children: [
                    IconButton(
                      tooltip: _obscurePin
                          ? 'Tampilkan PIN'
                          : 'Sembunyikan PIN',
                      icon: Icon(
                        _obscurePin
                            ? SolarIconsOutline.eyeClosed
                            : SolarIconsOutline.eye,
                        size: 22,
                        color: textSecondary,
                      ),
                      onPressed: _isSubmitting || isLocked
                          ? null
                          : () => setState(() => _obscurePin = !_obscurePin),
                    ),
                    const SizedBox(height: 8),
                    MekaarPinDotsIndicator(
                      pinLength: _pinLength,
                      enteredLength: _pin.length,
                      isValidating: _isSubmitting,
                      hasError: _hasError || isLocked,
                      obscurePin: _obscurePin,
                      pinText: _pin,
                      dotSize: 20.0,
                      dotSpacing: 10.0,
                      activeColor: AppColors.blue,
                      errorColor: MekaarColors.sosCoral,
                    ),
                  ],
                ),
                if (!isLocked)
                  MekaarPinKeypad(
                    onKeyTap: _handleKeyPress,
                    disabled: _isSubmitting,
                    buttonHeight: 68,
                  )
                else
                  const SizedBox(height: 220),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
