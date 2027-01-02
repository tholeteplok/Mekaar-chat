import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/public_urls.dart';
import '../../../core/constants/strings.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/pin_verifier_service.dart';
import '../../../core/utils/public_url_launcher.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_dots_indicator.dart';
import '../../../core/widgets/mekaar_pin_keypad.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/sos_button.dart';
import '../../guardian/providers/guardian_provider.dart';
import '../../sos/providers/sos_provider.dart';
import '../../sos/utils/sos_quick_trigger.dart';
import '../../../data/services/deep_link_service.dart';
import '../../../data/services/privacy_consent_service.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../../chat/providers/chat_draft_provider.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../chat/providers/call_state_provider.dart';
import '../../../data/services/push_notification_service.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';
import '../services/fase3_migration_service.dart';
import '../services/master_session_bootstrap.dart';
import '../screens/new_device_onboarding_screen.dart';
import '../../../main.dart';

class PinScreen extends ConsumerStatefulWidget {
  final bool isSetup;

  const PinScreen({super.key, this.isSetup = false});

  @override
  ConsumerState<PinScreen> createState() => _PinScreenState();
}

enum _SetupStage { masterCreate, masterConfirm, guestCreate, guestConfirm }

class _PinScreenState extends ConsumerState<PinScreen> {
  late bool _isSetupMode;
  String _pin = '';
  String _masterPin = '';
  String _guestPin = '';
  _SetupStage _setupStage = _SetupStage.masterCreate;
  String _statusMessage = '';
  bool _hasError = false;
  bool _isValidating = false;
  bool _isConsentPromptOpen = false;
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
      final isLegacy = await ref
          .read(authRepositoryProvider)
          .hasLegacyUnsaltedPinHash();
      if (isLegacy && mounted) {
        setState(() {
          _statusMessage =
              'Format PIN lama sudah tidak didukung. Masuk ulang atau reset akun melalui perangkat terdaftar.';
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
      final hasPin =
          ref.read(authProvider).isPinSet ||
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
              _statusMessage =
                  'PIN kedua tidak cocok. Masukkan ulang PIN kedua.';
            });
            return;
          }

          final hasConsented = await PrivacyConsentService.instance
              .hasConsented();
          if (!hasConsented && mounted) {
            if (_isConsentPromptOpen) return;
            _isConsentPromptOpen = true;
            bool? confirmed;
            try {
              var popped = false;
              confirmed = await MekaarDialog.showConfirmation<bool>(
                context: context,
                title: 'Sebelum Menyimpan PIN',
                message:
                    'Kunci enkripsi dan PIN hanya tersimpan di perangkat ini. Mengganti perangkat, menghapus aplikasi, atau lupa PIN akan menghapus riwayat percakapan lama secara permanen.',
                actions: [
                  TextButton(
                    onPressed: () {
                      if (popped) return;
                      popped = true;
                      Navigator.pop(context, false);
                    },
                    child: const Text('Batal'),
                  ),
                  TextButton(
                    onPressed: () => MekaarPublicUrlLauncher.open(
                      context,
                      MekaarPublicUrls.privacyLimits(),
                    ),
                    child: const Text('Kebijakan Privasi'),
                  ),
                  FilledButton(
                    onPressed: () {
                      if (popped) return;
                      popped = true;
                      Navigator.pop(context, true);
                    },
                    child: const Text('Saya Paham'),
                  ),
                ],
              );
            } finally {
              _isConsentPromptOpen = false;
            }
            if (confirmed != true || !mounted) {
              setState(() {
                _isValidating = false;
                _pin = '';
                _guestPin = '';
                _setupStage = _SetupStage.guestCreate;
                _statusMessage =
                    'Konfirmasi privasi diperlukan sebelum menyimpan PIN.';
              });
              return;
            }
            try {
              await PrivacyConsentService.instance.recordConsent();
            } catch (_) {
              if (mounted) {
                MekaarSnackbar.error(
                  context,
                  'Gagal menyimpan persetujuan privasi di perangkat. Coba lagi.',
                );
                setState(() {
                  _isValidating = false;
                  _pin = '';
                  _guestPin = '';
                  _setupStage = _SetupStage.guestCreate;
                  _statusMessage =
                      'Gagal menyimpan persetujuan privasi di perangkat.';
                });
              }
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
              if (!mounted) return;
              // C25 / R10: Paritas vault Master pada jalur setup-PIN.
              // Kegagalan membuka vault TIDAK senyap dan tidak lanjut
              // ke home mengklaim vault terbuka: PIN sudah tersimpan,
              // pengguna masuk ulang dengan PIN Utama untuk mencoba lagi.
              final vaultOpened = await MasterSessionBootstrap
                  .openVaultForSession(
                    pin: _masterPin,
                    space: authState.vaultSpace,
                  );
              if (!mounted) return;
              if (!vaultOpened) {
                HapticService.trigger(MekaarHapticIntent.destructive);
                setState(() {
                  _isValidating = false;
                  _isSetupMode = false;
                  _setupStage = _SetupStage.masterCreate;
                  _pin = '';
                  _masterPin = '';
                  _guestPin = '';
                  _hasError = true;
                  _statusMessage =
                      'PIN tersimpan, tetapi brankas belum dapat dibuka di perangkat ini. Masuk dengan PIN Utama untuk mencoba lagi.';
                });
                return;
              }
              HapticService.trigger(MekaarHapticIntent.success);
              final autoLock = ref.read(autoLockControllerProvider);
              var onboardingDecision = await shouldShowNewDeviceOnboarding(
                authState: authState,
                fetchServerTimeStrict: ref
                    .read(authRepositoryProvider)
                    .getServerTimeStrict,
              );
              while (isCleanSlateBlockedDecision(onboardingDecision) &&
                  mounted) {
                final retry = await showNewDeviceStorageErrorRetryDialog(
                  context,
                );
                if (!mounted || !retry) {
                  setState(() => _isValidating = false);
                  return;
                }
                onboardingDecision = await shouldShowNewDeviceOnboarding(
                  authState: authState,
                  fetchServerTimeStrict: ref
                      .read(authRepositoryProvider)
                      .getServerTimeStrict,
                );
              }
              if (!mounted) return;
              final needsOnboarding =
                  onboardingDecision ==
                      NewDeviceOnboardingDecision.showOnboarding ||
                  onboardingDecision ==
                      NewDeviceOnboardingDecision.needsManualChoice;
              if (needsOnboarding) {
                Navigator.pushReplacementNamed(
                  context,
                  AppRoutes.newDeviceOnboarding,
                  arguments:
                      onboardingDecision ==
                      NewDeviceOnboardingDecision.needsManualChoice,
                );
              } else {
                if (authState.user != null && authState.user!.id.isNotEmpty) {
                  final durable =
                      await ensureCleanSlateDecisionDurableBeforeHome(
                        context,
                        authState.user!.id,
                  );
                  if (!durable || !mounted) {
                    setState(() => _isValidating = false);
                    return;
                  }
                }
                final sessionTeardownConfirmed =
                    await MasterSessionBootstrap.prepareSession(
                  ref,
                  isDecoy: false,
                  isDuress: false,
                  reloadLocalRooms: true,
                  triggerPurge: false,
                );
                if (!mounted) return;
                if (!sessionTeardownConfirmed) {
                  setState(() {
                    _isValidating = false;
                    _pin = '';
                    _hasError = true;
                    _statusMessage = 'Sesi belum dapat dibuka. Coba lagi.';
                  });
                  return;
                }
                autoLock.markAppUnlocked(ref: ref);
                if (authState.user != null && authState.user!.id.isNotEmpty) {
                  unawaited(
                    MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
                      userId: authState.user!.id,
                      isGuestMode: false,
                      hiddenRoomIds: ref.read(hiddenRoomIdsProvider),
                      chatRepository: ref.read(chatRepositoryProvider),
                      isStillUnlocked: () => !autoLock.isLockScreenActive,
                    ),
                  );
                }
                if (authState.needsUsername) {
                  Navigator.pushReplacementNamed(
                    context,
                    AppRoutes.setUsername,
                  );
                } else if (DeepLinkService.consumePendingPasswordRecovery()) {
                  Navigator.pushReplacementNamed(
                    context,
                    AppRoutes.newPassword,
                  );
                } else {
                  final pendingRoutes = autoLock.consumePendingRoutes();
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

      final wasDecoy = ref.read(authProvider).isDecoyActive;
      final stopwatch = Stopwatch()..start();
      final isValid = await notifier.validatePIN(_pin);
      if (isValid) {
        if (mounted) {
          final authState = ref.read(authProvider);
          final isDecoy = authState.isDecoyActive;

          if (wasDecoy != isDecoy) {
            await ActiveCallHangupCoordinator.instance
                .hangupActiveCallBeforeSignOut();
            // Teardown engine v2 saat switch master -> guest sudah
            // di-await terpusat di AuthNotifier.validatePIN sebelum
            // state decoy terlihat; layar ini tidak lagi menelan
            // timeout teardown-nya sendiri (desain ulang C6).
          }

          // C25 / R10: Evaluasi clean-slate SEBELUM MasterSessionBootstrap.prepareSession
          // agar tidak menerbitkan identitas latar pra-keputusan.
          // Inisialisasi kunci brankas 2-jalur (Argon2id v2 sesuai ruang
          // Master/Guest). Kegagalan tidak senyap: sesi lanjut dengan
          // slot vault tetap terkunci + pesan jujur (C25).
          final vaultOpened = await MasterSessionBootstrap.openVaultForSession(
            pin: _pin,
            space: authState.vaultSpace,
          );
          if (!mounted) return;
          if (!vaultOpened) {
            MekaarSnackbar.error(
              context,
              'Brankas belum dapat dibuka di perangkat ini. Kontak tersembunyi tetap terkunci.',
            );
          }

          // Anti-Timing Attack Floor: Samarkan perbedaan waktu eksekusi
          // antara Master dan Guest PIN (kontrol keamanan, tidak bergantung reduceMotion)
          final elapsed = stopwatch.elapsedMilliseconds;
          if (elapsed < 450) {
            await Future.delayed(Duration(milliseconds: 450 - elapsed));
          }

          if (!mounted) return;
          HapticService.trigger(MekaarHapticIntent.success);

          var onboardingDecision = await shouldShowNewDeviceOnboarding(
            authState: authState,
            fetchServerTimeStrict: ref
                .read(authRepositoryProvider)
                .getServerTimeStrict,
          );
          while (isCleanSlateBlockedDecision(onboardingDecision) && mounted) {
            final retry = await showNewDeviceStorageErrorRetryDialog(context);
            if (!mounted || !retry) {
              setState(() => _isValidating = false);
              return;
            }
            onboardingDecision = await shouldShowNewDeviceOnboarding(
              authState: authState,
              fetchServerTimeStrict: ref
                  .read(authRepositoryProvider)
                  .getServerTimeStrict,
            );
          }
          if (!mounted) return;
          final needsOnboarding =
              onboardingDecision ==
                  NewDeviceOnboardingDecision.showOnboarding ||
              onboardingDecision ==
                  NewDeviceOnboardingDecision.needsManualChoice;

          if (!needsOnboarding) {
            if (!isDecoy &&
                authState.user != null &&
                authState.user!.id.isNotEmpty) {
              final durable = await ensureCleanSlateDecisionDurableBeforeHome(
                context,
                authState.user!.id,
              );
              if (!durable || !mounted) {
                setState(() => _isValidating = false);
                return;
              }
            }
            final sessionTeardownConfirmed =
                await MasterSessionBootstrap.prepareSession(
              ref,
              isDecoy: isDecoy,
              isDuress: false,
              reloadLocalRooms: true,
              triggerPurge: true,
              vaultOpened: vaultOpened,
            );
            if (!mounted) return;
            if (!sessionTeardownConfirmed) {
              // C6: prepareSession false (teardown guest belum
              // terkonfirmasi) memblokir navigasi masuk; tetap di
              // PIN agar percobaan berikutnya mengulang teardown.
              HapticService.trigger(MekaarHapticIntent.destructive);
              setState(() {
                _isValidating = false;
                _pin = '';
                _hasError = true;
                _statusMessage = isDecoy
                    ? 'Sesi tamu belum dapat dibuka. Coba lagi.'
                    : 'Sesi belum dapat dibuka. Coba lagi.';
              });
              return;
            }
          }

          final autoLock = ref.read(autoLockControllerProvider);
          if (!needsOnboarding) {
            autoLock.markAppUnlocked(ref: ref);
            if (authState.user != null && authState.user!.id.isNotEmpty) {
              unawaited(
                MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
                  userId: authState.user!.id,
                  isGuestMode: isDecoy,
                  hiddenRoomIds: ref.read(hiddenRoomIdsProvider),
                  chatRepository: ref.read(chatRepositoryProvider),
                  isStillUnlocked: () => !autoLock.isLockScreenActive,
                ),
              );
            }
            unawaited(
              PushNotificationService.ingestNativeOpaqueEnvelopes().then((
                _,
              ) async {
                if (!mounted) return;
                final gate = ref.read(sessionVisibilityGateProvider);
                await PushNotificationService.drainOpaqueQueueForActiveSession(
                  gate: gate,
                  isStillUnlocked: () => !autoLock.isLockScreenActive,
                );
              }),
            );
          }
          // PIN unlocked; lanjutkan sinkronisasi antrean buram & migrasi Fase 3.

          final migration = await Fase3MigrationService.instance
              .runPostUnlockMigration(
            authRepo: ref.read(authRepositoryProvider),
            autoLockNotifier: ref.read(autoLockTimeoutProvider.notifier),
            isGuestSession: isDecoy,
            userId: authState.user?.id,
          );
          if (!mounted) return;

          if (migration.duressRemovedNotice) {
            MekaarSnackbar.info(
              context,
              'Slot kode darurat lama telah dihapus pada pembaruan ini.',
            );
          } else if (migration.autoLockClampedNotice) {
            MekaarSnackbar.info(
              context,
              'Kunci otomatis disesuaikan menjadi maksimal 30 menit.',
            );
          }

          if (migration.requiresSecondPinGate) {
            Navigator.pushReplacementNamed(
              context,
              AppRoutes.guestPinSetupGate,
            );
          } else if (needsOnboarding) {
            Navigator.pushReplacementNamed(
              context,
              AppRoutes.newDeviceOnboarding,
              arguments:
                  onboardingDecision ==
                  NewDeviceOnboardingDecision.needsManualChoice,
            );
          } else if (authState.needsUsername) {
            Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
          } else if (DeepLinkService.consumePendingPasswordRecovery()) {
            Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
          } else {
            final pendingRoutes = autoLock.consumePendingRoutes();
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
                minHeight: (constraints.maxHeight - 24).clamp(
                  0.0,
                  double.infinity,
                ),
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
                              color: AppColors.blue.withValues(
                                alpha: isDark ? 0.14 : 0.10,
                              ),
                        border: Border.all(
                                color: AppColors.blue.withValues(
                                  alpha: isDark ? 0.35 : 0.25,
                                ),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                                  color: AppColors.blue.withValues(
                                    alpha: isDark ? 0.28 : 0.15,
                                  ),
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
                                    _SetupStage.masterCreate =>
                                      'Buat PIN Utama',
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
                    bottomLeftLabel: null,
                    bottomLeftSemanticLabel: null,
                    onBottomLeftTap: null,
                  ),
                ),
              ] else ...[
                const SizedBox(height: 280),
              ],

              // ── Section Bottom: SOS Bar (ruang tetap 54dp agar keypad statis) ──
              SizedBox(
                height: 54,
                child: Consumer(
                  builder: (context, ref, _) {
                    if (_isSetupMode) {
                      return Center(
                        child: TextButton(
                                key: const ValueKey(
                                  'pin_setup_privacy_limits_link',
                                ),
                          onPressed: () => MekaarPublicUrlLauncher.open(
                            context,
                            MekaarPublicUrls.privacyLimits(),
                          ),
                          child: Text(
                            'Lupa PIN = identitas baru · Pelajari batas privasi',
                            style: TextStyle(
                              fontSize: 12,
                              color: textSecondary,
                              fontWeight: FontWeight.w500,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      );
                    }
                          final isSosEnabled = ref.watch(
                            sosFeatureEnabledProvider,
                          );
                    final myGuardians = ref.watch(guardianProvider);
                    final showSosFab = shouldShowSosFab(
                      isSosEnabled: isSosEnabled,
                      guardians: myGuardians,
                      isDecoy: false,
                      isDuress: false,
                    );
                    if (!showSosFab) {
                      return const SizedBox.shrink();
                    }
                    final isSosActive =
                        ref.watch(sosProvider).status == SOSStatus.active;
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
}
