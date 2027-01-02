import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/motion.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_wordmark.dart';
import '../../../data/services/deep_link_service.dart';
import '../../chat/providers/call_state_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../../sos/providers/sos_provider.dart';
import '../../sos/utils/sos_teardown_coordinator.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';
import '../providers/password_change_alert_listener.dart';
import '../services/master_session_bootstrap.dart';
import 'new_device_onboarding_screen.dart';

/// Hasil resolusi bypass PIN-mati splash (C25).
enum PinBypassSession { master, guest, blockedUnknown }

class SplashScreen extends ConsumerStatefulWidget {
  const SplashScreen({super.key});

  /// Guest persisten (state auth ATAU mode unlock tersimpan) selalu
  /// menang: bypass tidak boleh mengevaluasi/menulis keputusan
  /// clean-slate (teracuni `notNeeded`) dan tidak boleh membuka vault
  /// master. Mode persisten tak terbaca = fail-closed ke layar PIN.
  static PinBypassSession resolvePinBypassSession({
    required bool authGuestActive,
    required String? persistentUnlockMode,
  }) {
    if (authGuestActive || persistentUnlockMode == 'decoy') {
      return PinBypassSession.guest;
    }
    if (persistentUnlockMode == 'master') return PinBypassSession.master;
    return PinBypassSession.blockedUnknown;
  }

  /// PM-03 / T-P2-9: Blokir akses jika profil efektif menyatakan 2FA aktif
  /// namun secret tidak tersedia (misal fallback cache saat timeout) dan sesi
  /// belum terverifikasi 2FA.
  static bool shouldBlockForMissing2faSecret({
    required bool twoFaEnabled,
    required String? twoFaSecret,
    required bool is2faVerified,
  }) {
    if (!twoFaEnabled) return false;
    final hasSecret = twoFaSecret != null && twoFaSecret.trim().isNotEmpty;
    if (hasSecret) return false;
    return !is2faVerified;
  }

  @override
  ConsumerState<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends ConsumerState<SplashScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _fadeController;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _fadeController = AnimationController(
      duration: MekaarMotion.playful,
      vsync: this,
    );
    _fadeAnimation = CurvedAnimation(
      parent: _fadeController,
      curve: Curves.easeIn,
    );
    _fadeController.forward();

    _navigateToNext();
  }

  Future<void> _navigateToNext() async {
    // 1. Paralelisasi Presentasi Visual (500ms) dengan Inisialisasi Auth & PinLock
    final minPresentation = Future.delayed(const Duration(milliseconds: 500));
    final authNotifier = ref.read(authProvider.notifier);
    final pinLockNotifier = ref.read(pinLockEnabledProvider.notifier);
    final autoLockNotifier = ref.read(autoLockTimeoutProvider.notifier);

    // Tunggu inisialisasi lokal + batas waktu presentasi visual selesai secara paralel
    await Future.wait([
      minPresentation,
      authNotifier.initializationComplete.timeout(
        const Duration(milliseconds: 2500),
        onTimeout: () {},
      ),
      pinLockNotifier.initialized,
      autoLockNotifier.initialized,
    ]);

    if (!mounted) return;

    final authState = ref.read(authProvider);

    // PM-04 / T-P2-6: Evaluasi gerbang mode sebelum mengonsumsi recovery cold-start
    if (DeepLinkService.hasPendingPasswordRecovery) {
      if (!mounted) return;
      final isCallActive = ref.read(activeCallOverlayProvider).hasActiveSession;
      final isVaultLocked =
          authState.user != null &&
          authState.isPinSet &&
          ref.read(pinLockEnabledProvider);

      final decision = DeepLinkService.evaluateRecoveryNavigation(
        isDuress: false,
        isVaultLocked: isVaultLocked,
        isCallActive: isCallActive,
        isNavigatorReady: true,
        alreadyOnNewPassword: false,
      );

      switch (decision) {
        case RecoveryGateDecision.navigateNow:
          if (DeepLinkService.consumePendingPasswordRecovery()) {
            Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
            return;
          }
        case RecoveryGateDecision.rejectSilent:
          DeepLinkService.consumePendingPasswordRecovery();
        case RecoveryGateDecision.queuePending:
          break;
      }
    }

    if (authState.user != null) {
      // 2. Pengecekan Active SOS
      final sosRepo = ref.read(sosRepositoryProvider);
      final authRepo = ref.read(authRepositoryProvider);

      final activeSos = await sosRepo.getActiveSOS().timeout(
        const Duration(milliseconds: 600),
        onTimeout: () => null,
      );

      if (!mounted) return;

      // 0. Active SOS Lockdown Check (Bypass normal navigation straight to SOSActiveScreen)
      if (activeSos != null) {
        Navigator.pushReplacementNamed(context, AppRoutes.sosActive);
        return;
      }

      // PM-03: Pastikan pemeriksaan suspensi & 2FA memakai profil segar dari
      // server jika online (karena cache lokal sengaja melucuti two_fa_secret).
      // T-7: allowCacheFallback: false menjamin freshProfile benar-benar segar dari server.
      final freshProfile = await authRepo
          .getProfile(allowCacheFallback: false)
          .timeout(const Duration(milliseconds: 2500), onTimeout: () => null);
      if (!mounted) return;
      if (freshProfile != null) {
        authNotifier.setProfileSilently(freshProfile);
        await ref
            .read(passwordChangeAlertListenerProvider)
            .checkPersistedSecurityEventOnStartup(
              userId: freshProfile.id,
              remoteEvent: freshProfile.lastSecurityEvent,
            );
      }
      if (!mounted) return;
      final effectiveProfile = freshProfile ?? authState.profile;

      // 1. Suspension Lockout Check (dengan SOS immunity guard)
      if (effectiveProfile?.isSuspended == true && activeSos == null) {
        Navigator.pushReplacementNamed(
          context,
          AppRoutes.accountSuspended,
          arguments: {
            'reason': effectiveProfile?.suspensionReason,
            'suspendedAt': effectiveProfile?.suspendedAt?.toIso8601String(),
            'userId': authState.user?.id ?? effectiveProfile?.id,
            'email': authState.user?.email ?? effectiveProfile?.email,
            'isGoogleOnly': authNotifier.isGoogleOnlyAccount,
            'serverHasPin': effectiveProfile?.hasPin,
            'serverHasPinIsFresh': freshProfile != null,
          },
        );
        return;
      }

      // 2. 2FA Gatekeeping Check (fail-closed terhadap fallback cache tanpa secret)
      final twoFaEnabled = effectiveProfile?.twoFaEnabled ?? false;
      final twoFaSecret = effectiveProfile?.twoFaSecret;
      final is2faVerified = twoFaEnabled
          ? await authRepo.is2faVerified(userId: authState.user?.id)
          : false;
      if (!mounted) return;

      if (SplashScreen.shouldBlockForMissing2faSecret(
        twoFaEnabled: twoFaEnabled,
        twoFaSecret: twoFaSecret,
        is2faVerified: is2faVerified,
      )) {
        final exitingUserId = authState.user?.id ?? effectiveProfile?.id;
        try {
          await SosTeardownCoordinator.instance.teardownOnSessionExit(
            reason: 'splash_missing_2fa_secret',
            expectedUserId: exitingUserId,
          );
          await authRepo.signOut();
        } catch (_) {}
        if (!mounted) return;
        Navigator.pushReplacementNamed(context, AppRoutes.login);
        return;
      }

      if (twoFaEnabled &&
          twoFaSecret != null &&
          twoFaSecret.isNotEmpty &&
          !is2faVerified) {
        final verified = await Navigator.pushNamed(
          context,
          AppRoutes.twoFactor,
          arguments: twoFaSecret,
        );
        if (verified != true) return;
      }

      if (!mounted) return;
      final isPinLockEnabled = ref.read(pinLockEnabledProvider);

      // Defensive re-check ke repository (memeriksa Fast Cache SharedPreferences & profil lokal)
      // untuk mengantisipasi race-condition jika inisialisasi awal sempat terpotong timeout
      bool isPinSet = authState.isPinSet;
      if (!isPinSet) {
        isPinSet = await authRepo.isPINSet();
      }
      if (!mounted) return;

      if (isPinSet) {
        if (isPinLockEnabled) {
          // Go to validation screen (1x input)
          Navigator.pushReplacementNamed(
            context,
            AppRoutes.pin,
            arguments: false,
          );
          return;
        }
        // C25 / R10: Bypass PIN-mati wajib memeriksa guest persisten
        // SEBELUM evaluasi/keputusan clean-slate dan prepareSession.
        final updatedAuthState = ref.read(authProvider);
        final persistentMode = await authRepo.getUnlockModeOrNull();
        if (!mounted) return;
        final bypassSession = SplashScreen.resolvePinBypassSession(
          authGuestActive: updatedAuthState.isGuestActive,
          persistentUnlockMode: persistentMode,
        );
        if (bypassSession == PinBypassSession.blockedUnknown) {
          Navigator.pushReplacementNamed(
            context,
            AppRoutes.pin,
            arguments: false,
          );
          return;
        }
        if (bypassSession == PinBypassSession.guest) {
          authNotifier.applyPersistentUnlockMode(isGuest: true);
          // Guest: tanpa evaluasi/penulisan keputusan, vault master
          // tetap tertutup, engine v2 ditutup prepareSession decoy.
          final guestTeardownConfirmed =
              await MasterSessionBootstrap.prepareSession(
            ref,
            isDecoy: true,
            isDuress: false,
            reloadLocalRooms: true,
            triggerPurge: true,
          );
          if (!mounted) return;
          if (!guestTeardownConfirmed) {
            // C6: teardown guest belum terkonfirmasi tidak boleh
            // lanjut navigasi guest; kembali ke PIN agar percobaan
            // berikutnya mengulang teardown, bukan masuk home di
            // atas engine master yang belum terkonfirmasi tertutup.
            Navigator.pushReplacementNamed(
              context,
              AppRoutes.pin,
              arguments: false,
            );
            return;
          }
          final guestAutoLock = ref.read(autoLockControllerProvider);
          guestAutoLock.markAppUnlocked(ref: ref);
          final guestUid = updatedAuthState.user?.id;
          if (guestUid != null && guestUid.isNotEmpty) {
            unawaited(
              MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
                userId: guestUid,
                isGuestMode: true,
                hiddenRoomIds: ref.read(hiddenRoomIdsProvider),
                chatRepository: ref.read(chatRepositoryProvider),
                isStillUnlocked: () => !guestAutoLock.isLockScreenActive,
              ),
            );
          }
          if (updatedAuthState.needsUsername) {
            Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
          } else {
            Navigator.pushReplacementNamed(context, AppRoutes.home);
          }
          return;
        }
        authNotifier.applyPersistentUnlockMode(isGuest: false);
        var onboardingDecision = await shouldShowNewDeviceOnboarding(
          authState: updatedAuthState,
          fetchServerTimeStrict: authRepo.getServerTimeStrict,
        );
        while (isCleanSlateBlockedDecision(onboardingDecision) && mounted) {
          final retry = await showNewDeviceStorageErrorRetryDialog(context);
          if (!mounted || !retry) return;
          onboardingDecision = await shouldShowNewDeviceOnboarding(
            authState: updatedAuthState,
            fetchServerTimeStrict: authRepo.getServerTimeStrict,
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
        } else {
          final bypassUid = updatedAuthState.user?.id;
          if (bypassUid != null && bypassUid.isNotEmpty) {
            final durable = await ensureCleanSlateDecisionDurableBeforeHome(
              context,
              bypassUid,
            );
            if (!durable || !mounted) return;
          }
          // Bypass PIN lock screen if disabled in settings
          // AND E2EE doesn't need restore.
          // Pastikan seluruh sesi Master (kontak Vault, draft, cache room, & purge terjadwal) tetap aktif!
          final sessionTeardownConfirmed =
              await MasterSessionBootstrap.prepareSession(
            ref,
            isDecoy: false,
            isDuress: false,
            reloadLocalRooms: true,
            triggerPurge: true,
          );
          if (!mounted) return;
          if (!sessionTeardownConfirmed) {
            Navigator.pushReplacementNamed(
              context,
              AppRoutes.pin,
              arguments: false,
            );
            return;
          }
          final autoLock = ref.read(autoLockControllerProvider);
          autoLock.markAppUnlocked(ref: ref);
          final uid = updatedAuthState.user?.id;
          if (uid != null && uid.isNotEmpty) {
            unawaited(
              MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
                userId: uid,
                isGuestMode: false,
                hiddenRoomIds: ref.read(hiddenRoomIdsProvider),
                chatRepository: ref.read(chatRepositoryProvider),
                isStillUnlocked: () => !autoLock.isLockScreenActive,
              ),
            );
          }
          if (updatedAuthState.needsUsername) {
            Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
          } else {
            Navigator.pushReplacementNamed(context, AppRoutes.home);
          }
        }
      } else {
        // Must setup PIN first time (2x input: create & confirm)
        Navigator.pushReplacementNamed(context, AppRoutes.pin, arguments: true);
      }
    } else {
      Navigator.pushReplacementNamed(context, AppRoutes.onboarding);
    }
  }

  @override
  void dispose() {
    _fadeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MekaarScaffold(
      flat: true,
      body: Center(
        child: FadeTransition(
          opacity: _fadeAnimation,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // Logo aplikasi resmi Mekaar
              AnimatedAppear(
                duration: MekaarMotion.playful,
                offsetY: 24,
                child: Image.asset(
                  'assets/logo/app_icon.webp',
                  width: 110,
                  height: 110,
                  semanticLabel: 'Logo Mekaar',
                ),
              ),
              const SizedBox(height: 32),
              // Wordmark resmi Mekaar.
              FadeTransition(
                opacity: _fadeAnimation,
                child: const MekaarWordmark(),
              ),
              const SizedBox(height: 12),
              // Tagline: Express Yourself. Stay Protected.
              FadeTransition(
                opacity: _fadeAnimation,
                child: Text(
                  'Privasimu, pilihanmu',
                  style: TextStyle(
                    fontSize: 14,
                    color: MekaarColors.textSecondaryOf(context),
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
