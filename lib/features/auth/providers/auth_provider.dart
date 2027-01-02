import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../core/services/pin_verifier_service.dart';
import '../../../core/utils/validators.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../../data/services/opaque_notification_queue_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/push_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:device_info_plus/device_info_plus.dart';
import '../../../data/models/user_model.dart';
import '../../../data/repositories/auth_repository.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/supabase_service.dart';
import '../../chat/providers/call_state_provider.dart';
import '../../sos/utils/sos_teardown_coordinator.dart';
import '../services/new_device_clean_slate_service.dart';

// Dependency Providers
final supabaseServiceProvider = Provider<SupabaseService>(
  (ref) => SupabaseService(),
);
final authRepositoryProvider = Provider<AuthRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  return AuthRepository(supabaseService);
});

// State definition
enum AuthUnlockMode {
  master, // Master PIN (Akses Penuh)
  decoy, // Guest/Decoy PIN (Mode Bersih, Tanpa SOS)
}

class AuthState {
  final User? user;
  final Profile? profile;
  final bool isLoading;
  final String? error;
  final bool isPinSet;
  final int pinAttempts;
  final DateTime? pinLockedUntil;
  final AuthUnlockMode unlockMode;
  final bool newDeviceLogin;

  AuthState({
    this.user,
    this.profile,
    this.isLoading = false,
    this.error,
    this.isPinSet = false,
    this.pinAttempts = 0,
    this.pinLockedUntil,
    this.unlockMode = AuthUnlockMode.master,
    this.newDeviceLogin = false,
  });

  bool get isGuestActive => unlockMode == AuthUnlockMode.decoy;

  bool get isDecoyActive => isGuestActive;

  VaultSpace get vaultSpace =>
      isGuestActive ? VaultSpace.guest : VaultSpace.master;

  bool get needsUsername =>
      !isLoading && user != null && profile != null && !profile!.hasUsername;

  bool get isPinLocked {
    if (pinLockedUntil == null) return false;
    return pinLockedUntil!.isAfter(DateTime.now());
  }

  int get remainingLockMinutes {
    if (pinLockedUntil == null) return 0;
    final diff = pinLockedUntil!.difference(DateTime.now()).inMinutes;
    return diff > 0 ? diff : 0;
  }

  AuthState copyWith({
    User? user,
    Profile? profile,
    bool? isLoading,
    String? error,
    bool? isPinSet,
    int? pinAttempts,
    DateTime? pinLockedUntil,
    AuthUnlockMode? unlockMode,
    bool? newDeviceLogin,
  }) {
    final effectiveUnlockMode = unlockMode ?? this.unlockMode;

    return AuthState(
      user: user ?? this.user,
      profile: profile ?? this.profile,
      isLoading: isLoading ?? this.isLoading,
      error: error ?? this.error,
      isPinSet: isPinSet ?? this.isPinSet,
      pinAttempts: pinAttempts ?? this.pinAttempts,
      pinLockedUntil: pinLockedUntil ?? this.pinLockedUntil,
      unlockMode: effectiveUnlockMode,
      newDeviceLogin: newDeviceLogin ?? this.newDeviceLogin,
    );
  }
}

// State Notifier
class AuthNotifier extends StateNotifier<AuthState> {
  final AuthRepository _authRepository;
  StreamSubscription<dynamic>? _authSubscription;

  /// Completer yang menandai inisialisasi awal selesai.
  /// SplashScreen menunggu future ini secara deterministik
  /// alih-alih polling isLoading yang rawan race condition.
  final Completer<void> _initCompleter = Completer<void>();

  /// Future yang di-await oleh SplashScreen untuk menunggu
  /// _checkInitialAuth() selesai secara pasti.
  Future<void> get initializationComplete => _initCompleter.future;

  /// Seam pengujian untuk layanan Protokol v2 yang di-teardown pada
  /// transisi sesi; produksi selalu memakai instance bersama.
  @visibleForTesting
  ProtocolV2Service? protocolV2ServiceOverrideForTest;

  ProtocolV2Service get _protocolV2 =>
      protocolV2ServiceOverrideForTest ?? ProtocolV2Service.instance;

  AuthNotifier(this._authRepository) : super(AuthState(isLoading: true)) {
    if (SupabaseService.isInitialized) {
      _listenAuthChanges();
    }
    _checkInitialAuth();
  }

  /// Dengarkan perubahan auth state dari Supabase SDK.
  /// Menangani token refresh, sign-in, sign-out, dan user update
  /// agar Riverpod state selalu sinkron dengan kondisi autentikasi.
  void _listenAuthChanges() {
    _authSubscription = Supabase.instance.client.auth.onAuthStateChange.listen((
      data,
    ) {
      switch (data.event) {
        case AuthChangeEvent.signedIn:
        case AuthChangeEvent.tokenRefreshed:
        case AuthChangeEvent.userUpdated:
          final incomingUser = data.session?.user;
          if (incomingUser != null) {
            // Login/ganti akun: engine user lama dikarantina sinkron
            // sebelum state user baru terlihat/kirim pertama (C7),
            // walau teardown logout sebelumnya timeout/menggantung.
            _protocolV2.bindActiveSessionUser(incomingUser.id);
            final prevUid = state.user?.id;
            if (prevUid != null && prevUid != incomingUser.id) {
              unawaited(
                _authRepository.clearStaleLocalStateIfUserChanged(
                  incomingUser.id,
                ),
              );
            }
            state = state.copyWith(user: incomingUser);
            unawaited(_armCleanSlateIfLocalIdentityAbsent(incomingUser.id));
            // D-C3: Engine Protokol v2 hanya di-bootstrap sesudah layar PIN terbuka.
          }
        case AuthChangeEvent.signedOut:
          final exitingUserId = state.user?.id;
          OptInDiagnosticsService.instance.updateSessionGate(
            isAuthenticated: false,
            isPinUnlocked: false,
            isDecoy: false,
            isGuest: false,
          );
          unawaited(
            SosTeardownCoordinator.instance.teardownOnSessionExit(
              reason: 'auth_signed_out_event',
              expectedUserId: exitingUserId,
            ),
          );
          unawaited(
            _protocolV2
                .teardownAtomically(reason: ProtocolV2TeardownReason.logout)
                .catchError((Object e) {
                  debugPrint(
                    '[Auth] Teardown v2 signedOut belum terkonfirmasi, '
                    'handle terkarantina+retry latar: $e',
                  );
                }),
          );
          unawaited(PushNotificationService.syncSessionUnlockMode('master'));
          state = AuthState(isLoading: false);
        default:
          break;
      }
    });
  }

  Future<void> _checkInitialAuth() async {
    if (!SupabaseService.isInitialized) {
      state = state.copyWith(isLoading: false);
      if (!_initCompleter.isCompleted) _initCompleter.complete();
      return;
    }

    try {
      // 1. Baca sesi Supabase TERLEBIH DAHULU (sinkron, tanpa I/O disk).
      //    Ini mencegah race condition di mana SplashScreen membaca
      //    user == null karena I/O FlutterSecureStorage belum selesai.
      final session = Supabase.instance.client.auth.currentSession;
      if (session != null) {
        _protocolV2.bindActiveSessionUser(session.user.id);
        state = state.copyWith(user: session.user);
        await _authRepository.clearStaleLocalStateIfUserChanged(
          session.user.id,
          isExistingColdSession: true,
        );
      }

      // 2. Pastikan slot duress legacy dibersihkan sebelum membaca mode unlock,
      //    lalu baca seluruh data lokal secara paralel (<50ms).
      if (session != null) {
        await _authRepository.migrateAndDestroyDuressSlot(
          userId: session.user.id,
        );
        unawaited(
          DatabaseKeyService.instance.cleanupLegacyPinlessVaultStateForUser(
            session.user.id,
          ),
        );
        // D-C3: Tunda bootstrap Protokol v2 sampai sesi PIN dibuka (Master atau Guest).
      }

      final results = await Future.wait([
        _authRepository.getPinLockout(),
        _authRepository.getUnlockMode(),
        _authRepository.isPINSet(),
        if (session != null)
          _authRepository.getCachedProfile(session.user.id)
        else
          Future<Profile?>.value(null),
      ]);

      final lockout = results[0] as Map<String, dynamic>;
      final unlockModeStr = results[1] as String?;
      final isPinSet = results[2] as bool;
      final cachedProfile = results[3] as Profile?;

      final unlockMode = unlockModeStr == 'decoy'
          ? AuthUnlockMode.decoy
          : AuthUnlockMode.master;
      unawaited(
        PushNotificationService.syncSessionUnlockMode(
          unlockMode == AuthUnlockMode.decoy ? 'decoy' : 'master',
        ),
      );

      state = state.copyWith(
        user: session?.user ?? state.user,
        profile: cachedProfile,
        isPinSet: isPinSet,
        pinAttempts: lockout['attempts'] as int,
        pinLockedUntil: lockout['lockedUntil'] as DateTime?,
        unlockMode: unlockMode,
        isLoading: false,
      );

      // 3. Jika ada sesi, sinkronkan profil terbaru dari server secara asinkron (non-blocking)
      //    agar tidak menyandera transisi splash screen (Stale-While-Revalidate pattern).
      if (session != null) {
        unawaited(loadProfile());
      }
    } catch (e) {
      // Graceful offline handling: jika startup gagal (mis. network error),
      // tetap pertahankan user dari sesi lokal agar tidak false-redirect
      // ke onboarding padahal sesi Supabase masih tersimpan di disk.
      final session = Supabase.instance.client.auth.currentSession;
      final isPinSet = await _safeCheckPinSet();
      state = state.copyWith(
        isLoading: false,
        user: session?.user ?? state.user,
        isPinSet: isPinSet,
        error: e.toString(),
      );
    } finally {
      if (!_initCompleter.isCompleted) _initCompleter.complete();
    }
  }

  /// Pengecekan PIN aman yang tidak melempar exception.
  /// Digunakan sebagai fallback saat startup offline/gagal.
  Future<bool> _safeCheckPinSet() async {
    try {
      return await _authRepository.isPINSet();
    } catch (_) {
      return false;
    }
  }

  Future<void> loadProfile() async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      final profile = await _authRepository.getProfile();
      final isPinSet = await _authRepository.isPINSet();
      final lockout = await _authRepository.getPinLockout();

      state = state.copyWith(
        profile: profile,
        user: Supabase.instance.client.auth.currentUser,
        isPinSet: isPinSet,
        pinAttempts: lockout['attempts'] as int,
        pinLockedUntil: lockout['lockedUntil'] as DateTime?,
        isLoading: false,
      );
    } catch (e) {
      state = state.copyWith(isLoading: false, error: e.toString());
    }
  }

  /// Update the in-memory profile without triggering a full reload.
  void setProfileSilently(Profile profile) {
    state = state.copyWith(profile: profile);
  }

  Future<bool> login(String input, String password) async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      state = state.copyWith(isLoading: false, error: configError);
      return false;
    }

    state = state.copyWith(isLoading: true, error: null);
    try {
      final user = await _authRepository.signInWithUsernameOrEmail(
        input,
        password,
      );
      if (user != null) {
        await _armCleanSlateIfLocalIdentityAbsent(user.id);
        state = state.copyWith(user: user);
        await loadProfile();
        final isNewDevice = await _recordDeviceLogin();
        state = state.copyWith(newDeviceLogin: isNewDevice);
        return true;
      }
      state = state.copyWith(isLoading: false, error: 'Login gagal');
      return false;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  /// Kirim email reset password melalui Edge Function tanpa oracle email.
  Future<bool> sendPasswordReset(String input) async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      await _authRepository.sendPasswordResetEmail(input);
      state = state.copyWith(isLoading: false);
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  /// Verifikasi kode OTP pemulihan dan perbarui password pengguna di server.
  Future<bool> confirmPasswordReset({
    required String identifier,
    required String token,
    required String newPassword,
  }) async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      await _authRepository.resetPasswordWithOtp(
        identifier: identifier,
        token: token,
        newPassword: newPassword,
      );
      state = state.copyWith(isLoading: false);
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  Future<bool> signInWithGoogle() async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      state = state.copyWith(isLoading: false, error: configError);
      return false;
    }

    state = state.copyWith(isLoading: true, error: null);
    try {
      // C26: intent OAuth durabel SEBELUM autentikasi menutup jendela
      // kill sesudah akun Google baru tercipta.
      final intentOk = await NewDeviceCleanSlateService.instance
          .writeOAuthIntent();
      if (!intentOk) {
        state = state.copyWith(
          isLoading: false,
          error: 'Penyimpanan perangkat belum siap. Coba lagi.',
        );
        return false;
      }
      final user = await _authRepository.signInWithGoogle();
      if (user == null) {
        state = state.copyWith(isLoading: false);
        return false;
      }
      await _armCleanSlateIfLocalIdentityAbsent(user.id);
      state = state.copyWith(user: user);
      await loadProfile();
      // Adendum 5 / C26: hanya akun OAuth TERBUKTI fresh (tercipta sesudah
      // intent, tanpa kunci server) yang ditandai; lama/ambigu dibiarkan
      // ke onboarding/pilihan manual, tidak diam-diam notNeeded/bersih.
        final prof = state.profile;
      final proof = await NewDeviceCleanSlateService.instance
          .proveAccountFreshness(
            userId: user.id,
            email: user.email,
            accountCreatedAtUtc: DateTime.tryParse(user.createdAt)?.toUtc(),
            hasUsername: prof?.hasUsername ?? false,
            hasServerKeys:
                (prof?.e2eePublicKey?.isNotEmpty ?? false) ||
                (prof?.ed25519IdentityKey?.isNotEmpty ?? false),
            newDeviceLogin: false,
          );
      if (proof == CleanSlateAccountProof.provenFresh) {
        final durable = await NewDeviceCleanSlateService.instance.writeDecision(
              userId: user.id,
              decision: CleanSlateDecision.freshRegistration,
            );
        if (!durable) {
          state = state.copyWith(
            isLoading: false,
            error:
                'Status akun baru belum tersimpan di perangkat. Masuk lagi untuk melanjutkan.',
          );
          return false;
          }
        await NewDeviceCleanSlateService.instance.clearOAuthIntent();
        }
      final isNewDevice = await _recordDeviceLogin();
      state = state.copyWith(newDeviceLogin: isNewDevice);
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  /// Menahan inisialisasi identitas E2EE latar belakang segera setelah login
  /// bila kunci X25519 atau Ed25519 lokal terbukti tidak ada ATAU error baca
  /// (fail-closed, C27 / R10), sebelum layar PIN / onboarding sempat terbuka.
  Future<void> _armCleanSlateIfLocalIdentityAbsent(String userId) async {
    if (userId.isEmpty) return;
    try {
      final xState = await E2eeService.instance.checkLocalIdentityState(
        userId: userId,
      );
      final edState = await GroupE2eeService.instance
          .checkLocalEd25519IdentityState(userId: userId);
      if (xState == LocalIdentityStorageState.error ||
          edState == LocalIdentityStorageState.error ||
          xState == LocalIdentityStorageState.provenAbsent ||
          edState == LocalIdentityStorageState.provenAbsent) {
        NewDeviceCleanSlateService.instance.markOnboardingArmed(userId);
      }
    } catch (_) {
      NewDeviceCleanSlateService.instance.markOnboardingArmed(userId);
    }
  }

  Future<bool> setUsername(String newUsername) async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      await _authRepository.updateUsername(newUsername);
      await loadProfile();
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  /// Catat device login & kembalikan true jika device berbeda dari sebelumnya.
  Future<bool> _recordDeviceLogin() async {
    try {
      final deviceName = await _getDeviceName();
      return await _authRepository.recordLoginDevice(deviceName);
    } catch (_) {
      return false;
    }
  }

  Future<String> _getDeviceName() async {
    try {
      final deviceInfo = DeviceInfoPlugin();
      if (defaultTargetPlatform == TargetPlatform.android) {
        final info = await deviceInfo.androidInfo;
        return '${info.brand} ${info.model}';
      } else if (defaultTargetPlatform == TargetPlatform.iOS) {
        final info = await deviceInfo.iosInfo;
        return '${info.name} (${info.model})';
      } else if (defaultTargetPlatform == TargetPlatform.windows) {
        final info = await deviceInfo.windowsInfo;
        return info.computerName;
      } else if (defaultTargetPlatform == TargetPlatform.linux) {
        final info = await deviceInfo.linuxInfo;
        return info.name;
      } else if (defaultTargetPlatform == TargetPlatform.macOS) {
        final info = await deviceInfo.macOsInfo;
        return info.computerName;
      }
    } catch (_) {}
    return 'Perangkat tidak dikenal';
  }

  Future<bool> register(String email, String password, String username) async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      state = state.copyWith(isLoading: false, error: configError);
      return false;
    }

    state = state.copyWith(isLoading: true, error: null);
    try {
      // C26: intent durabel SEBELUM signUp; kill sesudah signUp tetap
      // terbukti fresh dari waktu terciptanya akun, bukan bersih/notNeeded.
      final intentOk = await NewDeviceCleanSlateService.instance
          .writeRegistrationIntent(email);
      if (!intentOk) {
        state = state.copyWith(
          isLoading: false,
          error: 'Penyimpanan perangkat belum siap. Coba lagi.',
        );
        return false;
      }
      final user = await _authRepository.signUpWithEmail(
        email,
        password,
        username,
      );
      if (user != null) {
        final durable = await NewDeviceCleanSlateService.instance.writeDecision(
          userId: user.id,
          decision: CleanSlateDecision.freshRegistration,
        );
        if (!durable) {
          state = state.copyWith(
            isLoading: false,
            error:
                'Akun tercipta, tetapi statusnya belum tersimpan di perangkat. Masuk lagi untuk melanjutkan.',
          );
          return false;
        }
        await NewDeviceCleanSlateService.instance.clearRegistrationIntent();
        state = state.copyWith(user: user);
        await loadProfile();
        return true;
      }
      await NewDeviceCleanSlateService.instance.clearRegistrationIntent();
      state = state.copyWith(isLoading: false, error: 'Registrasi gagal');
      return false;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  // Update username
  Future<void> updateUsername(String username) async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      throw Exception(configError);
    }

    try {
      final updatedProfile = await _authRepository.updateUsername(username);
      state = state.copyWith(profile: updatedProfile);
    } catch (e) {
      final errorStr = e.toString();
      if (errorStr.contains('tunggu')) {
        final match = RegExp(
          r'Silakan tunggu \d+ hari lagi',
        ).firstMatch(errorStr);
        throw Exception(
          match?.group(0) ??
              'Username baru saja diubah. Silakan tunggu masa cooldown.',
        );
      }
      if (errorStr.contains('unique') ||
          errorStr.contains('duplicate') ||
          errorStr.contains('profiles_username_key') ||
          errorStr.contains('digunakan')) {
        throw Exception('Username sudah digunakan oleh orang lain.');
      }
      if (errorStr.contains('karakter') || errorStr.contains('huruf kecil')) {
        throw Exception(MekaarValidators.usernameFormatError);
      }
      throw Exception('Gagal memperbarui username: $e');
    }
  }

  // Update display name
  Future<void> updateDisplayName(String displayName) async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      throw Exception(configError);
    }

    try {
      final updatedProfile = await _authRepository.updateDisplayName(
        displayName,
      );
      state = state.copyWith(profile: updatedProfile);
    } catch (e) {
      throw Exception('Gagal memperbarui nama tampilan: $e');
    }
  }

  // Update bio
  Future<void> updateBio(String bio) async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      throw Exception(configError);
    }

    try {
      final updatedProfile = await _authRepository.updateBio(bio);
      state = state.copyWith(profile: updatedProfile);
    } catch (e) {
      throw Exception('Gagal memperbarui bio: $e');
    }
  }

  Future<bool> loginWithGoogle() async {
    final configError = _configurationErrorMessage();
    if (configError != null) {
      state = state.copyWith(isLoading: false, error: configError);
      return false;
    }

    state = state.copyWith(isLoading: true, error: null);
    try {
      // C26: arm intent OAuth durabel SEBELUM redirect browser.
      final intentOk = await NewDeviceCleanSlateService.instance
          .writeOAuthIntent();
      if (!intentOk) {
        state = state.copyWith(
          isLoading: false,
          error: 'Penyimpanan perangkat belum siap. Coba lagi.',
        );
        return false;
      }
      await Supabase.instance.client.auth.signInWithOAuth(
        OAuthProvider.google,
        redirectTo: null,
      );
      // OAuth mengalihkan ke browser; sesi dipulihkan saat kembali via
      // auth state change. Kita anggap sukses jika tidak melempar error.
      state = state.copyWith(isLoading: false);
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  Future<void> logout() async {
    final exitingUserId =
        state.user?.id ??
        (SupabaseService.isInitialized
            ? SupabaseService().currentUserId
            : null);
    await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout',
      expectedUserId: exitingUserId,
    );
    OptInDiagnosticsService.instance.updateSessionGate(
      isAuthenticated: false,
      isPinUnlocked: false,
      isDecoy: false,
      isGuest: false,
    );
    // R1: teardown atomik (tutup engine + zeroize satu antrean) sebelum
    // signOut; penanda logout terpasang sinkron walau job masih antre.
    try {
      await _protocolV2
          .teardownAtomically(reason: ProtocolV2TeardownReason.logout)
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      // Timeout teardown tidak jadi sukses diam-diam: engine sudah
      // dilepas+terkarantina sinkron dan retry latar berjalan, sesi
      // terikat dikosongkan, logout tetap lanjut (C6/C7).
      debugPrint(
        '[Auth] Teardown v2 logout belum terkonfirmasi, handle '
        'terkarantina+retry latar: $e',
      );
      _protocolV2.bindActiveSessionUser(null);
    }
    await DatabaseKeyService.instance.clearLegacyPinlessVaultUnlock();
    await DatabaseKeyService.instance.lockVault();
    unawaited(PushNotificationService.syncSessionUnlockMode('master'));
    unawaited(PushNotificationService.resetLockedNotificationOwnerOnLogout());
    unawaited(OpaqueNotificationQueueService.instance.clearOnAccountLogout());
    unawaited(PushNotificationService.clearNativeNotificationState());
    await _authRepository.signOut();
    state = AuthState(isLoading: false);
  }

  /// Apakah akun aktif terdeteksi sebagai Google-only (tanpa identitas email/sandi).
  bool get isGoogleOnlyAccount =>
      _authRepository.isGoogleOnlyAccount(state.user);

  /// Mengambil ID Token Google segar tanpa menukar sesi Supabase aktif (T-E1-4).
  Future<String?> reauthenticateWithGoogle() =>
      _authRepository.reauthenticateWithGoogle();

  /// Memeriksa apakah PIN lokal telah disetel untuk [userId] tertentu (mendukung
  /// verifikasi penghapusan akun pada layar suspensi pasca-signOut).
  Future<bool> isPinSetForUser(String? userId, {bool failClosed = false}) =>
      _authRepository.isPinSetForUser(userId: userId, failClosed: failClosed);

  /// Evaluasi fail-closed status PIN Master sebelum penghapusan akun tersuspensi.
  Future<SuspendedPinGateDecision> evaluateSuspendedDeletePinGate({
    String? userId,
    bool? serverHasPin,
    bool serverHasPinIsFresh = false,
  }) => _authRepository.evaluateSuspendedDeletePinGate(
        userId: userId,
        serverHasPin: serverHasPin,
        serverHasPinIsFresh: serverHasPinIsFresh,
      );

  /// Menghapus akun secara permanen di server dan membersihkan seluruh status memori lokal.
  Future<void> deleteAccount({required String password}) =>
      deleteAccountWithVerification(password: password);

  /// Menghapus akun secara permanen dengan re-autentikasi kata sandi atau Google ID Token
  /// segar (mendukung jalur akun tersuspensi).
  Future<void> deleteAccountWithVerification({
    String? password,
    String? googleIdToken,
    bool suspendedDeletion = false,
    String? identifier,
    String? userId,
  }) async {
    if (state.isDecoyActive || state.unlockMode != AuthUnlockMode.master) {
      throw StateError('Hapus akun hanya dari sesi master');
    }
    final exitingUserId =
        (userId ??
            state.user?.id ??
            (SupabaseService.isInitialized
                ? SupabaseService().currentUserId
                : null))
        ?.trim();
    if (password != null &&
        password.isNotEmpty &&
        (googleIdToken == null || googleIdToken.isEmpty) &&
        !suspendedDeletion) {
      await _authRepository.deleteAccount(password: password);
    } else {
      await ActiveCallHangupCoordinator.instance
          .hangupActiveCallBeforeSignOut();
      await _authRepository.deleteAccountWithVerification(
        password: password,
        googleIdToken: googleIdToken,
        suspendedDeletion: suspendedDeletion,
        identifier: identifier,
        userId: exitingUserId,
      );
    }
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'delete_account',
      expectedUserId: exitingUserId,
    );
    OptInDiagnosticsService.instance.updateSessionGate(
      isAuthenticated: false,
      isPinUnlocked: false,
      isDecoy: false,
      isGuest: false,
    );
    // R1: teardown atomik (tutup engine + zeroize satu antrean) sebelum
    // signOut; penanda logout terpasang sinkron walau job masih antre.
    try {
      await _protocolV2
          .teardownAtomically(reason: ProtocolV2TeardownReason.logout)
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      // Timeout teardown tidak jadi sukses diam-diam: engine sudah
      // dilepas+terkarantina sinkron dan retry latar berjalan, sesi
      // terikat dikosongkan, logout tetap lanjut (C6/C7).
      debugPrint(
        '[Auth] Teardown v2 logout belum terkonfirmasi, handle '
        'terkarantina+retry latar: $e',
      );
      _protocolV2.bindActiveSessionUser(null);
    }
    await DatabaseKeyService.instance.clearLegacyPinlessVaultUnlock();
    await DatabaseKeyService.instance.lockVault();
    unawaited(PushNotificationService.syncSessionUnlockMode('master'));
    unawaited(PushNotificationService.resetLockedNotificationOwnerOnLogout());
    unawaited(OpaqueNotificationQueueService.instance.clearOnAccountLogout());
    unawaited(PushNotificationService.clearNativeNotificationState());
    state = AuthState(isLoading: false);
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }

  /// Bersihkan flag alert new-device setelah ditampilkan.
  void clearNewDeviceFlag() {
    if (state.newDeviceLogin) {
      state = state.copyWith(newDeviceLogin: false);
    }
  }

  /// Reset PIN dan E2EE dengan verifikasi password / otentikasi Google.
  /// Membuka kunci pengguna dan langsung mengizinkan setup PIN baru.
  Future<bool> verifyAccountPassword(String password) =>
      _authRepository.verifyPassword(password);

  void syncPinLockoutState({
    required int attempts,
    required DateTime? lockedUntil,
  }) {
    state = state.copyWith(pinAttempts: attempts, pinLockedUntil: lockedUntil);
  }

  // Setup dynamic PIN
  Future<void> setupPIN(String pin) async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      final isDecoy = await _authRepository.validateDecoyPIN(pin);
      if (isDecoy) {
        throw Exception('PIN ini tidak dapat digunakan');
      }

      await _authRepository.setPIN(pin);

      state = state.copyWith(isPinSet: true, isLoading: false);
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      rethrow;
    }
  }

  /// Registrasi dua PIN wajib sekaligus (PIN Utama + PIN Kedua untuk tamu/ruang depan).
  Future<void> setupDualPIN({
    required String masterPin,
    required String guestPin,
  }) async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      if (masterPin == guestPin) {
        throw Exception('PIN ini tidak dapat digunakan');
      }
      await _authRepository.setDualPIN(
        masterPin: masterPin,
        guestPin: guestPin,
      );

      state = state.copyWith(isPinSet: true, isLoading: false);
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      rethrow;
    }
  }

  /// Memperbarui PIN untuk mode sesi aktif saat ini secara atomik:
  /// 1. Validasi PIN baru & kelengkapan `currentPin`, lalu ambil snapshot awal.
  /// 2. Rekey brankas sesi -> pasang verifier ketat.
  /// 3. Kegagalan setelah rekey menjalankan kompensasi terbalik penuh:
  ///    verifier -> rekey balik brankas.
  Future<bool> updateActivePin(
    String newPin, {
    String? currentPin,
    Future<bool> Function({
      required VaultSpace space,
      required String? oldPin,
      required String newPin,
    })?
    rekeyVaultOverride,
    Future<bool> Function({
      required VaultSpace space,
      required String newPin,
      required String oldPin,
    })?
    rollbackVaultOverride,
    bool? hasVaultOnDiskOverride,
    Future<void> Function(String pin)? applyPinOverride,
  }) async {
    if (state.isPinLocked) {
      state = state.copyWith(
        isLoading: false,
        error:
            'Terlalu banyak percobaan salah. Terkunci ${state.remainingLockMinutes} menit.',
      );
      return false;
    }

    state = state.copyWith(isLoading: true, error: null);
    try {
      final isGuest = state.isGuestActive;
      final verifier = LocalPinVerifierService(_authRepository);
      final check = await verifier.validateNewPinForActiveSession(
        newPin: newPin,
        isGuestSession: isGuest,
      );

      if (!check.accepted) {
        state = state.copyWith(
          isLoading: false,
          error:
              check.errorMessage ?? PinPolicyValidator.genericRejectedMessage,
          pinAttempts: check.attempts,
          pinLockedUntil: check.lockedUntil,
        );
        return false;
      }

      final activeSpace = isGuest ? VaultSpace.guest : VaultSpace.master;
      final vaultWasOpen =
          LocalVaultDatabase.instance.isUnlocked &&
          LocalVaultDatabase.instance.activeSpace == activeSpace;
      final vaultOnDisk =
          hasVaultOnDiskOverride ??
          await LocalVaultDatabase.instance.hasVaultDbOnDisk(
            space: activeSpace,
            userId: state.user?.id,
          );
      if ((vaultWasOpen || vaultOnDisk) &&
          (currentPin == null || currentPin.isEmpty)) {
        state = state.copyWith(
          isLoading: false,
          error: 'PIN saat ini diperlukan untuk memperbarui kunci brankas.',
        );
        return false;
      }

      // Snapshot awal sebelum perubahan apa pun.
      final pinHashSnapshot = await _authRepository.readPinHashForSnapshot(
        guest: isGuest,
      );

      // 1. Rekey brankas sesi aktif lebih dulu.
      var vaultRekeyed = false;
      if (rekeyVaultOverride != null) {
        final rekeyed = await rekeyVaultOverride(
          space: activeSpace,
          oldPin: currentPin,
          newPin: newPin,
        );
        if (!rekeyed) {
          state = state.copyWith(
            isLoading: false,
            error: 'Gagal memperbarui kunci brankas. Perubahan PIN dibatalkan.',
          );
          return false;
        }
        vaultRekeyed = true;
      } else if (vaultWasOpen) {
        final rekeyed = await LocalVaultDatabase.instance.rekeyOpenVault(
          space: activeSpace,
          newPin: newPin,
        );
        if (!rekeyed) {
          state = state.copyWith(
            isLoading: false,
            error: 'Gagal memperbarui kunci brankas. Perubahan PIN dibatalkan.',
          );
          return false;
        }
        vaultRekeyed = true;
      } else if (vaultOnDisk) {
        final rekeyed = await LocalVaultDatabase.instance.rekeyVaultWithOldPin(
          space: activeSpace,
          oldPin: currentPin!,
          newPin: newPin,
          userId: state.user?.id,
        );
        if (!rekeyed) {
          state = state.copyWith(
            isLoading: false,
            error: 'Gagal memperbarui kunci brankas. Perubahan PIN dibatalkan.',
          );
          return false;
        }
        vaultRekeyed = true;
      }

      Future<bool> rollbackVaultToOldPin() async {
        if (!vaultRekeyed) return true;
        if (currentPin == null || currentPin.isEmpty) return false;
        if (rollbackVaultOverride != null) {
          return await rollbackVaultOverride(
            space: activeSpace,
            newPin: newPin,
            oldPin: currentPin,
          );
        }
        if (vaultWasOpen) {
          return await LocalVaultDatabase.instance.rekeyOpenVault(
            space: activeSpace,
            newPin: currentPin,
          );
        }
        if (vaultOnDisk) {
          return await LocalVaultDatabase.instance.rekeyVaultWithOldPin(
            space: activeSpace,
            oldPin: newPin,
            newPin: currentPin,
            userId: state.user?.id,
          );
        }
        return true;
      }

      var verifierAttempted = false;

      Future<String> compensateAfterRekey(Object originalError) async {
        try {
          if (verifierAttempted) {
            await _authRepository.restorePinHashStrict(
              guest: isGuest,
              hash: pinHashSnapshot,
            );
          }
          final vaultRolledBack = await rollbackVaultToOldPin();
          if (!vaultRolledBack) {
            return _pinUpdateRollbackError;
          }
          return _translateError(originalError);
        } catch (_) {
          return _pinUpdateRollbackError;
        }
      }

      try {
        // 2. Pasang verifier ketat.
        verifierAttempted = true;
        if (applyPinOverride != null) {
          await applyPinOverride(newPin);
        } else if (isGuest) {
          await _authRepository.setDecoyPINStrict(newPin);
        } else {
          await _authRepository.setPINStrict(newPin);
        }
      } catch (e) {
        final errText = await compensateAfterRekey(e);
        state = state.copyWith(isLoading: false, error: errText);
        return false;
      }

      await _authRepository.clearPinLockout();
      state = state.copyWith(
        isLoading: false,
        pinAttempts: 0,
        pinLockedUntil: null,
        error: null,
      );
      return true;
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _translateError(e));
      return false;
    }
  }

  /// Menyelaraskan state sesi dengan mode unlock persisten hasil baca
  /// ulang splash bypass PIN-mati (C25), agar guest persisten tidak
  /// pernah tampil sebagai master di permukaan mana pun.
  void applyPersistentUnlockMode({required bool isGuest}) {
    final mode = isGuest ? AuthUnlockMode.decoy : AuthUnlockMode.master;
    if (state.unlockMode != mode) {
      state = state.copyWith(unlockMode: mode);
    }
    unawaited(
      PushNotificationService.syncSessionUnlockMode(
        isGuest ? 'decoy' : 'master',
      ),
    );
  }

  /// Memverifikasi PIN yang terikat eksklusif ke mode sesi aktif saat ini
  /// tanpa mengubah global `unlockMode` (mencegah eskalasi/downgrade sesi diam-diam).
  Future<bool> verifyActiveSessionPin(String pin, {String? userId}) async {
    if (state.isPinLocked) return false;

    state = state.copyWith(isLoading: true);

    final bool isValid;
    if (state.isGuestActive) {
      isValid = await _authRepository.validateDecoyPIN(pin);
    } else {
      isValid = userId != null && userId.isNotEmpty
          ? await _authRepository.validatePinForUser(pin, userId: userId)
          : await _authRepository.validatePIN(pin);
    }

    if (isValid) {
      await _authRepository.clearPinLockout();
      state = state.copyWith(
        pinAttempts: 0,
        pinLockedUntil: null,
        isLoading: false,
      );
      return true;
    } else {
      final newAttempts = state.pinAttempts + 1;
      DateTime? lockedUntil;
      if (newAttempts >= 5) {
        final serverTime = await _authRepository.getServerTime();
        lockedUntil = serverTime.add(const Duration(minutes: 30));
      }
      await _authRepository.savePinLockout(newAttempts, lockedUntil);

      state = state.copyWith(
        pinAttempts: newAttempts,
        pinLockedUntil: lockedUntil,
        isLoading: false,
      );
      return false;
    }
  }

  // Validate dynamic PIN with lockout check.
  // 1. Duress PIN: Buka mode decoy/stealth, pemicu SOS silent ke Guardian.
  // 2. Decoy PIN: Buka mode decoy/stealth, TANPA memicu SOS (skenario pinjam HP).
  // 3. Master PIN: Buka mode master normal.
  Future<bool> validatePIN(String pin, {bool allowDecoy = true}) async {
    if (state.isPinLocked) return false;

    state = state.copyWith(isLoading: true);

    // 1. Cek Decoy / Guest PIN jika diizinkan (Mode Tamu, tanpa SOS)
    if (allowDecoy) {
      final isDecoy = await _authRepository.validateDecoyPIN(pin);
      if (isDecoy) {
        if (state.unlockMode != AuthUnlockMode.decoy) {
          await ActiveCallHangupCoordinator.instance
              .hangupActiveCallBeforeSignOut();
        }
        // Teardown guest terpusat di transisi sesi ini (desain ulang
        // C6), bukan per layar: setiap pintu yang menerima PIN guest
        // (pin screen, sheet verifikasi, pintu berikutnya) menutup
        // engine v2 master SEBELUM state decoy terlihat, dan kegagalan
        // teardown menolak transisi alih-alih ditelan diam. Timeout
        // penutupan native dibatasi di dalam teardown itu sendiri
        // (karantina handle), jadi await ini tidak menggantung bebas.
        try {
          // Awaited berbatas (C6): teardown yang menggantung di
          // antrean lifecycle tidak menyandera transisi PIN; engine
          // sudah dilepas sinkron, kegagalan menolak transisi ini
          // dan percobaan berikutnya dapat berhasil.
          await _protocolV2
              .teardownAtomically(
                reason: ProtocolV2TeardownReason.guestSwitch,
              )
              .timeout(const Duration(seconds: 5));
        } catch (_) {
          state = state.copyWith(
            isLoading: false,
            error: 'Sesi tamu belum dapat dibuka. Coba lagi.',
          );
          return false;
        }
        await _authRepository.clearPinLockout();
        await _authRepository.saveUnlockMode('decoy');
        unawaited(PushNotificationService.syncSessionUnlockMode('decoy'));
        ChatRepository.clearAllSessionCaches();
        state = state.copyWith(
          pinAttempts: 0,
          pinLockedUntil: null,
          isLoading: false,
          unlockMode: AuthUnlockMode.decoy,
        );
        return true;
      }
    }

    // 3. Cek Master PIN
    final isValid = await _authRepository.validatePIN(pin);

    if (isValid) {
      if (state.unlockMode != AuthUnlockMode.master) {
        await ActiveCallHangupCoordinator.instance
            .hangupActiveCallBeforeSignOut();
      }
      await _authRepository.clearPinLockout();
      await _authRepository.saveUnlockMode('master');
      unawaited(PushNotificationService.syncSessionUnlockMode('master'));
      ChatRepository.clearAllSessionCaches();

      state = state.copyWith(
        pinAttempts: 0,
        pinLockedUntil: null,
        isLoading: false,
        unlockMode: AuthUnlockMode.master,
      );
      return true;
    } else {
      final newAttempts = state.pinAttempts + 1;
      DateTime? lockedUntil;
      if (newAttempts >= 5) {
        final serverTime = await _authRepository.getServerTime();
        lockedUntil = serverTime.add(const Duration(minutes: 30));
      }
      await _authRepository.savePinLockout(newAttempts, lockedUntil);

      state = state.copyWith(
        pinAttempts: newAttempts,
        pinLockedUntil: lockedUntil,
        isLoading: false,
      );
      return false;
    }
  }

  // Setup Decoy PIN (PIN Tamu / Decoy)
  Future<void> setupDecoyPIN(String pin) async {
    final isMaster = await _authRepository.validatePIN(pin);
    if (isMaster) {
      throw Exception('PIN ini tidak dapat digunakan');
    }
    await _authRepository.setDecoyPIN(pin);
  }

  Future<void> disableDecoyPIN() async {
    await _authRepository.disableDecoyPIN();
  }

  Future<bool> isDecoyEnabled() async {
    return _authRepository.isDecoyEnabled();
  }

  // Force unlock PIN — HANYA untuk debug. Di production build ini adalah no-op.
  void devForceUnlock() {
    if (kDebugMode) {
      state = state.copyWith(pinAttempts: 0, pinLockedUntil: null);
    }
  }

  static const String _pinUpdateRollbackError =
      'Gagal memperbarui PIN. Periksa PIN lama dan baru, lalu coba lagi.';
  static const String _configurationUnavailableError =
      'Konfigurasi server belum aktif.';
  static const String _connectivityError =
      'Koneksi terputus. Periksa jaringan, lalu coba lagi.';

  String? _configurationErrorMessage() {
    if (!SupabaseService.hasConfigurationError) return null;

    final detail = SupabaseService.initializationError;
    if (kDebugMode && detail != null) {
      debugPrint('Supabase configuration error: $detail');
    }

    return _configurationUnavailableError;
  }

  // Centralized Indonesian error message translator
  String _translateError(dynamic e) {
    final errorStr = e.toString();
    final lowerError = errorStr.toLowerCase();

    if (kDebugMode) {
      debugPrint('Auth error type: ${e.runtimeType}');
      debugPrint('Auth error: $errorStr');
    }

    if (_isConfigurationError(lowerError)) {
      return _configurationUnavailableError;
    }

    // AuthException from Supabase — check type first before string matching
    if (e is AuthException) {
      final msg = e.message.toLowerCase();
      if (msg.contains('invalid login credentials') ||
          msg.contains('invalid_credentials') ||
          msg.contains('invalid email or password') ||
          msg.contains('email not confirmed') ||
          msg.contains('email_not_confirmed') ||
          msg.contains('user not found') ||
          msg.contains('no user found')) {
        return 'Email atau password salah. Silakan periksa kembali.';
      }
      if (msg.contains('signup_disabled') ||
          msg.contains('signups not allowed')) {
        return 'Pendaftaran akun baru saat ini tidak tersedia.';
      }
      if (msg.contains('too many requests') || msg.contains('rate limit')) {
        return 'Terlalu banyak percobaan login. Tunggu beberapa saat lalu coba lagi.';
      }
      if (msg.contains('user is banned') || msg.contains('banned')) {
        return 'Akun Anda telah ditangguhkan oleh administrator.';
      }
      // Fallback for other AuthException — tampilkan pesan asli
      return e.message.isNotEmpty ? e.message : 'Autentikasi gagal. Coba lagi.';
    }

    if (lowerError.contains('akun ditangguhkan') ||
        lowerError.contains('user is banned')) {
      return errorStr.replaceFirst(RegExp(r'^Exception:\s*'), '');
    }

    // String-based matching for non-AuthException errors
    if (lowerError.contains('invalid login credentials') ||
        lowerError.contains('invalid_credentials') ||
        lowerError.contains('invalid email or password') ||
        lowerError.contains('username atau kata sandi tidak valid') ||
        lowerError.contains('username atau kata sandi salah') ||
        lowerError.contains('email not confirmed') ||
        lowerError.contains('user tidak ditemukan') ||
        lowerError.contains('user not found')) {
      return 'Username/email atau password salah, atau akun tidak ditemukan.';
    }

    if (lowerError.contains('user already registered') ||
        lowerError.contains('email already registered') ||
        (lowerError.contains('already exists') &&
            lowerError.contains('email')) ||
        (lowerError.contains('unique_violation') &&
            lowerError.contains('email'))) {
      return 'Alamat email sudah terdaftar. Silakan masuk atau gunakan email lain.';
    }

    if ((lowerError.contains('already exists') &&
            lowerError.contains('username')) ||
        lowerError.contains('profiles_username_key') ||
        (lowerError.contains('unique_violation') &&
            lowerError.contains('username'))) {
      return 'Username sudah digunakan oleh orang lain. Silakan pilih username unik lainnya.';
    }

    if (lowerError.contains('password should be')) {
      return 'Password kurang aman. Minimal harus 6 karakter.';
    }

    if (_isConnectivityError(lowerError)) {
      return _connectivityError;
    }

    // Server-level errors — harus dicek SETELAH semua pengecekan spesifik
    if (_isSupabaseServerError(lowerError)) {
      return 'Login gagal. Periksa email/password atau coba lagi nanti.';
    }

    // Final catch-all: jangan tampilkan raw technical error ke user
    // Jika error mengandung indikator jaringan/teknis, tampilkan pesan yang tepat
    if (lowerError.contains('exception') ||
        lowerError.contains('error') ||
        lowerError.contains('http') ||
        lowerError.contains('uri=') ||
        lowerError.contains('errno')) {
      if (lowerError.contains('host') ||
          lowerError.contains('lookup') ||
          lowerError.contains('socket') ||
          lowerError.contains('address') ||
          lowerError.contains('network') ||
          lowerError.contains('connect')) {
        return _connectivityError;
      }
      return 'Terjadi kendala. Coba lagi.';
    }

    return errorStr;
  }

  bool _isConfigurationError(String lowerError) {
    return lowerError.contains('.env') ||
        lowerError.contains('supabase_url') ||
        lowerError.contains('supabase_anon_key') ||
        lowerError.contains('placeholder') ||
        lowerError.contains('konfigurasi supabase') ||
        lowerError.contains('koneksi database tidak aktif');
  }

  bool _isConnectivityError(String lowerError) {
    return lowerError.contains('socketexception') ||
        lowerError.contains('failed host lookup') ||
        lowerError.contains('connection refused') ||
        lowerError.contains('connection timed out') ||
        lowerError.contains('network is unreachable') ||
        lowerError.contains('handshakeexception') ||
        lowerError.contains('no address associated with hostname');
  }

  bool _isSupabaseServerError(String lowerError) {
    // NOTE: 'authexception' dihapus dari sini karena AuthException sudah
    // ditangani secara eksplisit via type-check sebelum method ini dipanggil.
    return lowerError.contains('postgrestexception') ||
        lowerError.contains('clientexception') ||
        lowerError.contains('retryablefetch') ||
        lowerError.contains('status code') ||
        lowerError.contains('server error') ||
        lowerError.contains('bad request') ||
        lowerError.contains('unauthorized');
  }
}

// Global Provider
final authProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  final authRepo = ref.watch(authRepositoryProvider);
  return AuthNotifier(authRepo);
});

// App PIN Lock Enable/Disable preference provider
class PinLockEnabledNotifier extends StateNotifier<bool> {
  static const preferenceKey = 'is_pin_lock_enabled';

  final Future<SharedPreferences> _preferences;
  late final Future<void> initialized;

  PinLockEnabledNotifier({Future<SharedPreferences>? preferences})
    : _preferences = preferences ?? SharedPreferences.getInstance(),
      super(true) {
    initialized = _load();
  }

  Future<void> _load() async {
    final prefs = await _preferences;
    state = prefs.getBool(preferenceKey) ?? true;
  }

  Future<void> toggle(bool enabled, {bool isDecoySession = false}) async {
    if (!enabled && isDecoySession) {
      throw StateError(
        'Kunci PIN tidak dapat dinonaktifkan dalam mode sesi ini.',
      );
    }
    final prefs = await _preferences;
    final saved = await prefs.setBool(preferenceKey, enabled);
    if (!saved) {
      throw StateError('Preferensi kunci PIN gagal disimpan.');
    }
    state = enabled;
  }
}

final pinLockEnabledProvider =
    StateNotifierProvider<PinLockEnabledNotifier, bool>((ref) {
      return PinLockEnabledNotifier();
    });

// Default proteksi untuk room baru. Enforcement layar aktif dikelola oleh
// ScreenProtectionController berdasarkan room/surface yang sedang terbuka.
class ScreenshotBlockNotifier extends StateNotifier<bool> {
  ScreenshotBlockNotifier() : super(false) {
    _load();
  }

  Future<void> reload() => _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool('is_screenshot_blocked') ?? false;
      if (mounted) state = saved;
    } catch (_) {}
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_screenshot_blocked', enabled);
    } catch (_) {}
  }
}

final screenshotBlockProvider =
    StateNotifierProvider<ScreenshotBlockNotifier, bool>((ref) {
      return ScreenshotBlockNotifier();
    });

// Notification Masking (blind spot #2): sembunyikan konten SOS/Alarm di layar
// kunci HP korban agar pelaku tidak curiga. Default AKTIF (fitur keamanan).
class NotificationMaskingNotifier extends StateNotifier<bool> {
  NotificationMaskingNotifier() : super(true) {
    _load();
  }

  bool get enforcedValue => state;

  Future<void> reload() => _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool('is_notification_masked') ?? true;
      if (mounted) state = saved;
    } catch (_) {}
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_notification_masked', enabled);
    } catch (_) {}
  }
}

final notificationMaskingProvider =
    StateNotifierProvider<NotificationMaskingNotifier, bool>((ref) {
      return NotificationMaskingNotifier();
    });

// Allow Guardian Alarm (user permission to let guardian trigger sirens): Default AKTIF (true).
class AllowGuardianAlarmNotifier extends StateNotifier<bool> {
  AllowGuardianAlarmNotifier() : super(true) {
    _load();
  }

  bool get enforcedValue => state;

  Future<void> reload() => _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool('allow_guardian_alarm') ?? true;
      if (mounted) state = saved;
    } catch (_) {}
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('allow_guardian_alarm', enabled);
    } catch (_) {}
  }
}

final allowGuardianAlarmProvider =
    StateNotifierProvider<AllowGuardianAlarmNotifier, bool>((ref) {
      return AllowGuardianAlarmNotifier();
    });
