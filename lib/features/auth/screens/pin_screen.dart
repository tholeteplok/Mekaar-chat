import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/strings.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/pin_verifier_service.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_dots_indicator.dart';
import '../../../core/widgets/mekaar_pin_keypad.dart';
import '../../../core/widgets/mekaar_privacy_consent_bottom_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/sos_button.dart';
import '../../guardian/providers/guardian_provider.dart';
import '../../sos/providers/sos_provider.dart';
import '../../sos/utils/sos_quick_trigger.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/deep_link_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../../data/services/privacy_consent_service.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../../chat/providers/chat_draft_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';
import '../services/master_session_bootstrap.dart';
import '../../../main.dart';

class PinScreen extends ConsumerStatefulWidget {
  final bool isSetup;

  const PinScreen({super.key, this.isSetup = false});

  @override
  ConsumerState<PinScreen> createState() => _PinScreenState();
}

enum _SetupStage {
  masterCreate,
  masterConfirm,
  guestCreate,
  guestConfirm,
}

class _PinScreenState extends ConsumerState<PinScreen> {
  late bool _isSetupMode;
  String _pin = '';
  String _masterPin = '';
  String _guestPin = '';
  _SetupStage _setupStage = _SetupStage.masterCreate;
  String _statusMessage = '';
  bool _hasError = false;
  bool _isValidating = false;
  bool _obscurePin = true;
  AutoLockController? _autoLockController;

  static const int pinLength = 6;

  @override
  void initState() {
    super.initState();
    _autoLockController = ref.read(autoLockControllerProvider);
    _autoLockController?.markPinScreenActive(true);
    _isSetupMode = widget.isSetup;
    _statusMessage = _isSetupMode
        ? 'Buat PIN Utama 6 digit untuk mengamankan aplikasi.'
        : 'Masukkan PIN 6 digit Anda untuk masuk.';

    // Self-healing: verifikasi kelayakan setup PIN agar pengguna yang sudah
    // memiliki PIN tidak pernah terjebak di mode pembuatan PIN baru (2x input)
    if (_isSetupMode) {
      _verifySetupEligibility();
    } else {
      _checkLegacyPinHashNotice();
    }

    // Keamanan Mutlak: Pastikan seluruh sesi vault (slot 1, 2, 3) terkunci seketika saat layar PIN aktif
    // dan seluruh residu draf pesan di RAM dibersihkan (anti-forensik)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _autoLockController?.markPinScreenActive(true);
        ref.read(unlockedVaultSlotsProvider.notifier).state = {};
        ref.read(privateVaultUnlockedProvider.notifier).state = false;
        ref.read(chatDraftsProvider.notifier).clearMemoryDrafts();
      }
    });
  }

  @override
  void dispose() {
    _autoLockController?.markPinScreenActive(false);
    super.dispose();
  }

  Future<void> _checkLegacyPinHashNotice() async {
    try {
      final isLegacy =
          await ref.read(authRepositoryProvider).hasLegacyUnsaltedPinHash();
      if (isLegacy && mounted) {
        setState(() {
          _statusMessage =
              'Format PIN lama sudah tidak didukung. Gunakan "Lupa PIN?" untuk membuat PIN baru dengan verifikasi akun.';
        });
      }
    } catch (_) {}
  }

  Future<void> _verifySetupEligibility() async {
    try {
      final authState = ref.read(authProvider);
      bool hasPin = authState.isPinSet;
      if (!hasPin) {
        hasPin = await ref.read(authRepositoryProvider).isPINSet();
      }
      if (hasPin && mounted) {
        setState(() {
          _isSetupMode = false;
          _setupStage = _SetupStage.masterCreate;
          _pin = '';
          _masterPin = '';
          _guestPin = '';
          _statusMessage = 'Masukkan PIN 6 digit Anda untuk masuk.';
        });
      }
    } catch (_) {}
  }

  void _handleKeyPress(String key) {
    if (_isValidating || ref.read(authProvider).isPinLocked) return;
    if (_pin.length >= pinLength && key != '⌫') return;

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

    if (_pin.length == pinLength) {
      _processPin();
    }
  }

  Future<void> _processPin() async {
    final notifier = ref.read(authProvider.notifier);

    if (_isSetupMode) {
      // Defensive guard: jika akun sebenarnya sudah memiliki PIN, tolak penimpaan PIN tanpa otentikasi
      final hasPin = ref.read(authProvider).isPinSet ||
          await ref.read(authRepositoryProvider).isPINSet();
      if (!mounted) return;
      if (hasPin) {
        setState(() {
          _isSetupMode = false;
          _setupStage = _SetupStage.masterCreate;
          _pin = '';
          _masterPin = '';
          _guestPin = '';
          _statusMessage = 'Masukkan PIN 6 digit Anda untuk masuk.';
        });
        return;
      }

      switch (_setupStage) {
        case _SetupStage.masterCreate:
          final policyErr = PinPolicyValidator.validateForRegistration(_pin);
          if (policyErr != null) {
            HapticService.trigger(MekaarHapticIntent.destructive);
            setState(() {
              _pin = '';
              _hasError = true;
              _statusMessage = policyErr;
            });
            return;
          }
          HapticService.trigger(MekaarHapticIntent.selection);
          setState(() {
            _masterPin = _pin;
            _pin = '';
            _setupStage = _SetupStage.masterConfirm;
            _statusMessage = 'Masukkan PIN Utama sekali lagi untuk konfirmasi.';
          });
          return;

        case _SetupStage.masterConfirm:
          if (_pin != _masterPin) {
            HapticService.trigger(MekaarHapticIntent.destructive);
            setState(() {
              _pin = '';
              _masterPin = '';
              _hasError = true;
              _setupStage = _SetupStage.masterCreate;
              _statusMessage = 'PIN Utama tidak cocok. Mulai dari awal.';
            });
            return;
          }
          HapticService.trigger(MekaarHapticIntent.selection);
          setState(() {
            _pin = '';
            _setupStage = _SetupStage.guestCreate;
            _statusMessage =
                'Buat PIN kedua (6 digit) untuk digunakan saat membuka aplikasi di depan orang lain.';
          });
          return;

        case _SetupStage.guestCreate:
          final policyErr = PinPolicyValidator.validateForRegistration(
            _pin,
            otherSessionPin: _masterPin,
          );
          if (policyErr != null) {
            HapticService.trigger(MekaarHapticIntent.destructive);
            setState(() {
              _pin = '';
              _hasError = true;
              _statusMessage = policyErr;
            });
            return;
          }
          HapticService.trigger(MekaarHapticIntent.selection);
          setState(() {
            _guestPin = _pin;
            _pin = '';
            _setupStage = _SetupStage.guestConfirm;
            _statusMessage = 'Masukkan PIN kedua sekali lagi untuk konfirmasi.';
          });
          return;

        case _SetupStage.guestConfirm:
          if (_pin != _guestPin) {
            HapticService.trigger(MekaarHapticIntent.destructive);
            setState(() {
              _pin = '';
              _guestPin = '';
              _hasError = true;
              _setupStage = _SetupStage.guestCreate;
              _statusMessage = 'PIN kedua tidak cocok. Masukkan ulang PIN kedua.';
            });
            return;
          }

          // Informed consent check: jika belum pernah menyetujui kontrak privasi
          final hasConsented =
              await PrivacyConsentService.instance.hasConsented();
          if (!hasConsented && mounted) {
            final consented =
                await MekaarPrivacyConsentBottomSheet.show(context: context);
            if (!consented || !mounted) {
              setState(() {
                _isValidating = false;
                _pin = '';
                _guestPin = '';
                _setupStage = _SetupStage.guestCreate;
                _statusMessage =
                    'Persetujuan privasi diperlukan untuk membuat PIN.';
              });
              return;
            }
          }

          setState(() {
            _isValidating = true;
            _hasError = false;
            _statusMessage = 'Menyiapkan PIN keamanan...';
          });
          try {
            await notifier.setupDualPIN(
              masterPin: _masterPin,
              guestPin: _guestPin,
            );
          } catch (_) {
            // Error handled via authProvider state below
          }
          if (mounted) {
            final authState = ref.read(authProvider);
            if (authState.error != null) {
              HapticService.trigger(MekaarHapticIntent.destructive);
              setState(() {
                _isValidating = false;
                _pin = '';
                _hasError = true;
                _statusMessage = authState.error!;
              });
            } else {
              if (authState.e2eeNeedsRestore) {
                await _showE2eeRestoreDialog();
              }
              if (!mounted) return;
              HapticService.trigger(MekaarHapticIntent.success);
              final autoLock = ref.read(autoLockControllerProvider);
              autoLock.markAppUnlocked();
              final pendingRoutes = autoLock.consumePendingRoutes(
                isMasterAuth: true,
              );
              final hasPendingRecovery =
                  DeepLinkService.consumePendingPasswordRecovery();

              if (hasPendingRecovery) {
                Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
              } else if (authState.needsUsername) {
                Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
              } else {
                Navigator.pushReplacementNamed(context, AppRoutes.home);
                if (pendingRoutes.isNotEmpty) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    for (final route in pendingRoutes) {
                      handleNotificationRoute(route, bypassLockCheck: true);
                    }
                  });
                }
              }
            }
          }
          return;
      }
    } else {
      // PIN validation
      setState(() {
        _isValidating = true;
        _hasError = false;
        _statusMessage = 'Memverifikasi PIN...';
      });

      final stopwatch = Stopwatch()..start();
      final isSosEnabled = ref.read(sosFeatureEnabledProvider);
      final isValid =
          await notifier.validatePIN(_pin, allowDuress: isSosEnabled);
      if (isValid) {
        if (mounted) {
          final authState = ref.read(authProvider);
          final isDecoy = authState.isDecoyActive;
          final isDuress = authState.isDuressActive;

          // Eksekusi paralel I/O lokal (mode DB, draf, rooms cache, preload & buka Vault, dan init vault key)
          await Future.wait([
            MasterSessionBootstrap.prepareSession(
              ref,
              isDecoy: isDecoy,
              isDuress: isDuress,
              reloadLocalRooms: true,
              triggerPurge: !isDuress,
            ),

            // Inisialisasi kunci brankas 3-jalur (Argon2id v2 sesuai ruang Master/Guest/Duress)
            () async {
              try {
                final vaultSpace = authState.vaultSpace;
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
            }(),
          ]);

          if (authState.e2eeNeedsRestore && !isDuress) {
            await _showE2eeRestoreDialog();
          }

          if (!mounted) return;

          // HANYA Duress PIN yang memicu Silent SOS (Guest/Decoy PIN TIDAK memicu SOS)
          if (isDuress) {
            ref
                .read(sosProvider.notifier)
                .activateSOS(gps: true, mic: false, video: false);
          }

          // Anti-Timing Attack Floor: Samarkan perbedaan waktu eksekusi
          // antara Master, Decoy, dan Duress PIN (kontrol keamanan, tidak bergantung reduceMotion)
          final elapsed = stopwatch.elapsedMilliseconds;
          if (elapsed < 450) {
            await Future.delayed(Duration(milliseconds: 450 - elapsed));
          }

          if (!mounted) return;
          HapticService.trigger(MekaarHapticIntent.success);

          final autoLock = ref.read(autoLockControllerProvider);
          autoLock.markAppUnlocked();
          final isMasterAuth = !isDuress && !isDecoy;
          final pendingRoutes = autoLock.consumePendingRoutes(
            isMasterAuth: !isDuress,
          );
          final hasPendingRecovery =
              DeepLinkService.consumePendingPasswordRecovery();

          if (hasPendingRecovery && isMasterAuth) {
            Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
          } else if (authState.needsUsername) {
            Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
          } else {
            Navigator.pushReplacementNamed(context, AppRoutes.home);
            if (pendingRoutes.isNotEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                for (final route in pendingRoutes) {
                  handleNotificationRoute(route, bypassLockCheck: true);
                }
              });
            }
          }
        }
      } else {
        if (mounted) {
          final elapsed = stopwatch.elapsedMilliseconds;
          if (elapsed < 450) {
            await Future.delayed(Duration(milliseconds: 450 - elapsed));
          }

          if (!mounted) return;
          HapticService.trigger(MekaarHapticIntent.destructive);
          final state = ref.read(authProvider);
          setState(() {
            _isValidating = false;
            _pin = '';
            _hasError = true;
            if (state.isPinLocked) {
              _statusMessage = 'Aplikasi terkunci. Coba lagi dalam 30 menit.';
            } else {
              _statusMessage =
                  'PIN salah. ${5 - state.pinAttempts} percobaan tersisa.';
            }
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final isLocked = authState.isPinLocked;
    final animationsDisabled = MediaQuery.disableAnimationsOf(context);
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: (constraints.maxHeight - 24).clamp(0.0, double.infinity),
              ),
              child: IntrinsicHeight(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
              // ── Section Atas: Emblem Shield & Judul ──
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  const SizedBox(height: 8),
                  // Emblem Keamanan Shield Keyhole dengan Soft Glow
                  Center(
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.blue.withValues(alpha: isDark ? 0.14 : 0.10),
                        border: Border.all(
                          color: AppColors.blue.withValues(alpha: isDark ? 0.35 : 0.25),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.blue.withValues(alpha: isDark ? 0.28 : 0.15),
                            blurRadius: 22,
                            spreadRadius: 2,
                          ),
                        ],
                      ),
                      child: const Center(
                        child: Icon(
                          SolarIconsOutline.keyMinimalisticSquare,
                          color: AppColors.blue,
                          size: 34,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Center(
                    child: Text(
                      _isSetupMode
                          ? switch (_setupStage) {
                              _SetupStage.masterCreate => 'Buat PIN Utama',
                              _SetupStage.masterConfirm =>
                                'Konfirmasi PIN Utama',
                              _SetupStage.guestCreate => 'Buat PIN Kedua',
                              _SetupStage.guestConfirm =>
                                'Konfirmasi PIN Kedua',
                            }
                          : MekaarCopy.unlockPinScreenTitle,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: textPrimary,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Center(
                    child: Semantics(
                      liveRegion: isLocked || _hasError,
                      child: AnimatedSwitcher(
                        duration: animationsDisabled
                            ? Duration.zero
                            : MekaarMotion.fast,
                        child: Text(
                          isLocked
                              ? 'Terlalu banyak percobaan salah. Terkunci ${authState.remainingLockMinutes} menit.'
                              : _statusMessage,
                          key: ValueKey(_statusMessage),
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
                    ),
                  ),
                ],
              ),

              // ── Section PIN Dots & Eye Toggle (100% Center Horizontal) ──
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Tombol Toggle Mata di atas input PIN
                    IconButton(
                      constraints: const BoxConstraints(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      icon: Icon(
                        _obscurePin
                            ? SolarIconsOutline.eyeClosed
                            : SolarIconsOutline.eye,
                        size: 22,
                        color: textSecondary,
                      ),
                      tooltip: _obscurePin
                          ? 'Tampilkan angka PIN'
                          : 'Sembunyikan angka PIN',
                      onPressed: _isValidating
                          ? null
                          : () {
                              setState(() => _obscurePin = !_obscurePin);
                            },
                    ),
                    const SizedBox(height: 8),
                    // 6 Bulatan PIN (MekaarPinDotsIndicator)
                    MekaarPinDotsIndicator(
                      pinLength: pinLength,
                      enteredLength: _pin.length,
                      isValidating: _isValidating,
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
              ),

              // ── Section Keypad (Ergonomic Circular Buttons 74px) ──
              if (!isLocked) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: MekaarPinKeypad(
                    onKeyTap: _handleKeyPress,
                    disabled: _isValidating,
                    buttonHeight: 68,
                    bottomLeftLabel: _isSetupMode ? null : 'Lupa\nPIN?',
                    bottomLeftSemanticLabel: 'Lupa PIN?',
                    onBottomLeftTap: _isSetupMode ? null : _showForgotPinDialog,
                  ),
                ),
              ] else ...[
                const SizedBox(height: 280),
              ],

              // ── Section Bottom: SOS Bar (100% Center Horizontal) ──
              Consumer(
                builder: (context, ref, _) {
                  if (_isSetupMode) {
                    return const SizedBox.shrink();
                  }
                  final auth = ref.watch(authProvider);
                  final isSosEnabled = ref.watch(sosFeatureEnabledProvider);
                  final myGuardians = ref.watch(guardianProvider);
                  final showSosFab = shouldShowSosFab(
                    isSosEnabled: isSosEnabled,
                    guardians: myGuardians,
                    isDecoy: false,
                    isDuress: auth.isDuressActive,
                  );
                  if (!showSosFab) {
                    return const SizedBox.shrink();
                  }
                  final isDuress = auth.lastUnlockWasDuress;
                  final isSosActive =
                      ref.watch(sosProvider).status == SOSStatus.active &&
                      !isDuress;
                  return Center(
                    child: MergeSemantics(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          SOSButton(
                            key: const ValueKey('pin_sos_fab'),
                            onPressed: () => triggerSosFromQuickButton(
                              context: context,
                              ref: ref,
                              isMounted: () => mounted,
                              isPinScreen: true,
                            ),
                            isActive: isSosActive,
                            size: 54,
                          ),
                          const SizedBox(width: 14),
                          Flexible(
                            child: Text(
                              isSosActive
                                  ? 'Sesi darurat SOS sedang aktif'
                                  : MekaarCopy.discreetEmergencyAction,
                              style: TextStyle(
                                color: isSosActive
                                    ? MekaarColors.sosRed
                                    : MekaarColors.sosCoral,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.1,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    ),
  ),
      ),
    );
  }

  Future<void> _showForgotPinDialog() async {
    final authState = ref.read(authProvider);
    final user = authState.user;
    final provider = user?.appMetadata['provider'] as String? ?? 'email';
    final isGoogleUser = provider == 'google';
    final isEmailPasswordUser = !isGoogleUser;

    final passwordController = TextEditingController();
    bool isLoading = false;
    String? errorMessage;

    final shouldReset = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: MekaarColors.surfaceOf(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(MekaarRadius.lg)),
          title: const Row(
            children: [
              Icon(SolarIconsOutline.lockUnlocked, color: MekaarColors.sosRed),
              SizedBox(width: 8),
              Text('Reset PIN & Keamanan',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isGoogleUser
                    ? 'Apakah Anda ingin mereset PIN? Karena Anda masuk dengan Google, Anda akan diminta untuk melakukan login Google kembali untuk mengonfirmasi identitas Anda.\n\n'
                      '⚠️ Kunci E2EE lama akan diganti dengan kunci baru yang terbungkus (wrapped) dengan PIN baru Anda. Pesan lama yang terenkripsi akan dibersihkan.'
                    : 'Apakah Anda ingin mereset PIN? Anda dapat membuat PIN baru setelah verifikasi password akun.\n\n'
                      '⚠️ Kunci E2EE lama akan diganti dengan kunci baru yang terbungkus (wrapped) dengan PIN baru Anda. Pesan lama yang terenkripsi akan dibersihkan.',
                style: const TextStyle(fontSize: 13),
              ),
              if (isEmailPasswordUser) ...[
                const SizedBox(height: 16),
                TextField(
                  controller: passwordController,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: 'Konfirmasi Password Akun',
                    errorText: errorMessage,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: isLoading ? null : () => Navigator.pop(ctx, false),
              child: const Text('Batal'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: MekaarColors.sosRed,
              ),
              onPressed: isLoading
                  ? null
                  : () async {
                      final pwd = passwordController.text.trim();
                      if (isEmailPasswordUser && pwd.isEmpty) {
                        setDialogState(() => errorMessage = 'Masukkan password akun');
                        return;
                      }

                      setDialogState(() {
                        isLoading = true;
                        errorMessage = null;
                      });

                      final success = await ref
                          .read(authProvider.notifier)
                          .resetPinWithVerification(
                            password: isEmailPasswordUser ? pwd : null,
                            isGoogleUser: isGoogleUser,
                          );

                      setDialogState(() => isLoading = false);

                      if (success && ctx.mounted) {
                        Navigator.pop(ctx, true);
                      } else {
                        final err = ref.read(authProvider).error;
                        setDialogState(() => errorMessage = err ?? 'Verifikasi gagal');
                      }
                    },
              child: isLoading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Text('Reset PIN & Buat Baru'),
            ),
          ],
        ),
      ),
    );

    passwordController.dispose();

    if (shouldReset == true && mounted) {
      setState(() {
        _isSetupMode = true;
        _pin = '';
        _masterPin = '';
        _guestPin = '';
        _setupStage = _SetupStage.masterCreate;
        _hasError = false;
        _statusMessage = 'Buat PIN Utama 6 digit untuk mengamankan aplikasi.';
      });
      MekaarSnackbar.success(
        context,
        'PIN lama berhasil direset. Silakan buat PIN 6 digit baru.',
      );
    }
  }

  /// Dialog yang muncul setelah PIN valid tapi E2EE perlu restore.
  /// Menawarkan: input PIN lama untuk restore, atau reset E2EE secara sadar.
  Future<void> _showE2eeRestoreDialog() async {
    final pinController = TextEditingController();
    bool isLoading = false;

    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: MekaarColors.surfaceOf(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(MekaarRadius.lg)),
          title: const Row(
            children: [
              Icon(SolarIconsOutline.shieldKeyhole, color: MekaarColors.warnAmber),
              SizedBox(width: 8),
              Expanded(
                child: Text('Pemulihan Kunci E2EE',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Perangkat ini belum memiliki kunci enkripsi. '
                'Masukkan PIN lama Anda untuk memulihkan riwayat chat, '
                'atau reset untuk memulai dengan kunci baru.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: pinController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.number,
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: 'PIN Lama (6 digit)',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  counterText: '',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: isLoading
                  ? null
                  : () async {
                      // PM-05: Reset E2EE destruktif memerlukan konfirmasi ketik eksplisit
                      final confirmReset =
                          await MekaarDialog.showTypedConfirmation(
                        context: ctx,
                        title: 'Reset Kunci E2EE?',
                        message:
                            'Riwayat obrolan lama yang terenkripsi TIDAK akan '
                            'bisa dibaca lagi selamanya. Backup kunci lama juga '
                            'akan dihapus dan hanya pesan baru yang terenkripsi '
                            'dengan kunci baru.\n\n'
                            'Tindakan ini tidak dapat dibatalkan.',
                        requiredPhrase: 'RESET ENKRIPSI',
                        confirmLabel: 'Reset E2EE',
                        isDestructive: true,
                      );
                      if (confirmReset && ctx.mounted) {
                        Navigator.pop(ctx, 'reset');
                      }
                    },
              child: const Text('Reset E2EE',
                  style: TextStyle(color: MekaarColors.sosRed)),
            ),
            FilledButton(
              onPressed: isLoading
                  ? null
                  : () async {
                      final oldPin = pinController.text.trim();
                      if (oldPin.length != 6) return;

                      setDialogState(() => isLoading = true);
                      final success =
                          await E2eeService.instance.tryRestoreWithPin(oldPin);
                      setDialogState(() => isLoading = false);

                      if (success) {
                        // Backup ulang dengan PIN baru yang aktif (_pin)
                        try {
                          await E2eeService.instance.backupWithPin(_pin);
                        } catch (_) {}
                        if (ctx.mounted) Navigator.pop(ctx, 'restored');
                      } else {
                        if (ctx.mounted) {
                          MekaarSnackbar.error(
                            ctx,
                            'PIN lama salah. Coba lagi.',
                          );
                        }
                      }
                    },
              child: isLoading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Pulihkan'),
            ),
          ],
        ),
      ),
    );

    pinController.dispose();

    if (result == 'reset' && mounted) {
      try {
        await E2eeService.instance.forceResetIdentity();
        if (mounted) {
          ref.read(authProvider.notifier).setE2eeNeedsRestore(false);
        }
      } catch (e) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Gagal mereset kunci enkripsi. Periksa koneksi Anda lalu coba lagi.',
          );
        }
      }
    } else if (result == 'restored' && mounted) {
      ref.read(authProvider.notifier).setE2eeNeedsRestore(false);
    }
  }
}
