import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'dart:math' as math;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/storage/mekaar_secure_storage.dart';
import '../../core/utils/validators.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:google_sign_in/google_sign_in.dart';
import '../models/user_model.dart';
import '../services/database_key_service.dart';
import '../services/device_identity_service.dart';
import '../services/e2ee_key_trust_service.dart';
import '../services/e2ee_service.dart';
import '../services/group_e2ee_service.dart';
import '../services/group_key_distribution_service.dart';
import '../services/local_message_database.dart';
import '../services/local_storage_usage_service.dart';
import '../services/local_vault_database.dart';
import '../services/protocol_v2_service.dart';
import '../services/supabase_service.dart';
import '../services/turn_credentials_service.dart';
import '../services/video_playback_lifecycle_service.dart';
import '../../features/sos/utils/sos_teardown_coordinator.dart';
import 'chat_repository.dart';
import 'device_repository.dart';
import '../../features/chat/providers/call_state_provider.dart';

enum SuspendedPinGateDecision {
  requireMasterPin,
  blockMissingLocalPin,
  allowPasswordOrGoogleOnly,
  blockVerificationError,
}

enum LegacyOwnershipProof {
  proven,
  conflict,
  unknown,
}

class LocalAccountWipeIncompleteException implements Exception {
  final List<String> failedSteps;

  const LocalAccountWipeIncompleteException(this.failedSteps);

  @override
  String toString() =>
      'WIPE_INCOMPLETE: Penghapusan data lokal tidak tuntas (${failedSteps.join('; ')})';
}

class AuthRepository {
  final SupabaseService _supabaseService;
  final FlutterSecureStorage _secureStorage = MekaarSecureStorage.instance;

  @visibleForTesting
  Future<Map<String, String>> Function()? secureReadAllForTest;

  AuthRepository(this._supabaseService);

  static const String _googleWebClientId =
      '5478970655-cc7ai5bm7370leogup4pkv32rkrs1lae.apps.googleusercontent.com';

  Future<User?> signInWithGoogle() async {
    final googleSignIn = GoogleSignIn(serverClientId: _googleWebClientId);

    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) return null; // Dibatalkan oleh pengguna

    final googleAuth = await googleUser.authentication;
    final idToken = googleAuth.idToken;
    final accessToken = googleAuth.accessToken;

    if (idToken == null || idToken.isEmpty) {
      throw Exception(
        'Gagal memperoleh ID Token dari Google. Pastikan Google Auth terkonfigurasi dengan benar.',
      );
    }

    final response = await _supabaseService.client.auth.signInWithIdToken(
      provider: OAuthProvider.google,
      idToken: idToken,
      accessToken: accessToken,
    );

    if (response.user != null) {
      await clearStaleLocalStateIfUserChanged(response.user!.id);
    }

    return response.user;
  }

  /// Memaksa pengambilan ID Token Google segar tanpa menukar sesi Supabase aktif
  /// untuk re-autentikasi penghapusan akun (T-E1-4).
  /// Verifikasi bahwa ID Token Google segar berasal dari akun Google yang sama
  /// dengan user Supabase aktif (wajib ada identitas Google dengan `sub` yang cocok
  /// serta klaim `exp` belum kedaluwarsa) tanpa pernah memanggil `signInWithIdToken`.
  static void verifyGoogleIdTokenMatchesUser({
    required String idToken,
    required User? activeUser,
    DateTime? nowUtc,
  }) {
    if (activeUser == null) {
      throw StateError('Tidak ada sesi akun aktif untuk verifikasi Google.');
    }
    final parts = idToken.split('.');
    if (parts.length != 3) {
      throw StateError('Token Google tidak valid.');
    }
    final Map<String, dynamic> payload;
    try {
      final normalized = base64Url.normalize(parts[1]);
      final decoded = utf8.decode(base64Url.decode(normalized));
      final json = jsonDecode(decoded);
      if (json is! Map<String, dynamic>) {
        throw const FormatException('Payload JWT bukan objek JSON.');
      }
      payload = json;
    } catch (_) {
      throw StateError('Token Google tidak dapat dibaca.');
    }

    final rawExp = payload['exp'];
    final int? expSeconds = rawExp is num
        ? rawExp.toInt()
        : int.tryParse(rawExp?.toString() ?? '');
    if (expSeconds == null || expSeconds <= 0) {
      throw StateError('Token Google tidak memiliki waktu kedaluwarsa (exp).');
    }
    final expiresAt = DateTime.fromMillisecondsSinceEpoch(
      expSeconds * 1000,
      isUtc: true,
    );
    final effectiveNow = (nowUtc ?? DateTime.now()).toUtc();
    if (!expiresAt.isAfter(effectiveNow)) {
      throw StateError(
        'Token Google sudah kedaluwarsa. Silakan verifikasi ulang.',
      );
    }

    final tokenSub = payload['sub']?.toString().trim() ?? '';
    final tokenEmail = payload['email']?.toString().trim().toLowerCase() ?? '';
    if (tokenSub.isEmpty) {
      throw StateError('Token Google tidak memiliki identitas akun (sub).');
    }

    final googleIdentities = (activeUser.identities ?? const <UserIdentity>[])
        .where((id) => id.provider == 'google')
        .toList();
    if (googleIdentities.isEmpty) {
      throw StateError(
        'Akun aktif tidak memiliki identitas Google yang terhubung.',
      );
    }

    final expectedSubs = <String>{};
    for (final identity in googleIdentities) {
      if (identity.id.trim().isNotEmpty) {
        expectedSubs.add(identity.id.trim());
      }
      final dataSub = identity.identityData?['sub']?.toString().trim();
      if (dataSub != null && dataSub.isNotEmpty) {
        expectedSubs.add(dataSub);
      }
      final providerId =
          identity.identityData?['provider_id']?.toString().trim();
      if (providerId != null && providerId.isNotEmpty) {
        expectedSubs.add(providerId);
      }
    }
    if (expectedSubs.isEmpty || !expectedSubs.contains(tokenSub)) {
      throw StateError(
        'Akun Google yang dipilih tidak cocok dengan akun aktif.',
      );
    }

    final activeEmail = activeUser.email?.trim().toLowerCase() ?? '';
    if (activeEmail.isNotEmpty &&
        tokenEmail.isNotEmpty &&
        tokenEmail != activeEmail) {
      throw StateError(
        'Akun Google yang dipilih tidak cocok dengan akun aktif.',
      );
    }
  }

  Future<String?> reauthenticateWithGoogle() async {
    final googleSignIn = GoogleSignIn(serverClientId: _googleWebClientId);
    try {
      await googleSignIn.signOut();
    } catch (_) {}

    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) return null;

    final googleAuth = await googleUser.authentication;
    final idToken = googleAuth.idToken;
    if (idToken == null || idToken.isEmpty) {
      throw Exception(
        'Gagal memperoleh ID Token Google segar untuk verifikasi ulang.',
      );
    }
    verifyGoogleIdTokenMatchesUser(
      idToken: idToken,
      activeUser: _supabaseService.client.auth.currentUser,
    );
    return idToken;
  }

  /// Memeriksa apakah [user] memiliki identitas email/kata sandi (berdasarkan
  /// daftar `identities` terlebih dahulu, dengan fallback `appMetadata`).
  bool hasEmailPasswordIdentity([User? user]) {
    final target = user ?? _supabaseService.currentUser;
    if (target == null) return false;
    final identities = target.identities;
    if (identities != null && identities.isNotEmpty) {
      return identities.any((i) => i.provider.toLowerCase() == 'email');
    }
    final providers = target.appMetadata['providers'];
    if (providers is List && providers.isNotEmpty) {
      return providers.any((p) => p?.toString().toLowerCase() == 'email');
    }
    final single = target.appMetadata['provider']?.toString().toLowerCase();
    return single == null || single.isEmpty || single == 'email';
  }

  /// Memeriksa apakah [user] memiliki identitas Google tertaut.
  bool hasGoogleIdentity([User? user]) {
    final target = user ?? _supabaseService.currentUser;
    if (target == null) return false;
    final identities = target.identities;
    if (identities != null && identities.isNotEmpty) {
      return identities.any((i) => i.provider.toLowerCase() == 'google');
    }
    final providers = target.appMetadata['providers'];
    if (providers is List && providers.isNotEmpty) {
      return providers.any((p) => p?.toString().toLowerCase() == 'google');
    }
    final single = target.appMetadata['provider']?.toString().toLowerCase();
    return single == 'google';
  }

  /// Bernilai `true` hanya untuk akun Google-only (memiliki Google, tanpa kata sandi email).
  bool isGoogleOnlyAccount([User? user]) {
    final target = user ?? _supabaseService.currentUser;
    if (target == null) return false;
    return hasGoogleIdentity(target) && !hasEmailPasswordIdentity(target);
  }

  Future<bool> isUsernameAvailable(String username) async {
    if (MekaarValidators.username(username) != null) {
      return false;
    }
    try {
      // 1. Coba RPC aman is_username_available (Remediasi H2)
      try {
        final rpcRes = await _supabaseService.client.rpc(
          'is_username_available',
          params: {'p_username': username},
        );
        if (rpcRes is bool) return rpcRes;
      } catch (_) {}

      // 2. Fallback query langsung jika RPC belum termigrasi di database lokal
      final res = await _supabaseService.client
          .from('public_profiles')
          .select('id')
          .eq('username', username)
          .maybeSingle();
      return res == null;
    } catch (_) {
      return false;
    }
  }

  Future<String?> uploadAndUpdateAvatar(File imageFile) async {
    try {
      final user = _supabaseService.client.auth.currentUser;
      if (user == null) throw Exception('User not logged in');

      final rawExt = imageFile.path.split('.').last.toLowerCase();
      final ext =
          (rawExt == 'jpeg' ||
              rawExt == 'jpg' ||
              rawExt == 'png' ||
              rawExt == 'webp')
          ? rawExt
          : 'jpg';
      final fileName = 'avatar.$ext';
      final storagePath = '${user.id}/$fileName';

      // Upload to Supabase Storage bucket 'avatars'
      await _supabaseService.client.storage
          .from('avatars')
          .upload(
            storagePath,
            imageFile,
            fileOptions: const FileOptions(cacheControl: '3600', upsert: true),
          );

      // Get public URL
      final publicUrl = _supabaseService.client.storage
          .from('avatars')
          .getPublicUrl(storagePath);

      // Add timestamp to avoid caching issues on client side
      final timestampUrl =
          '$publicUrl?t=${DateTime.now().millisecondsSinceEpoch}';

      // Update profile
      await _supabaseService.client
          .from('profiles')
          .update({'avatar_url': timestampUrl})
          .eq('id', user.id);

      return timestampUrl;
    } catch (e) {
      debugPrint('Error uploading avatar: $e');
      rethrow;
    }
  }

  Future<void> deleteAvatar() async {
    try {
      final user = _supabaseService.client.auth.currentUser;
      if (user == null) throw Exception('User not logged in');

      // 1. Update profiles table: set avatar_url = null
      await _supabaseService.client
          .from('profiles')
          .update({
            'avatar_url': null,
            'updated_at': DateTime.now().toIso8601String(),
          })
          .eq('id', user.id);

      // 2. Best-effort cleanup files in Supabase storage bucket 'avatars'
      try {
        final files = await _supabaseService.client.storage
            .from('avatars')
            .list(path: user.id);
        if (files.isNotEmpty) {
          final paths = files.map((f) => '${user.id}/${f.name}').toList();
          await _supabaseService.client.storage.from('avatars').remove(paths);
        }
      } catch (e) {
        debugPrint('Best-effort avatar storage cleanup: $e');
      }
    } catch (e) {
      debugPrint('Error deleting avatar: $e');
      rethrow;
    }
  }

  // Sign in with email and password (termasuk blokir akun tersuspensi setara login username, AP-04/PM-03)
  Future<User?> signInWithEmail(String email, String password) async {
    final response = await _supabaseService.client.auth.signInWithPassword(
      email: email,
      password: password,
    );
    final user = response.user;
    if (user != null) {
      final statusRow = await _supabaseService.client
          .from('profiles')
          .select('is_suspended, suspension_reason')
          .eq('id', user.id)
          .maybeSingle();
      if (statusRow != null && statusRow['is_suspended'] == true) {
        final reason =
            (statusRow['suspension_reason'] as String?)?.trim() ?? '';
        await ActiveCallHangupCoordinator.instance
            .hangupActiveCallBeforeSignOut();
        await SosTeardownCoordinator.instance.teardownOnSessionExit(
          reason: 'login_suspended',
          expectedUserId: user.id,
        );
        await _supabaseService.client.auth.signOut();
        throw Exception(
          reason.isNotEmpty
              ? 'Akun ditangguhkan: $reason'
              : 'Akun ditangguhkan oleh administrator.',
        );
      }
      await clearStaleLocalStateIfUserChanged(user.id);
    }
    return user;
  }

  /// Meminta pengiriman tautan/OTP pemulihan password melalui Edge Function tanpa oracle email (PM-01).
  Future<void> sendPasswordResetEmail(String input) async {
    final clean = input.trim();
    if (clean.isEmpty) {
      throw Exception('Email atau username wajib diisi.');
    }

    final response = await _supabaseService.client.functions.invoke(
      'request-password-reset',
      body: {'action': 'request', 'identifier': clean},
    );
    if (response.status >= 400) {
      final errMsg = response.data is Map
          ? (response.data['error'] as String? ??
                'Gagal memproses permintaan pemulihan.')
          : 'Gagal memproses permintaan pemulihan.';
      throw Exception(errMsg);
    }
  }

  /// Verifikasi OTP recovery dan perbarui kata sandi sepenuhnya di server
  /// melalui Edge Function tanpa mengekspos email maupun token ke klien (PM-01/PM-02).
  Future<void> resetPasswordWithOtp({
    required String identifier,
    required String token,
    required String newPassword,
  }) async {
    final cleanIdentifier = identifier.trim();
    final cleanToken = token.trim();
    final cleanPassword = newPassword.trim();
    if (cleanIdentifier.isEmpty) {
      throw Exception('Email atau username wajib diisi.');
    }
    if (cleanToken.length != 6) {
      throw Exception('Masukkan 6 digit kode OTP yang valid.');
    }
    if (cleanPassword.length < 6) {
      throw Exception('Password minimal 6 karakter.');
    }

    final response = await _supabaseService.client.functions.invoke(
      'request-password-reset',
      body: {
        'action': 'verify',
        'identifier': cleanIdentifier,
        'token': cleanToken,
        'newPassword': cleanPassword,
      },
    );
    if (response.status >= 400) {
      final errMsg = response.data is Map
          ? (response.data['error'] as String? ??
                'Kode OTP tidak valid atau sudah kedaluwarsa.')
          : 'Kode OTP tidak valid atau sudah kedaluwarsa.';
      throw Exception(errMsg);
    }
    await save2faVerified(false);
  }

  // Sign up with email, password, and username
  Future<User?> signUpWithEmail(
    String email,
    String password,
    String username,
  ) async {
    final usernameError = MekaarValidators.username(username);
    if (usernameError != null) {
      throw Exception(usernameError);
    }

    final response = await _supabaseService.client.auth.signUp(
      email: email,
      password: password,
      data: {'username': username},
    );
    final user = response.user;

    // Fallback upsert to profiles in case trigger didn't persist username
    if (user != null) {
      try {
        await _supabaseService.client.from('profiles').upsert({
          'id': user.id,
          'username': username,
          'email': email,
          'pin_hash': '',
          'updated_at': DateTime.now().toIso8601String(),
        }, onConflict: 'id');
      } catch (_) {
        // Trigger already handled it or RLS blocks; not fatal for register flow.
      }
      await clearStaleLocalStateIfUserChanged(user.id);
    }

    return user;
  }

  // Sign in with username or email
  Future<User?> signInWithUsernameOrEmail(String input, String password) async {
    final clean = input.trim();
    if (clean.isEmpty) throw Exception('Username atau email wajib diisi');

    // 1. Jika pengguna memasukkan email secara langsung (bukan prefiks @username)
    final isEmail = clean.contains('@') &&
        !(clean.startsWith('@') && !clean.substring(1).contains('@'));
    if (isEmail) {
      return signInWithEmail(clean, password);
    }

    final normalizedUsername = MekaarValidators.normalizeUsernameQuery(clean);
    if (normalizedUsername.isEmpty) {
      throw Exception('Username atau email wajib diisi');
    }

    // 2. Jika memasukkan username: Autentikasi via Edge Function login-with-username (Remediasi H3)
    // Menghilangkan kebocoran alamat email pengguna ke publik
    try {
      final response = await _supabaseService.client.functions.invoke(
        'login-with-username',
        body: {'username': normalizedUsername, 'password': password},
      );

      if (response.status == 200 && response.data != null) {
        final data = response.data as Map<String, dynamic>;
        final sessionMap = data['session'] as Map<String, dynamic>?;
        if (sessionMap != null) {
          final refreshToken = sessionMap['refresh_token'] as String?;
          if (refreshToken != null && refreshToken.isNotEmpty) {
            final authResponse = await _supabaseService.client.auth.setSession(
              refreshToken,
            );
            final signedInUser = authResponse.user;
            if (signedInUser != null) {
              await clearStaleLocalStateIfUserChanged(signedInUser.id);
            }
            return signedInUser;
          }
        }
      }

      final errorMsg = response.data is Map
          ? (response.data['error'] as String? ??
                'Username atau kata sandi tidak valid')
          : 'Username atau kata sandi tidak valid';
      throw Exception(errorMsg);
    } catch (e) {
      final errStr = e.toString();
      if (errStr.contains('Akun ditangguhkan')) {
        rethrow;
      }

      // Jika exception awal adalah FunctionException dengan payload error
      if (e is FunctionException && e.details is Map) {
        final detailsMap = e.details as Map;
        final serverError = detailsMap['error'] as String?;
        if (serverError != null && serverError.isNotEmpty) {
          throw Exception(serverError);
        }
      }
      rethrow;
    }
  }

  // Update username in profiles table (dengan validasi cooldown via RPC / timestamp)
  Future<Profile> updateUsername(String username) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final usernameError = MekaarValidators.username(username);
    if (usernameError != null) {
      throw Exception(usernameError);
    }

    // 1. Coba panggil RPC change_username yang memvalidasi format, keunikan, dan cooldown 60 hari
    try {
      await _supabaseService.client.rpc(
        'change_username',
        params: {'p_new_username': username},
      );
      final refreshed = await getProfile();
      if (refreshed != null) return refreshed;
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('tunggu') ||
          msg.contains('digunakan') ||
          msg.contains('karakter') ||
          msg.contains('huruf kecil') ||
          msg.contains('spasi')) {
        rethrow;
      }
      // Fallback update langsung jika RPC belum tersedia di server
      final response = await _supabaseService.client
          .from('profiles')
          .update({
            'username': username,
            'username_last_changed_at': DateTime.now()
                .toUtc()
                .toIso8601String(),
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('id', userId)
          .select()
          .single();
      return Profile.fromJson(response);
    }

    final p = await getProfile();
    if (p == null) throw Exception('Profil tidak ditemukan');
    return p;
  }

  // Update display name in profiles table
  Future<Profile> updateDisplayName(String displayName) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'display_name': displayName,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update bio in profiles table
  Future<Profile> updateBio(String bio) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({'bio': bio, 'updated_at': DateTime.now().toIso8601String()})
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update last_seen_privacy preference
  Future<Profile> updateLastSeenPrivacy(String privacyValue) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'last_seen_privacy': privacyValue,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Perbarui preferensi privasi foto profil (avatar_privacy)
  Future<Profile> updateAvatarPrivacy(String privacyValue) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'avatar_privacy': privacyValue,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Perbarui preferensi privasi bio profil (bio_privacy)
  Future<Profile> updateBioPrivacy(String privacyValue) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'bio_privacy': privacyValue,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update read_receipts_enabled preference
  Future<Profile> updateReadReceipts(bool enabled) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'read_receipts_enabled': enabled,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update chat_invitation_mode preference
  Future<Profile> updateChatInvitationMode(String mode) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'chat_invitation_mode': mode,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update group_invitation_mode preference
  Future<Profile> updateGroupInvitationMode(String mode) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'group_invitation_mode': mode,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Update default auto-delete (disappearing messages) hours
  Future<Profile> updateAutoDeleteDefault(int hours) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client
        .from('profiles')
        .update({
          'auto_delete_default_hours': hours,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', userId)
        .select()
        .single();
    return Profile.fromJson(response);
  }

  // Enable 2FA: store TOTP secret and activate.
  Future<Profile> enableTwoFa(String secret) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');
    await _supabaseService.client.rpc('enable_2fa', params: {'secret': secret});
    final profile = await getProfile();
    if (profile == null) throw Exception('Profil tidak ditemukan');
    return profile;
  }

  // Disable 2FA: remove secret and deactivate (dengan verifikasi password).
  Future<Profile> disableTwoFa({String? password}) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final provider =
        _supabaseService.currentUser?.appMetadata['provider'] as String? ??
        'email';
    if (provider == 'email' && (password != null && password.isNotEmpty)) {
      final verified = await verifyPassword(password);
      if (!verified) throw Exception('Password konfirmasi salah.');
    }

    await _supabaseService.client.rpc('disable_2fa');
    final profile = await getProfile();
    if (profile == null) throw Exception('Profil tidak ditemukan');
    return profile;
  }

  /// Catat device login. Mengembalikan true jika device BERBEDA dari sebelumnya.
  Future<bool> recordLoginDevice(String deviceName) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return false;
    try {
      final response = await _supabaseService.client.rpc(
        'record_login_device',
        params: {'device_name': deviceName},
      );
      return response == true;
    } catch (_) {
      return false;
    }
  }

  // Sign out
  Future<void> signOut() async {
    final exitingUserId = _supabaseService.currentUserId;
    // Akhiri panggilan aktif (kirim hangup + status DB) sebelum token/sesi dicabut.
    await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'auth_repository_sign_out',
      expectedUserId: exitingUserId,
    );

    // Hapus FCM token dari server SEBELUM signout
    // Menggunakan DeviceRepository agar hanya token device ini yang dihapus
    // (bukan semua device user), mendukung multi-device.
    try {
      if (SupabaseService.isInitialized) {
        final repo = DeviceRepository(_supabaseService.client);
        await repo.clearFcmTokenForThisDevice();
      }
    } catch (_) {
      // Lanjutkan signout meskipun gagal clear token
    }

    try {
      final userId = _supabaseService.currentUserId;
      final prefs = await SharedPreferences.getInstance();
      final ownsUnscoped = userId != null &&
          userId.isNotEmpty &&
          await _ownsUnscopedLegacyMaterial(prefs: prefs, userId: userId);
      await save2faVerified(false, userId: userId);
      for (final base in const [
        'pin_hash',
        'duress_pin_hash',
        'decoy_pin_hash',
        'last_unlock_mode',
        'last_unlock_was_duress',
      ]) {
        if (userId != null && userId.isNotEmpty) {
          await _secureStorage
              .delete(key: _scopedKey(base, userId))
              .timeout(const Duration(seconds: 1));
        }
        if (ownsUnscoped) {
          await _secureStorage
              .delete(key: base)
              .timeout(const Duration(seconds: 1));
        }
      }
      if (userId != null) {
        await prefs.remove('$_kProfileCachePrefix$userId');
        await prefs.remove('$_kHasPinSetPrefix$userId');
        if (ownsUnscoped) {
          await prefs.remove(_kHasPinSetKey);
        }
      }
    } catch (_) {}
    try {
      E2eeService.instance.clearSession();
      GroupE2eeService.instance.clearSession();
      GroupKeyDistributionService.instance.clearSession();
      TurnCredentialsService.clearCache();
      ChatRepository.clearAllSessionCaches();
      try {
        await ProtocolV2Service.instance.closeSession();
      } catch (e) {
        debugPrint(
          '[AuthRepo] Penutupan v2 signOut belum terkonfirmasi, '
          'handle terkarantina+retry latar: $e',
        );
      }
      await DeviceIdentityService.rotateDeviceId();
      await VideoPlaybackLifecycleService.instance.sweepAllVideoCaches();
      await LocalMessageDatabase.instance.clearAll();
    } catch (_) {}

    if (SupabaseService.isInitialized) {
      await _supabaseService.client.auth.signOut();
    }
  }

  /// Menghapus akun pengguna secara permanen dengan re-autentikasi kata sandi.
  Future<void> deleteAccount({required String password}) =>
      deleteAccountWithVerification(password: password);

  /// Menghapus akun pengguna secara permanen dari server melalui Edge Function
  /// `delete-account` (wajib re-autentikasi kata sandi atau Google ID Token segar,
  /// mendukung jalur akun tersuspensi), lalu membersihkan tuntas seluruh PIN,
  /// kunci privat E2EE, brankas lokal, cache media, & sesi perangkat.
  Future<void> deleteAccountWithVerification({
    String? password,
    String? googleIdToken,
    bool suspendedDeletion = false,
    String? identifier,
    String? userId,
  }) async {
    final cleanPassword = password ?? '';
    final cleanGoogleToken = googleIdToken?.trim() ?? '';
    if (cleanPassword.isEmpty && cleanGoogleToken.isEmpty) {
      throw ArgumentError(
        'password atau googleIdToken wajib diisi untuk menghapus akun.',
      );
    }

    final effectiveUserId = userId ?? _supabaseService.currentUserId;
    final body = <String, dynamic>{
      if (cleanPassword.isNotEmpty) 'password': cleanPassword,
      if (cleanGoogleToken.isNotEmpty) 'googleIdToken': cleanGoogleToken,
      if (suspendedDeletion) 'suspendedDeletion': true,
      if (identifier != null && identifier.trim().isNotEmpty)
        'identifier': identifier.trim(),
    };

    final FunctionResponse res;
    try {
      res = await _supabaseService.client.functions.invoke(
        'delete-account',
        body: body,
      );
    } on FunctionException catch (e) {
      final details = e.details;
      if (details is Map) {
        final code = details['code']?.toString().trim() ?? 'DELETE_FAILED';
        final errMsg = details['error']?.toString().trim() ??
            e.reasonPhrase ??
            'Gagal menghapus akun di server.';
        throw Exception('$code: $errMsg');
      }
      throw Exception(
        'DELETE_FAILED: ${details?.toString() ?? e.reasonPhrase ?? 'Gagal menghapus akun di server.'}',
      );
    }

    if (res.status < 200 || res.status >= 300) {
      final data = res.data;
      if (data is Map) {
        final code = data['code']?.toString().trim() ?? 'DELETE_FAILED';
        final errMsg = data['error']?.toString().trim() ??
            'Gagal menghapus akun di server.';
        throw Exception('$code: $errMsg');
      }
      throw Exception(
        'DELETE_FAILED: Gagal menghapus akun di server (${res.status}).',
      );
    }

    if (res.data is Map && (res.data as Map)['deleted'] != true) {
      final data = res.data as Map;
      final code = data['code']?.toString().trim() ?? 'DELETE_FAILED';
      final errMsg = data['error']?.toString().trim() ??
          'Konfirmasi penghapusan akun dari server tidak valid.';
      throw Exception('$code: $errMsg');
    }

    await _performCompleteLocalAccountWipe(effectiveUserId);
  }

  @visibleForTesting
  Future<void> performCompleteLocalAccountWipeForTest(
    String? userId, {
    Future<void> Function(String uid)? wipeV2Override,
    Future<int> Function(String uid)? clearMediaCacheOverride,
    Future<VaultWipeResult> Function(String uid)? wipeVaultOverride,
    Future<void> Function()? clearMessageDbOverride,
    Future<void> Function()? signOutOverride,
  }) =>
      _performCompleteLocalAccountWipe(
        userId,
        wipeV2Override: wipeV2Override,
        clearMediaCacheOverride: clearMediaCacheOverride,
        wipeVaultOverride: wipeVaultOverride,
        clearMessageDbOverride: clearMessageDbOverride,
        signOutOverride: signOutOverride,
      );

  /// Pembersihan lokal tuntas pasca penghapusan akun sukses (HA-08).
  /// Tiap komponen diisolasi agar kegagalan satu subsistem tidak menghentikan
  /// pemusnahan kunci/data subsistem lainnya maupun `signOut()`, namun seluruh
  /// kegagalan dikumpulkan dan dilempar sebagai [LocalAccountWipeIncompleteException].
  Future<void> _performCompleteLocalAccountWipe(
    String? userId, {
    Future<void> Function(String uid)? wipeV2Override,
    Future<int> Function(String uid)? clearMediaCacheOverride,
    Future<VaultWipeResult> Function(String uid)? wipeVaultOverride,
    Future<void> Function()? clearMessageDbOverride,
    Future<void> Function()? signOutOverride,
  }) async {
    const secureKeysToDelete = <String>[
      'pin_hash',
      'duress_pin_hash',
      'decoy_pin_hash',
      'pin_attempts',
      'pin_locked_until',
      'last_unlock_mode',
      'last_unlock_was_duress',
      'mekaar_vault_failed_attempts',
      'mekaar_vault_locked_until',
      '2fa_verified_session',
    ];
    await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
    final failedSteps = <String>[];
    final cleanUserId = userId?.trim();
    if (cleanUserId == null || cleanUserId.isEmpty) {
      debugPrint(
        'DeleteAccount wipe WARN: userId kosong — melewatkan wipe kunci/brankas/cache unscoped (fail-closed T-7).',
      );
      failedSteps.add('userId_kosong');
      E2eeService.instance.clearSession();
      GroupE2eeService.instance.clearSession();
      try {
        GroupKeyDistributionService.instance.clearSession();
        TurnCredentialsService.clearCache();
        ChatRepository.clearAllSessionCaches();
        try {
          await ProtocolV2Service.instance.closeSession();
        } catch (e) {
          failedSteps.add('v2_close_unconfirmed:$e');
        }
        await DeviceIdentityService.rotateDeviceId();
        if (clearMessageDbOverride != null) {
          await clearMessageDbOverride();
        } else {
          await LocalMessageDatabase.instance.clearAll();
        }
      } catch (e) {
        failedSteps.add('cleanup_kosong:$e');
      }
      try {
        await SosTeardownCoordinator.instance.teardownOnSessionExit(
          reason: 'delete_account_empty_uid',
          expectedUserId: cleanUserId,
          rethrowOnError: true,
        );
      } catch (e) {
        failedSteps.add('sos_teardown:$e');
      }
      try {
        if (signOutOverride != null) {
          await signOutOverride();
        } else if (SupabaseService.isInitialized) {
          await _supabaseService.client.auth.signOut();
        }
      } catch (e) {
        failedSteps.add('sign_out:$e');
      }
      throw LocalAccountWipeIncompleteException(failedSteps);
    }

    try {
      await save2faVerified(false, userId: cleanUserId);
    } catch (e) {
      failedSteps.add('2fa_clear:$e');
    }
    for (final scopedBase in const [
      'pin_hash',
      'duress_pin_hash',
      'decoy_pin_hash',
      'pin_attempts',
      'pin_locked_until',
      'last_unlock_mode',
      'last_unlock_was_duress',
    ]) {
      try {
        await _secureStorage
            .delete(key: _scopedKey(scopedBase, cleanUserId))
            .timeout(const Duration(seconds: 1));
      } catch (e) {
        failedSteps.add('secure_scoped_$scopedBase:$e');
      }
    }

    SharedPreferences? prefs;
    var ownsUnscoped = false;
    try {
      prefs = await SharedPreferences.getInstance();
      ownsUnscoped = await _ownsUnscopedLegacyMaterial(
        prefs: prefs,
        userId: cleanUserId,
      );
    } catch (e) {
      ownsUnscoped = false;
      failedSteps.add('prefs_ownership:$e');
    }

    if (ownsUnscoped) {
      for (final key in secureKeysToDelete) {
        try {
          await _secureStorage
              .delete(key: key)
              .timeout(const Duration(seconds: 1));
        } catch (e) {
          failedSteps.add('secure_legacy_$key:$e');
          debugPrint('DeleteAccount wipe secure key ($key) warning: $e');
        }
      }
    }

    try {
      await E2eeService.instance.deleteLocalKeyForUser(cleanUserId);
    } catch (e) {
      failedSteps.add('e2ee_v1_key:$e');
      debugPrint('DeleteAccount wipe X25519 key warning: $e');
      E2eeService.instance.clearSession();
    }

    try {
      await GroupE2eeService.instance.deleteLocalIdentity(userId: cleanUserId);
    } catch (e) {
      failedSteps.add('group_e2ee_identity:$e');
      debugPrint('DeleteAccount wipe Ed25519 seed warning: $e');
      GroupE2eeService.instance.clearSession();
    }

    try {
      if (wipeV2Override != null) {
        await wipeV2Override(cleanUserId);
      } else {
        await ProtocolV2Service.instance.wipeLocalAccountData(cleanUserId);
      }
    } catch (e) {
      failedSteps.add('protocol_v2:$e');
      debugPrint('DeleteAccount wipe Protocol v2 warning: $e');
    }

    try {
      await E2eeKeyTrustService.instance.clearForOwner(cleanUserId);
    } catch (e) {
      failedSteps.add('key_trust:$e');
      debugPrint('DeleteAccount wipe key trust warning: $e');
    }

    try {
      GroupKeyDistributionService.instance.clearSession();
      TurnCredentialsService.clearCache();
      ChatRepository.clearAllSessionCaches();
      await DeviceIdentityService.rotateDeviceId();
    } catch (e) {
      failedSteps.add('session_rotate:$e');
    }

    try {
      if (clearMessageDbOverride != null) {
        await clearMessageDbOverride();
      } else {
        await LocalMessageDatabase.instance.clearAll();
      }
    } catch (e) {
      failedSteps.add('message_db:$e');
      debugPrint('DeleteAccount wipe LocalMessageDatabase warning: $e');
    }

    try {
      final wipeResult = wipeVaultOverride != null
          ? await wipeVaultOverride(cleanUserId)
          : await LocalVaultDatabase.instance.wipeAllSpaces(
              userId: cleanUserId,
            );
      if (!wipeResult.complete) {
        failedSteps.add(
          'vault_incomplete(failedPaths=${wipeResult.failedPaths},secretsWipeFailed=${wipeResult.secretsWipeFailed})',
        );
        debugPrint(
          'DeleteAccount wipe Vault parsial: failedPaths=${wipeResult.failedPaths}, secretsWipeFailed=${wipeResult.secretsWipeFailed}',
        );
      }
    } catch (e) {
      failedSteps.add('vault_db:$e');
      debugPrint('DeleteAccount wipe LocalVaultDatabase warning: $e');
    }

    try {
      await DatabaseKeyService.instance.wipeScopedSecretsForUser(cleanUserId);
    } catch (e) {
      failedSteps.add('vault_secrets:$e');
      debugPrint('DeleteAccount wipeScopedSecretsForUser warning: $e');
    }

    try {
      if (clearMediaCacheOverride != null) {
        await clearMediaCacheOverride(cleanUserId);
      } else {
        await LocalStorageUsageService().clearMediaCache(accountId: cleanUserId);
      }
    } catch (e) {
      failedSteps.add('media_cache:$e');
      debugPrint('DeleteAccount wipe media cache warning: $e');
    }

    try {
      prefs ??= await SharedPreferences.getInstance();
      await prefs.remove('$_kProfileCachePrefix$cleanUserId');
      await prefs.remove('$_kHasPinSetPrefix$cleanUserId');
      await prefs.remove(
        '${DatabaseKeyService.legacyVaultPinLockPrefKey}_$cleanUserId',
      );
      if (ownsUnscoped) {
        await prefs.remove(_kHasPinSetKey);
        await prefs.remove('mekaar_vault_active_slots_list');
        await prefs.remove(DatabaseKeyService.legacyVaultPinLockPrefKey);
      }
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith('e2ee_key_trust_${cleanUserId}_') ||
            key.startsWith('pinned_rooms_${cleanUserId}_') ||
            (ownsUnscoped &&
                (key.startsWith('pr_v2_') ||
                    key.startsWith('screen_protection_room_') ||
                    key.startsWith('mekaar_vault_slot_name_') ||
                    key.startsWith('pin_lock_')))) {
          await prefs.remove(key);
        }
      }
    } catch (e) {
      failedSteps.add('shared_prefs:$e');
      debugPrint('DeleteAccount wipe SharedPreferences warning: $e');
    }

    try {
      await SosTeardownCoordinator.instance.teardownOnSessionExit(
        reason: 'delete_account_wipe',
        expectedUserId: cleanUserId,
        rethrowOnError: true,
      );
    } catch (e) {
      failedSteps.add('sos_teardown:$e');
      debugPrint('DeleteAccount sos teardown warning: $e');
    }

    try {
      if (signOutOverride != null) {
        await signOutOverride();
      } else if (SupabaseService.isInitialized) {
        await _supabaseService.client.auth.signOut();
      }
    } catch (e) {
      failedSteps.add('sign_out:$e');
      debugPrint('DeleteAccount signOut warning: $e');
    }

    if (failedSteps.isNotEmpty) {
      throw LocalAccountWipeIncompleteException(failedSteps);
    }
  }

  static const _kProfileCachePrefix = 'cached_profile_';
  static const _kHasPinSetPrefix = 'has_pin_set_';
  static const _kHasPinSetKey = 'has_pin_set';
  static const _kLastLocalAuthUserKey = 'last_local_auth_user_id';
  static const _kLegacyMigrationStatusKey = 'legacy_vault_migration_status';
  static const _kLegacyQuarantinePrefix = 'legacy_quarantine__';
  static const _kLegacyQuarantineProvenanceKey =
      'legacy_quarantine_provenance_v1';

  String _scopedKey(String baseKey, [String? userId]) {
    final uid = userId ?? _supabaseService.currentUserId;
    if (uid != null && uid.isNotEmpty) {
      return '${baseKey}_$uid';
    }
    return baseKey;
  }

  /// Membaca kunci secure storage terikat akun; key legacy tanpa scope hanya
  /// boleh dibaca bila terbukti milik akun yang sama (allowlist, PM-09).
  Future<String?> _readScopedSecureKey(
    String baseKey, {
    String? userId,
    Duration timeout = const Duration(seconds: 1),
  }) async {
    final uid = userId ?? _supabaseService.currentUserId;
    if (uid != null && uid.isNotEmpty) {
      final scopedVal = await _secureStorage
          .read(key: _scopedKey(baseKey, uid))
          .timeout(timeout);
      if (scopedVal != null && scopedVal.isNotEmpty) {
        return scopedVal;
      }
      try {
        final prefs = await SharedPreferences.getInstance();
        final lastOwner = prefs.getString(_kLastLocalAuthUserKey);
        if (lastOwner == null || lastOwner.isEmpty || lastOwner != uid) {
          return null;
        }
      } catch (_) {
        return null;
      }
      return _secureStorage.read(key: baseKey).timeout(timeout);
    }
    return null;
  }

  Future<void> _writeLegacyMigrationStatus(
    SharedPreferences prefs,
    String status,
  ) async {
    await prefs.setString(_kLegacyMigrationStatusKey, status);
  }

  /// Menghapus atau memigrasikan residu PIN, mode buka kunci, brankas, & cache
  /// sesi lama dengan pembuktian kepemilikan 3-keadaan & karantina utuh (PM-09, T-E3-3, T-E3-4, B-5, B-6).
  ///
  /// Status migrasi legacy (`legacy_vault_migration_status`) terpisah dari penanda
  /// login terakhir (`last_local_auth_user_id`). Selama material legacy atau karantina
  /// masih ada, login berikutnya mengevaluasi ulang kepemilikan secara idempoten;
  /// pada `conflict`/`unknown`, material dikarantina utuh tanpa dihapus atau ditimpa.
  Future<void> clearStaleLocalStateIfUserChanged(
    String newUserId, {
    bool isExistingColdSession = false,
  }) async {
    if (newUserId.isEmpty) return;
    // Ganti akun: karantina engine user lama sinkron sebelum await
    // apa pun di jalur login ini (C7).
    ProtocolV2Service.instance.bindActiveSessionUser(newUserId);
    const legacySecureKeys = <String>[
      'pin_hash',
      'duress_pin_hash',
      'decoy_pin_hash',
      'last_unlock_mode',
      'last_unlock_was_duress',
      'pin_attempts',
      'pin_locked_until',
      'mekaar_vault_failed_attempts',
      'mekaar_vault_locked_until',
      '2fa_verified_session',
    ];

    try {
      final prefs = await SharedPreferences.getInstance();
      final prevUserId = prefs.getString(_kLastLocalAuthUserKey);

      // 1. Jika akun berganti, bersihkan sesi runtime & cache akun sebelumnya
      //    tanpa pernah membuang material karantina legacy.
      if (prevUserId != null &&
          prevUserId.isNotEmpty &&
          prevUserId != newUserId) {
        for (final prevScoped in [
          _scopedKey('last_unlock_mode', prevUserId),
          _scopedKey('last_unlock_was_duress', prevUserId),
          _scopedKey('2fa_verified_session', prevUserId),
        ]) {
          try {
            await _secureStorage
                .delete(key: prevScoped)
                .timeout(const Duration(seconds: 1));
          } catch (_) {}
        }
        E2eeService.instance.clearSession();
        GroupE2eeService.instance.clearSession();
        GroupKeyDistributionService.instance.clearSession();
        try {
          await SosTeardownCoordinator.instance.teardownOnSessionExit(
            reason: 'user_changed',
            expectedUserId: prevUserId,
          );
        } catch (_) {}
        try {
          await LocalMessageDatabase.instance.clearAll();
        } catch (_) {}
        try {
          await LocalVaultDatabase.instance.close();
        } catch (_) {}
        try {
          await DatabaseKeyService.instance.clearLegacyPinlessVaultUnlock(
            userId: prevUserId,
          );
          await DatabaseKeyService.instance.lockVault();
        } catch (_) {}
        await prefs.remove(_kHasPinSetKey);
      }

      // 2. Evaluasi & tangani material legacy/karantina secara idempoten selama belum 'migrated'
      final currentLegacyStatus = prefs.getString(_kLegacyMigrationStatusKey);
      if (currentLegacyStatus != 'migrated') {
        final hasLegacy = await _hasAnyLegacyOrQuarantinedMaterial(
          prefs: prefs,
          legacySecureKeys: legacySecureKeys,
        );
        if (!hasLegacy) {
          await prefs.remove(_kLegacyQuarantineProvenanceKey);
          await _writeLegacyMigrationStatus(prefs, 'migrated');
        } else {
          final hasQuarantined = await _hasQuarantinedLegacyMaterial(
            prefs: prefs,
            legacySecureKeys: legacySecureKeys,
          );

          final LegacyOwnershipProof proof;
          if (hasQuarantined) {
            // T-3: Hanya coba ulang snapshot bila sebelumnya memang tercatat
            // gagal pindai (`scan_ok: false`) oleh pemilik sesi itu (B-6 recovery).
            // Karantina pra-ada tanpa snapshot (`raw == null`) TIDAK pernah
            // disintesis ulang sesudah karantina.
            if (_hasRetryableFailedProvenanceSnapshot(
              prefs: prefs,
              userId: newUserId,
            )) {
              await _captureFrozenProvenanceIfAbsent(prefs: prefs);
            }
            proof = _evaluateQuarantinedOwnershipFromSnapshot(
              prefs: prefs,
              userId: newUserId,
            );
          } else {
            proof = await _evaluateLegacyOwnershipProof(
              prefs: prefs,
              userId: newUserId,
              isExistingColdSession: isExistingColdSession,
            );
          }

          if (proof == LegacyOwnershipProof.proven) {
            final migratedClean = await _migrateLegacyAndQuarantinedToUser(
              prefs: prefs,
              userId: newUserId,
              legacySecureKeys: legacySecureKeys,
            );
            if (migratedClean) {
              await prefs.remove(_kLegacyQuarantineProvenanceKey);
            }
            await _writeLegacyMigrationStatus(
              prefs,
              migratedClean ? 'migrated' : 'quarantined',
            );
          } else {
            // conflict atau unknown -> bekukan provenance hanya saat transisi awal
            // ke karantina (!hasQuarantined), jangan sintesis untuk karantina pra-ada.
            if (!hasQuarantined) {
              await _captureFrozenProvenanceIfAbsent(prefs: prefs);
            }
            final quarantinedClean = await _quarantineAllActiveLegacyMaterial(
              prefs: prefs,
              legacySecureKeys: legacySecureKeys,
            );
            await _writeLegacyMigrationStatus(
              prefs,
              quarantinedClean ? 'quarantined' : 'pending',
            );
          }
        }
      }

      await prefs.setString(_kLastLocalAuthUserKey, newUserId);
    } catch (_) {}
  }

  Future<bool> _hasAnyLegacyOrQuarantinedMaterial({
    required SharedPreferences prefs,
    required List<String> legacySecureKeys,
  }) async {
    if (prefs.containsKey(_kHasPinSetKey) ||
        prefs.containsKey('$_kLegacyQuarantinePrefix$_kHasPinSetKey') ||
        prefs.containsKey(DatabaseKeyService.legacyVaultPinLockPrefKey) ||
        prefs.containsKey(
          '$_kLegacyQuarantinePrefix${DatabaseKeyService.legacyVaultPinLockPrefKey}',
        )) {
      return true;
    }

    for (final base in legacySecureKeys) {
      try {
        final v = await _secureStorage.read(key: base).timeout(const Duration(seconds: 1));
        if (v != null && v.isNotEmpty) return true;
        final qv = await _secureStorage
            .read(key: '$_kLegacyQuarantinePrefix$base')
            .timeout(const Duration(seconds: 1));
        if (qv != null && qv.isNotEmpty) return true;
      } catch (_) {
        return true;
      }
    }

    try {
      if (await DatabaseKeyService.instance.hasAnyUnscopedOrQuarantinedVaultSecrets()) {
        return true;
      }
    } catch (_) {
      return true;
    }

    try {
      if (await LocalVaultDatabase.instance.hasAnyUnscopedOrQuarantinedLegacyVault()) {
        return true;
      }
    } on MissingPluginException {
      // Abaikan di lingkungan unit test tanpa channel filesystem plugin
    } catch (_) {
      return true;
    }

    return false;
  }

  Future<bool> _hasQuarantinedLegacyMaterial({
    required SharedPreferences prefs,
    required List<String> legacySecureKeys,
  }) async {
    if (prefs.containsKey('$_kLegacyQuarantinePrefix$_kHasPinSetKey') ||
        prefs.containsKey(
          '$_kLegacyQuarantinePrefix${DatabaseKeyService.legacyVaultPinLockPrefKey}',
        )) {
      return true;
    }
    for (final base in legacySecureKeys) {
      try {
        final qv = await _secureStorage
            .read(key: '$_kLegacyQuarantinePrefix$base')
            .timeout(const Duration(seconds: 1));
        if (qv != null && qv.isNotEmpty) return true;
      } catch (_) {
        return true;
      }
    }
    try {
      for (final base in const [
        DatabaseKeyService.legacyPinlessVaultStorageKey,
        'sqlcipher_vault_master_salt_v2',
        'sqlcipher_vault_guest_salt_v2',
        'sqlcipher_vault_duress_salt_v2',
      ]) {
        final qv = await _secureStorage
            .read(key: '$_kLegacyQuarantinePrefix$base')
            .timeout(const Duration(seconds: 1));
        if (qv != null && qv.isNotEmpty) return true;
      }
    } catch (_) {
      return true;
    }
    try {
      if (await LocalVaultDatabase.instance.hasQuarantinedLegacyVault()) {
        return true;
      }
    } on MissingPluginException {
      // Abaikan ketiadaan channel path_provider/sqflite di lingkungan unit test headless
    } catch (_) {
      return true;
    }
    return false;
  }

  Future<bool> _migrateLegacyAndQuarantinedToUser({
    required SharedPreferences prefs,
    required String userId,
    required List<String> legacySecureKeys,
  }) async {
    var allClean = true;

    for (final base in legacySecureKeys) {
      for (final srcKey in <String>['$_kLegacyQuarantinePrefix$base', base]) {
        try {
          final srcVal = await _secureStorage
              .read(key: srcKey)
              .timeout(const Duration(seconds: 1));
          if (srcVal == null || srcVal.isEmpty) continue;

          final scopedKey = _scopedKey(base, userId);
          final existingScoped = await _secureStorage
              .read(key: scopedKey)
              .timeout(const Duration(seconds: 1));
          if (existingScoped != null && existingScoped.isNotEmpty) {
            // T-3 (c): Konflik nilai tujuan berbeda -> sumber dipertahankan utuh & status tidak maju
            if (existingScoped != srcVal) {
              allClean = false;
              continue;
            }
          } else {
            await _secureStorage
                .write(key: scopedKey, value: srcVal)
                .timeout(const Duration(seconds: 1));
          }
          // T-3 (d): Verifikasi pasca-kondisi pembacaan nilai persis sebelum menghapus sumber
          final verifyScoped = await _secureStorage
              .read(key: scopedKey)
              .timeout(const Duration(seconds: 1));
          if (verifyScoped != srcVal) {
            allClean = false;
            continue;
          }
          await _secureStorage
              .delete(key: srcKey)
              .timeout(const Duration(seconds: 1));
        } catch (_) {
          allClean = false;
        }
      }
    }

    for (final srcPref in <String>['$_kLegacyQuarantinePrefix$_kHasPinSetKey', _kHasPinSetKey]) {
      if (prefs.containsKey(srcPref)) {
        if (!prefs.containsKey('$_kHasPinSetPrefix$userId')) {
          final legacyHasPin = prefs.getBool(srcPref);
          if (legacyHasPin != null) {
            await prefs.setBool('$_kHasPinSetPrefix$userId', legacyHasPin);
          }
        }
        await prefs.remove(srcPref);
      }
    }

    // Preferensi saklar Kunci PIN Brankas legacy: hapus-saja, jangan dimigrasi ke per-UID.
    for (final srcPref in <String>[
      '$_kLegacyQuarantinePrefix${DatabaseKeyService.legacyVaultPinLockPrefKey}',
      DatabaseKeyService.legacyVaultPinLockPrefKey,
      '${DatabaseKeyService.legacyVaultPinLockPrefKey}_$userId',
    ]) {
      if (prefs.containsKey(srcPref)) {
        await prefs.remove(srcPref);
      }
    }

    try {
      final keyRes =
          await DatabaseKeyService.instance.migrateLegacyVaultSecretsToUser(userId);
      if (!keyRes.complete) allClean = false;
    } catch (_) {
      allClean = false;
    }

    try {
      final vaultRes = await LocalVaultDatabase.instance
          .migrateLegacyVaultForVerifiedOwner(userId);
      if (!vaultRes.complete) allClean = false;
    } on MissingPluginException {
      // Penilaian fail-closed telah dilakukan sebelum migrasi; ketiadaan kanal FS hanya dilewati saat klaim kriptografis
      allClean = false;
    } catch (_) {
      allClean = false;
    }

    return allClean;
  }

  Future<bool> _quarantineAllActiveLegacyMaterial({
    required SharedPreferences prefs,
    required List<String> legacySecureKeys,
  }) async {
    var allClean = true;

    for (final key in legacySecureKeys) {
      final quarantineKey = '$_kLegacyQuarantinePrefix$key';
      try {
        final legacyVal = await _secureStorage
            .read(key: key)
            .timeout(const Duration(seconds: 1));
        if (legacyVal == null || legacyVal.isEmpty) continue;
        final existingQuarantine = await _secureStorage
            .read(key: quarantineKey)
            .timeout(const Duration(seconds: 1));
        if (existingQuarantine != null && existingQuarantine.isNotEmpty) {
          if (existingQuarantine != legacyVal) {
            allClean = false;
            continue;
          }
        } else {
          await _secureStorage
              .write(key: quarantineKey, value: legacyVal)
              .timeout(const Duration(seconds: 1));
        }
        final verify = await _secureStorage
            .read(key: quarantineKey)
            .timeout(const Duration(seconds: 1));
        if (verify != legacyVal) {
          allClean = false;
          continue;
        }
        await _secureStorage.delete(key: key).timeout(const Duration(seconds: 1));
      } catch (_) {
        allClean = false;
      }
    }

    if (prefs.containsKey(_kHasPinSetKey)) {
      final val = prefs.getBool(_kHasPinSetKey);
      if (val != null && !prefs.containsKey('$_kLegacyQuarantinePrefix$_kHasPinSetKey')) {
        await prefs.setBool('$_kLegacyQuarantinePrefix$_kHasPinSetKey', val);
      }
      await prefs.remove(_kHasPinSetKey);
    }

    // Preferensi saklar Kunci PIN Brankas legacy: hapus-saja, jangan dikarantina.
    if (prefs.containsKey(DatabaseKeyService.legacyVaultPinLockPrefKey)) {
      await prefs.remove(DatabaseKeyService.legacyVaultPinLockPrefKey);
    }
    if (prefs.containsKey(
      '$_kLegacyQuarantinePrefix${DatabaseKeyService.legacyVaultPinLockPrefKey}',
    )) {
      await prefs.remove(
        '$_kLegacyQuarantinePrefix${DatabaseKeyService.legacyVaultPinLockPrefKey}',
      );
    }

    try {
      final keyRes = await DatabaseKeyService.instance.quarantineUnscopedLegacyVaultSecrets();
      if (!keyRes.complete) allClean = false;
    } catch (_) {
      allClean = false;
    }

    try {
      final vaultRes = await LocalVaultDatabase.instance.quarantineLegacyVault();
      if (!vaultRes.complete) allClean = false;
    } on MissingPluginException {
      allClean = false;
    } catch (_) {
      allClean = false;
    }

    return allClean;
  }

  bool _hasRetryableFailedProvenanceSnapshot({
    required SharedPreferences prefs,
    required String userId,
  }) {
    final raw = prefs.getString(_kLegacyQuarantineProvenanceKey);
    if (raw == null || raw.isEmpty) return false;
    try {
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return false;
      if (map['scan_ok'] != false) return false;
      final lastOwner = prefs.getString(_kLastLocalAuthUserKey)?.trim();
      return lastOwner == userId;
    } catch (_) {
      return false;
    }
  }

  /// Membekukan bukti kepemilikan pra-karantina secara immutable tepat saat karantina
  /// pertama kali dibuat agar aktivitas akun B sesudahnya tidak mencemari evaluasi (T-3a).
  Future<void> _captureFrozenProvenanceIfAbsent({
    required SharedPreferences prefs,
  }) async {
    final existingRaw = prefs.getString(_kLegacyQuarantineProvenanceKey);
    if (existingRaw != null && existingRaw.isNotEmpty) {
      try {
        final existing = jsonDecode(existingRaw);
        if (existing is Map<String, dynamic> && existing['scan_ok'] == true) {
          return;
        }
      } catch (_) {}
    }

    final strongOwners = <String>{};
    var scanOk = true;

    try {
      final allSecure = await (secureReadAllForTest != null
          ? secureReadAllForTest!()
          : _secureStorage.readAll().timeout(const Duration(seconds: 1)));

      for (final entry in allSecure.entries) {
        if (entry.value.isEmpty) continue;
        for (final prefix in const [
          'e2ee_identity_private_v1_',
          'e2ee_ed25519_identity_seed_v1_',
          'pin_hash_',
        ]) {
          if (entry.key.startsWith(prefix)) {
            final owner = entry.key.substring(prefix.length);
            if (owner.isNotEmpty) strongOwners.add(owner);
          }
        }
      }
      strongOwners.addAll(
        DatabaseKeyService.extractOtherScopedSecretOwners(allSecure.keys, ''),
      );
    } catch (_) {
      scanOk = false;
    }

    try {
      final fsOwners = await LocalVaultDatabase.instance.listScopedVaultOwnerIds();
      strongOwners.addAll(fsOwners.where((o) => o.isNotEmpty));
    } catch (_) {
      scanOk = false;
    }

    final payload = jsonEncode(<String, dynamic>{
      'scan_ok': scanOk,
      'strong_owners': strongOwners.toList()..sort(),
      'frozen_at': DateTime.now().toUtc().toIso8601String(),
    });
    await prefs.setString(_kLegacyQuarantineProvenanceKey, payload);
  }

  LegacyOwnershipProof _evaluateQuarantinedOwnershipFromSnapshot({
    required SharedPreferences prefs,
    required String userId,
  }) {
    final raw = prefs.getString(_kLegacyQuarantineProvenanceKey);
    if (raw == null || raw.isEmpty) return LegacyOwnershipProof.unknown;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (map['scan_ok'] != true) return LegacyOwnershipProof.unknown;
      final ownersRaw = map['strong_owners'];
      if (ownersRaw is! List) return LegacyOwnershipProof.unknown;
      final owners = ownersRaw.whereType<String>().toSet();
      final safeUid = LocalVaultDatabase.sanitizeUserId(userId) ?? userId;
      if (owners.length == 1 &&
          (owners.contains(userId) || owners.contains(safeUid))) {
        return LegacyOwnershipProof.proven;
      }
      if (owners.isNotEmpty &&
          !owners.contains(userId) &&
          !owners.contains(safeUid)) {
        return LegacyOwnershipProof.conflict;
      }
      return LegacyOwnershipProof.unknown;
    } catch (_) {
      return LegacyOwnershipProof.unknown;
    }
  }

  Future<LegacyOwnershipProof> _evaluateLegacyOwnershipProof({
    required SharedPreferences prefs,
    required String userId,
    required bool isExistingColdSession,
    bool allowMissingVaultPluginForActiveOwner = false,
  }) async {
    // Cache profil/has_pin saja (tanpa identitas E2EE / PIN lokal / cold session)
    // bukan bukti kepemilikan tunggal material kriptografis (B-6).
    var hasStrongProofForUser = isExistingColdSession;
    final safeTargetUid = LocalVaultDatabase.sanitizeUserId(userId) ?? userId;

    // 1. Pindai seluruh SharedPreferences per-UID
    const prefsPrefixes = <String>[
      _kProfileCachePrefix,
      _kHasPinSetPrefix,
      '${DatabaseKeyService.legacyVaultPinLockPrefKey}_',
      'last_seen_security_event_',
      'local_security_event_markers_',
    ];
    for (final k in prefs.getKeys()) {
      for (final prefix in prefsPrefixes) {
        if (k.startsWith(prefix)) {
          final other = k.substring(prefix.length);
          if (other.isNotEmpty && other != userId && other != safeTargetUid) {
            return LegacyOwnershipProof.conflict;
          }
        }
      }
      for (final multiPrefix in const ['pinned_rooms_', 'e2ee_key_trust_']) {
        if (k.startsWith(multiPrefix)) {
          final rest = k.substring(multiPrefix.length);
          if (!rest.startsWith('${userId}_') && !rest.startsWith('${safeTargetUid}_')) {
            return LegacyOwnershipProof.conflict;
          }
        }
      }
    }

    // 2. Pindai seluruh FlutterSecureStorage ter-scope (fail-closed -> unknown pada error/timeout)
    final Map<String, String> allSecure;
    try {
      allSecure = await (secureReadAllForTest != null
          ? secureReadAllForTest!()
          : _secureStorage.readAll().timeout(const Duration(seconds: 1)));
    } catch (_) {
      return LegacyOwnershipProof.unknown;
    }

    const authScopedPrefixes = <String>[
      'e2ee_identity_private_v1_',
      'e2ee_ed25519_identity_seed_v1_',
      'pin_hash_',
      'duress_pin_hash_',
      'decoy_pin_hash_',
      'last_unlock_mode_',
      'last_unlock_was_duress_',
      'pin_attempts_',
      'pin_locked_until_',
      'mekaar_vault_failed_attempts_',
      'mekaar_vault_locked_until_',
      '2fa_verified_session_',
    ];

    for (final key in allSecure.keys) {
      for (final prefix in authScopedPrefixes) {
        if (key.startsWith(prefix)) {
          final owner = key.substring(prefix.length);
          if (owner.isNotEmpty && owner != userId && owner != safeTargetUid) {
            return LegacyOwnershipProof.conflict;
          }
          if ((owner == userId || owner == safeTargetUid) &&
              (prefix == 'e2ee_identity_private_v1_' ||
                  prefix == 'e2ee_ed25519_identity_seed_v1_' ||
                  prefix == 'pin_hash_') &&
              (allSecure[key]?.isNotEmpty ?? false)) {
            hasStrongProofForUser = true;
          }
        }
      }
    }

    final otherVaultSecretOwners = DatabaseKeyService.extractOtherScopedSecretOwners(
      allSecure.keys,
      userId,
    );
    if (otherVaultSecretOwners.isNotEmpty) {
      return LegacyOwnershipProof.conflict;
    }

    // 3. Pindai direktori DB SQLCipher & vault_files/<uid>/ ter-scope
    try {
      final fsOwners = await LocalVaultDatabase.instance.listScopedVaultOwnerIds();
      for (final owner in fsOwners) {
        if (owner != userId && owner != safeTargetUid) {
          return LegacyOwnershipProof.conflict;
        }
        if (owner == userId || owner == safeTargetUid) {
          hasStrongProofForUser = true;
        }
      }
    } on MissingPluginException {
      if (allowMissingVaultPluginForActiveOwner && isExistingColdSession) {
        return LegacyOwnershipProof.proven;
      }
      return LegacyOwnershipProof.unknown;
    } catch (_) {
      return LegacyOwnershipProof.unknown;
    }

    return hasStrongProofForUser
        ? LegacyOwnershipProof.proven
        : LegacyOwnershipProof.unknown;
  }

  /// Simpan atau hapus flag fast-cache status PIN di SharedPreferences (<1ms)
  Future<void> _setFastPinCache(String? userId, bool isSet) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (userId != null && userId.isNotEmpty) {
        await prefs.setBool('$_kHasPinSetPrefix$userId', isSet);
      }
      await prefs.setBool(_kHasPinSetKey, isSet);
    } catch (_) {}
  }

  /// Memuat profil dari disk lokal (SharedPreferences) secara offline-first (<5ms).
  Future<Profile?> getCachedProfile(String userId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString('$_kProfileCachePrefix$userId');
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final Map<String, dynamic> map = jsonDecode(jsonStr);
        return Profile.fromJson(map);
      }
    } catch (_) {}
    return null;
  }

  /// AP-08: Kolom profil aman milik sendiri (menghilangkan `legal_hold_case_ref`
  /// agar referensi kasus investigasi internal tidak bocor ke klien biasa).
  static const String _safeOwnProfileColumns =
      'id, username, email, pin_hash, pin_locked_until, duress_pin_hash, '
      'has_pin, full_name, display_name, avatar_url, bio, created_at, '
      'updated_at, last_seen_privacy, avatar_privacy, bio_privacy, '
      'read_receipts_enabled, auto_delete_default_hours, two_fa_enabled, '
      'two_fa_secret, last_login_device, last_login_at, last_seen_at, '
      'e2ee_public_key, ed25519_identity_key, e2ee_key_updated_at, fcm_token, '
      'is_suspended, suspended_at, suspension_reason, is_admin, '
      'legal_hold_active, chat_invitation_mode, group_invitation_mode, username_last_changed_at, '
      'last_security_event';

  /// Menyimpan profil pengguna ke disk lokal untuk startup cepat dan akses offline.
  /// Bidang kredensial sensitif & referensi kasus internal dilucuti (K-04, AP-08).
  Future<void> cacheProfile(Profile profile) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final safeProfileMap = Map<String, dynamic>.from(profile.toJson())
        ..['pin_hash'] = ''
        ..remove('duress_pin_hash')
        ..remove('two_fa_secret')
        ..remove('e2ee_key_backup')
        ..remove('legal_hold_case_ref');
      await prefs.setString(
        '$_kProfileCachePrefix${profile.id}',
        jsonEncode(safeProfileMap),
      );
      if (profile.pinHash.isNotEmpty) {
        unawaited(_setFastPinCache(profile.id, true));
      }
    } catch (_) {}
  }

  // Get current user profile from database with automatic local caching & fallback
  Future<Profile?> getProfile({bool allowCacheFallback = true}) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return null;

    try {
      final response = await _supabaseService.client
          .from('profiles')
          .select(_safeOwnProfileColumns)
          .eq('id', userId)
          .single();
      final profile = Profile.fromJson(response);
      unawaited(cacheProfile(profile));
      return profile;
    } catch (e) {
      return allowCacheFallback ? getCachedProfile(userId) : null;
    }
  }

  // Hash PIN helper using Argon2id (offloaded to background isolate)
  Future<String> _hashPIN(String pin, {List<int>? salt}) async {
    // Generate salt if not provided
    final actualSalt =
        salt ??
        List<int>.generate(16, (i) => math.Random.secure().nextInt(256));

    return Isolate.run(() => _hashPinInIsolate(pin, actualSalt));
  }

  static Future<String> _hashPinInIsolate(String pin, List<int> salt) async {
    final argon2 = Argon2id(
      memory: 12000,
      iterations: 2,
      parallelism: 1,
      hashLength: 32,
    );
    final derivedKey = await argon2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );

    final derivedBytes = await derivedKey.extractBytes();
    final saltBase64 = base64Encode(salt);
    final hashBase64 = base64Encode(derivedBytes);
    return '$saltBase64:$hashBase64';
  }

  // Helper to extract salt from stored hash
  List<int>? _extractSalt(String storedHash) {
    final parts = storedHash.split(':');
    if (parts.length == 2) {
      try {
        return base64Decode(parts[0]);
      } catch (_) {}
    }
    return null;
  }

  // Verify account password for sensitive actions (like PIN reset)
  Future<bool> verifyPassword(String password) async {
    final user = _supabaseService.client.auth.currentUser;
    final email = user?.email;
    if (email == null) return false;
    try {
      final res = await _supabaseService.client.auth.signInWithPassword(
        email: email,
        password: password,
      );
      return res.user != null;
    } catch (_) {
      return false;
    }
  }

  // Reset PIN (hancurkan hash lokal & remote agar user bisa setup PIN baru)
  /// Memeriksa apakah kunci legacy unscoped di perangkat terbukti milik [userId] (T-7b).
  /// Fail-closed (`false`) bila pemilik tercatat berbeda, migrasi masih berstatus
  /// `quarantined`/`pending`, ada materi karantina, atau ada konflik UID lain.
  Future<bool> _ownsUnscopedLegacyMaterial({
    required SharedPreferences prefs,
    required String userId,
  }) async {
    final cleanUid = userId.trim();
    if (cleanUid.isEmpty) return false;

    final migrationStatus = prefs.getString(_kLegacyMigrationStatusKey);
    if (migrationStatus == 'quarantined' || migrationStatus == 'pending') {
      return false;
    }

    const legacyPinKeys = <String>[
      'pin_hash',
      'duress_pin_hash',
      'decoy_pin_hash',
      'last_unlock_mode',
      'last_unlock_was_duress',
    ];
    try {
      if (await _hasQuarantinedLegacyMaterial(
        prefs: prefs,
        legacySecureKeys: legacyPinKeys,
      )) {
        return false;
      }
    } catch (_) {
      return false;
    }

    final lastOwner = prefs.getString(_kLastLocalAuthUserKey)?.trim();
    if (lastOwner != null && lastOwner.isNotEmpty) {
      if (lastOwner != cleanUid) return false;
      final proof = await _evaluateLegacyOwnershipProof(
        prefs: prefs,
        userId: cleanUid,
        isExistingColdSession: true,
        allowMissingVaultPluginForActiveOwner: true,
      );
      return proof == LegacyOwnershipProof.proven;
    }

    final proof = await _evaluateLegacyOwnershipProof(
      prefs: prefs,
      userId: cleanUid,
      isExistingColdSession: false,
    );
    return proof == LegacyOwnershipProof.proven;
  }

  /// Reset PIN (hancurkan hash lokal milik sesi aktif & remote; tolak keras bila materi bukan milik UID sesi).
  Future<void> resetPIN({String? targetUserId}) async {
    final userId = _supabaseService.currentUserId?.trim();
    if (userId == null || userId.isEmpty) {
      throw Exception('User not logged in');
    }
    if (targetUserId != null &&
        targetUserId.trim().isNotEmpty &&
        targetUserId.trim() != userId) {
      throw StateError(
        'FORBIDDEN: resetPIN ditolak karena target UID bukan milik sesi aktif.',
      );
    }

    const pinKeys = <String>[
      'pin_hash',
      'duress_pin_hash',
      'decoy_pin_hash',
      'last_unlock_mode',
      'last_unlock_was_duress',
    ];

    final prefs = await SharedPreferences.getInstance();
    final lastOwner = prefs.getString(_kLastLocalAuthUserKey)?.trim();
    final ownsUnscoped = await _ownsUnscopedLegacyMaterial(
      prefs: prefs,
      userId: userId,
    );

    bool hasUnscopedPinMaterial = false;
    bool readUnscopedFailed = false;
    for (final base in const ['pin_hash', 'duress_pin_hash', 'decoy_pin_hash']) {
      try {
        final v = await _secureStorage
            .read(key: base)
            .timeout(const Duration(seconds: 1));
        if (v != null && v.trim().isNotEmpty) {
          hasUnscopedPinMaterial = true;
          break;
        }
      } catch (_) {
        readUnscopedFailed = true;
      }
    }

    String? ownScopedPin;
    try {
      ownScopedPin = await _secureStorage
          .read(key: _scopedKey('pin_hash', userId))
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
    final hasOwnScopedPin = ownScopedPin != null && ownScopedPin.trim().isNotEmpty;

    final foreignOwnerPresent =
        lastOwner != null && lastOwner.isNotEmpty && lastOwner != userId;

    // T-7 (b): Tolak keras bila terdapat materi unscoped/owner lain yang bukan milik sesi aktif.
    if (!ownsUnscoped &&
        (foreignOwnerPresent || hasUnscopedPinMaterial || readUnscopedFailed) &&
        !hasOwnScopedPin) {
      throw StateError(
        'FORBIDDEN: resetPIN ditolak karena materi PIN lokal bukan milik sesi aktif.',
      );
    }
    if (targetUserId == null && !ownsUnscoped && foreignOwnerPresent && hasUnscopedPinMaterial) {
      throw StateError(
        'FORBIDDEN: resetPIN ditolak karena materi PIN unscoped dimiliki oleh akun lain.',
      );
    }

    try {
      await save2faVerified(false, userId: userId);
      for (final base in pinKeys) {
        await _secureStorage
            .delete(key: _scopedKey(base, userId))
            .timeout(const Duration(seconds: 1));
        if (ownsUnscoped) {
          await _secureStorage
              .delete(key: base)
              .timeout(const Duration(seconds: 1));
        }
      }
    } catch (_) {}

    // Bersihkan fast cache SharedPreferences hanya milik pemilik sah
    await _setFastPinCache(userId, false);
    if (ownsUnscoped) {
      await prefs.remove(_kHasPinSetKey);
    }

    try {
      await _supabaseService.client
          .from('profiles')
          .update({
            'has_pin': false,
            'pin_hash': '',
            'duress_pin_hash': null,
            'duress_enabled': false,
          })
          .eq('id', userId);
    } catch (_) {
      await _supabaseService.client
          .from('profiles')
          .update({
            'pin_hash': '',
            'duress_pin_hash': null,
            'duress_enabled': false,
          })
          .eq('id', userId);
    }
  }

  // Set PIN secara lokal di hardware secure storage; server hanya menyimpan boolean has_pin (K-04 Fase 2)
  Future<void> setPIN(String pin) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('User not logged in');

    final pinHash = await _hashPIN(pin);

    try {
      await _secureStorage
          .write(key: _scopedKey('pin_hash', userId), value: pinHash)
          .timeout(const Duration(seconds: 1));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastLocalAuthUserKey, userId);
    } catch (_) {}

    // Simpan status PIN di Fast Local Cache (SharedPreferences)
    await _setFastPinCache(userId, true);

    // Hanya sinkronkan flag boolean has_pin non-rahasia (jangan pernah unggah pin_hash ke server)
    try {
      await _supabaseService.client
          .from('profiles')
          .update({'has_pin': true})
          .eq('id', userId);
    } catch (_) {}
  }

  /// Varian ketat [setPIN]: menulis hash ter-scope ke secure storage, membaca ulang,
  /// dan melempar [StateError] bila gagal atau tidak sama persis.
  Future<void> setPINStrict(String pin) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk.');
    }
    final pinHash = await _hashPIN(pin);
    final key = _scopedKey('pin_hash', userId);
    await _secureStorage
        .write(key: key, value: pinHash)
        .timeout(const Duration(seconds: 2));
    final readBack = await _secureStorage
        .read(key: key)
        .timeout(const Duration(seconds: 2));
    if (readBack != pinHash) {
      throw StateError('Verifikasi penulisan PIN utama gagal.');
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastLocalAuthUserKey, userId);
    } catch (_) {}
    try {
      await _setFastPinCache(userId, true);
    } catch (_) {}
    try {
      await _supabaseService.client
          .from('profiles')
          .update({'has_pin': true})
          .eq('id', userId);
    } catch (_) {}
  }

  Future<void> markPinSetupInProgress() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;
    try {
      await _secureStorage
          .write(key: _scopedKey('pin_setup_in_progress', userId), value: 'true')
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<void> clearPinSetupInProgress() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;
    try {
      await _secureStorage
          .delete(key: _scopedKey('pin_setup_in_progress', userId))
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<bool> isPinSetupInProgress() async {
    try {
      final val = await _readScopedSecureKey('pin_setup_in_progress');
      return val == 'true';
    } catch (_) {
      return false;
    }
  }

  /// Menyimpan PIN Utama dan PIN Kedua (Tamu) secara berurutan pada registrasi awal.
  /// Menandai `pin_setup_in_progress` selama penulisan agar akun yang terputus
  /// di tengah alur tidak dianggap selesai tanpa dua PIN.
  Future<void> setDualPIN({
    required String masterPin,
    required String guestPin,
  }) async {
    await markPinSetupInProgress();
    await setPIN(masterPin);
    await setDecoyPIN(guestPin);
    await clearPinSetupInProgress();
  }

  /// Memeriksa apakah hash PIN lokal yang tersimpan masih menggunakan format legacy SHA-256 tanpa salt.
  Future<bool> hasLegacyUnsaltedPinHash() async {
    try {
      final storedHash = await _readScopedSecureKey('pin_hash');
      return storedHash != null &&
          storedHash.isNotEmpty &&
          !storedHash.contains(':');
    } catch (_) {
      return false;
    }
  }

  // Validate entered PIN strictly against local Argon2id verifier (K-04 Fase 2: no server fallback, hard-reject legacy SHA-256)
  Future<bool> validatePIN(String pin) => validatePinForUser(pin);

  Future<bool> validatePinForUser(String pin, {String? userId}) async {
    String? storedHash;
    try {
      storedHash = await _readScopedSecureKey('pin_hash', userId: userId);
    } catch (_) {}

    if (storedHash != null && storedHash.isNotEmpty) {
      // K-04 Fase 2: Tolak keras format legacy SHA-256 tanpa salt
      if (!storedHash.contains(':')) {
        return false;
      }

      final salt = _extractSalt(storedHash);
      final enteredHash = await _hashPIN(pin, salt: salt);
      return storedHash == enteredHash;
    }

    // B-5 & B-6 & T-3: Bila material legacy berada dalam karantina karena konflik/ambigu,
    // pastikan provenance karantina tidak berkonflik dengan pemilik sah lain, lalu
    // verifikasi PIN Master yang cocok secara kriptografis dan pulihkan seluruh aset
    // sebelum mengembalikan true.
    final effectiveUid = userId ?? _supabaseService.currentUserId;
    if (effectiveUid != null && effectiveUid.isNotEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final snapshotProof = _evaluateQuarantinedOwnershipFromSnapshot(
          prefs: prefs,
          userId: effectiveUid,
        );
        if (snapshotProof == LegacyOwnershipProof.conflict) {
          return false;
        }

        final quarantinedHash = await _secureStorage
            .read(key: '${_kLegacyQuarantinePrefix}pin_hash')
            .timeout(const Duration(seconds: 1));
        if (quarantinedHash != null &&
            quarantinedHash.isNotEmpty &&
            quarantinedHash.contains(':')) {
          final salt = _extractSalt(quarantinedHash);
          final enteredHash = await _hashPIN(pin, salt: salt);
          if (quarantinedHash == enteredHash) {
            final recovered = await _migrateLegacyAndQuarantinedToUser(
              prefs: prefs,
              userId: effectiveUid,
              legacySecureKeys: const [
                'pin_hash',
                'duress_pin_hash',
                'decoy_pin_hash',
                'last_unlock_mode',
                'last_unlock_was_duress',
                'pin_attempts',
                'pin_locked_until',
                'mekaar_vault_failed_attempts',
                'mekaar_vault_locked_until',
                '2fa_verified_session',
              ],
            );
            await _writeLegacyMigrationStatus(
              prefs,
              recovered ? 'migrated' : 'quarantined',
            );
            if (!recovered) {
              return false;
            }
            await prefs.remove(_kLegacyQuarantineProvenanceKey);
            await _setFastPinCache(effectiveUid, true);
            return true;
          }
        }
      } catch (_) {}
    }

    return false;
  }

  // Check if PIN has been set locally on this device (K-04 Fase 2: new devices setup local PIN)
  Future<bool> isPINSet() => isPinSetForUser();

  Future<bool> isPinSetForUser({
    String? userId,
    bool failClosed = false,
  }) async {
    final effectiveUserId = userId ?? _supabaseService.currentUserId;

    // 1. Fast path: Periksa cache sinkron/lokal SharedPreferences (<1ms, in-memory)
    //    Pada varian failClosed (gerbang destruktif), cache `false` TIDAK dipercaya;
    //    hanya cache `true` yang dapat menjadi fast-path sementara ketiadaan hash
    //    wajib diverifikasi ke FlutterSecureStorage tanpa menelan error.
    try {
      final prefs = await SharedPreferences.getInstance();
      if (effectiveUserId != null &&
          prefs.containsKey('$_kHasPinSetPrefix$effectiveUserId')) {
        final hasPin = prefs.getBool('$_kHasPinSetPrefix$effectiveUserId');
        if (hasPin == true || (!failClosed && hasPin != null)) {
          return hasPin!;
        }
      }
      final lastOwner = prefs.getString(_kLastLocalAuthUserKey);
      if (effectiveUserId != null &&
          effectiveUserId.isNotEmpty &&
          lastOwner != null &&
          lastOwner.isNotEmpty &&
          lastOwner == effectiveUserId &&
          prefs.containsKey(_kHasPinSetKey)) {
        final hasPin = prefs.getBool(_kHasPinSetKey);
        if (hasPin == true || (!failClosed && hasPin != null)) {
          return hasPin!;
        }
      }
    } catch (e) {
      if (failClosed) rethrow;
    }

    // 2. Hardware Keystore check (FlutterSecureStorage) dengan batas waktu 1.5 detik
    try {
      final localHash = await _readScopedSecureKey(
        'pin_hash',
        userId: effectiveUserId,
        timeout: const Duration(milliseconds: 1500),
      );
      if (localHash != null && localHash.isNotEmpty) {
        await _setFastPinCache(effectiveUserId, true);
        return true;
      }
    } catch (e) {
      if (failClosed) rethrow;
    }

    return false;
  }

  /// Gerbang PIN Master fail-closed untuk jalur hapus akun tersuspensi (B-2, T-7).
  /// Tidak pernah mempercayai cache `false` SharedPreferences maupun `serverHasPin=false`
  /// yang berasal dari cache profil (`!serverHasPinIsFresh`); memverifikasi hash
  /// ke secure storage secara langsung dan hanya mempercayai `serverHasPin=false`
  /// dari bacaan profil server segar pada alur ini.
  Future<SuspendedPinGateDecision> evaluateSuspendedDeletePinGate({
    String? userId,
    bool? serverHasPin,
    bool serverHasPinIsFresh = false,
  }) async {
    final effectiveUserId = (userId ?? _supabaseService.currentUserId)?.trim();
    if (effectiveUserId == null || effectiveUserId.isEmpty) {
      return SuspendedPinGateDecision.blockVerificationError;
    }

    String? localHash;
    try {
      localHash = await _readScopedSecureKey(
        'pin_hash',
        userId: effectiveUserId,
        timeout: const Duration(milliseconds: 1500),
      );
    } catch (_) {
      return SuspendedPinGateDecision.blockVerificationError;
    }

    if (localHash != null && localHash.trim().isNotEmpty) {
      try {
        await _setFastPinCache(effectiveUserId, true);
      } catch (_) {}
      return SuspendedPinGateDecision.requireMasterPin;
    }

    bool? resolvedServerHasPin;
    if (serverHasPin == true) {
      // Nilai true dari server ataupun cache bersifat konservatif (tetap memblokir).
      resolvedServerHasPin = true;
    } else if (serverHasPin == false && serverHasPinIsFresh) {
      resolvedServerHasPin = false;
    } else if (_supabaseService.currentUserId == effectiveUserId) {
      try {
        final profile = await getProfile(allowCacheFallback: false);
        resolvedServerHasPin = profile?.hasPin;
      } catch (_) {
        resolvedServerHasPin = null;
      }
    }

    if (resolvedServerHasPin == true) {
      return SuspendedPinGateDecision.blockMissingLocalPin;
    }
    if (resolvedServerHasPin == false) {
      return SuspendedPinGateDecision.allowPasswordOrGoogleOnly;
    }

    // Gagal-tutup bila status has_pin server segar tidak diketahui dan hash lokal nihil.
    return SuspendedPinGateDecision.blockVerificationError;
  }

  // ── Pembersihan Slot Duress (Fase 3) ───────────────────────
  // Slot duress telah dihapus; fungsi ini membersihkan slot & artefak lama
  // serta menandai pemberitahuan satu kali bila slot duress sebelumnya aktif.

  static const String _kDuressNoticePrefix = 'duress_slot_removed_notice_v1_';

  Future<bool> consumeDuressRemovedNotice({String? userId}) async {
    final uid = userId ?? _supabaseService.currentUserId;
    if (uid == null || uid.isEmpty) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$_kDuressNoticePrefix$uid';
      final pending = prefs.getBool(key) ?? false;
      if (pending) {
        await prefs.remove(key);
      }
      return pending;
    } catch (_) {
      return false;
    }
  }

  /// Menghapus slot duress lama beserta kunci DB decoy, berkas vault duress,
  /// dan status unlock duress persisten agar sesi pasca-pembaruan tidak terkunci.
  Future<bool> migrateAndDestroyDuressSlot({String? userId}) async {
    final uid = userId ?? _supabaseService.currentUserId;
    bool hadDuressPin = false;

    try {
      final scopedDuress = await _readScopedSecureKey('duress_pin_hash', userId: uid);
      if (scopedDuress != null &&
          scopedDuress.isNotEmpty &&
          scopedDuress != 'none' &&
          scopedDuress != 'disabled' &&
          scopedDuress.contains(':')) {
        hadDuressPin = true;
      }
      if (uid != null && uid.isNotEmpty) {
        await _secureStorage.delete(key: _scopedKey('duress_pin_hash', uid));
        await _secureStorage.delete(key: _scopedKey('last_unlock_was_duress', uid));
        final mode = await _readScopedSecureKey('last_unlock_mode', userId: uid);
        if (mode == 'duress') {
          await _secureStorage.write(
            key: _scopedKey('last_unlock_mode', uid),
            value: 'master',
          );
        }
        final prefs = await SharedPreferences.getInstance();
        if (await _ownsUnscopedLegacyMaterial(prefs: prefs, userId: uid)) {
          await _secureStorage.delete(key: 'duress_pin_hash');
          await _secureStorage.delete(key: 'last_unlock_was_duress');
        }
      }
    } catch (_) {}

    await DatabaseKeyService.instance.destroyLegacyDuressArtifacts(userId: uid);
    await LocalMessageDatabase.instance.destroyLegacyDecoyMessageDb();
    await LocalVaultDatabase.instance.destroyLegacyDuressVaultFiles(userId: uid);

    if (uid != null && uid.isNotEmpty) {
      if (hadDuressPin) {
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool('$_kDuressNoticePrefix$uid', true);
        } catch (_) {}
      }
      try {
        await _supabaseService.client
            .from('profiles')
            .update({'duress_enabled': false, 'duress_pin_hash': null})
            .eq('id', uid);
      } catch (_) {}
    }

    return hadDuressPin;
  }

  // ── Decoy PIN (PIN Tamu / Decoy) ──────────────────────────
  // PIN terpisah yang digunakan saat meminjamkan ponsel ke pihak ketiga.
  // Membuka database decoy lokal tanpa memicu sinyal darurat SOS.

  Future<void> setDecoyPIN(String pin) async {
    final pinHash = await _hashPIN(pin);
    try {
      await _secureStorage
          .write(key: _scopedKey('decoy_pin_hash'), value: pinHash)
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  /// Varian ketat [setDecoyPIN]: menulis hash ter-scope, membaca ulang,
  /// dan melempar [StateError] bila gagal atau tidak sama persis.
  Future<void> setDecoyPINStrict(String pin) async {
    final pinHash = await _hashPIN(pin);
    final key = _scopedKey('decoy_pin_hash');
    await _secureStorage
        .write(key: key, value: pinHash)
        .timeout(const Duration(seconds: 2));
    final readBack = await _secureStorage
        .read(key: key)
        .timeout(const Duration(seconds: 2));
    if (readBack != pinHash) {
      throw StateError('Verifikasi penulisan PIN kedua gagal.');
    }
  }

  /// Membaca hash PIN efektif sesi aktif (termasuk fallback legacy terbukti milik akun)
  /// untuk keperluan snapshot pemulihan. Kegagalan baca diteruskan.
  Future<String?> readPinHashForSnapshot({required bool guest}) {
    final baseKey = guest ? 'decoy_pin_hash' : 'pin_hash';
    return _readScopedSecureKey(baseKey);
  }

  /// Memulihkan hash PIN ter-scope dari snapshot secara ketat (tulis/hapus + baca ulang).
  Future<void> restorePinHashStrict({
    required bool guest,
    required String? hash,
  }) async {
    final key = _scopedKey(guest ? 'decoy_pin_hash' : 'pin_hash');
    if (hash == null) {
      await _secureStorage
          .delete(key: key)
          .timeout(const Duration(seconds: 2));
      final readBack = await _secureStorage
          .read(key: key)
          .timeout(const Duration(seconds: 2));
      if (readBack != null && readBack.isNotEmpty) {
        throw StateError('Verifikasi penghapusan hash PIN snapshot gagal.');
      }
    } else {
      await _secureStorage
          .write(key: key, value: hash)
          .timeout(const Duration(seconds: 2));
      final readBack = await _secureStorage
          .read(key: key)
          .timeout(const Duration(seconds: 2));
      if (readBack != hash) {
        throw StateError('Verifikasi pemulihan hash PIN snapshot gagal.');
      }
    }
  }

  Future<bool> isDecoyEnabled() async {
    try {
      final local = await _readScopedSecureKey('decoy_pin_hash');
      return local != null && local.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<bool> validateDecoyPIN(String pin) async {
    String? storedHash;
    try {
      storedHash = await _readScopedSecureKey('decoy_pin_hash');
    } catch (_) {}

    if (storedHash != null && storedHash.isNotEmpty) {
      if (!storedHash.contains(':')) {
        return false;
      }
      final salt = _extractSalt(storedHash);
      final enteredHash = await _hashPIN(pin, salt: salt);
      return storedHash == enteredHash;
    }
    return false;
  }

  Future<void> disableDecoyPIN() async {
    try {
      await _secureStorage
          .delete(key: _scopedKey('decoy_pin_hash'))
          .timeout(const Duration(seconds: 1));
      final uid = _supabaseService.currentUserId;
      if (uid != null && uid.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        if (await _ownsUnscopedLegacyMaterial(prefs: prefs, userId: uid)) {
          await _secureStorage
              .delete(key: 'decoy_pin_hash')
              .timeout(const Duration(seconds: 1));
        }
      }
    } catch (_) {}
  }

  // ── Unlock Mode Persistence ──────────────────────────────
  Future<void> saveUnlockMode(String mode) async {
    final safeMode = mode == 'decoy' ? 'decoy' : 'master';
    try {
      await _secureStorage.write(
        key: _scopedKey('last_unlock_mode'),
        value: safeMode,
      );
      await _secureStorage.delete(key: _scopedKey('last_unlock_was_duress'));
      final uid = _supabaseService.currentUserId;
      if (uid != null && uid.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        if (await _ownsUnscopedLegacyMaterial(prefs: prefs, userId: uid)) {
          await _secureStorage.delete(key: 'last_unlock_was_duress');
        }
      }
    } catch (_) {}
  }

  Future<String> getUnlockMode() async {
    try {
      final mode = await _readScopedSecureKey('last_unlock_mode');
      if (mode == 'decoy') return 'decoy';
      return 'master';
    } catch (_) {
      return 'master';
    }
  }

  /// Varian tri-state untuk bypass PIN splash (C25): 'decoy'/'master'
  /// hanya bila terbaca; null bila storage gagal / nilai tak dikenal.
  /// Pemanggil wajib fail-closed (layar PIN), bukan menganggap master
  /// lalu membuka vault master di sesi guest persisten.
  Future<String?> getUnlockModeOrNull() async {
    try {
      final mode = await _readScopedSecureKey('last_unlock_mode');
      if (mode == 'decoy') return 'decoy';
      if (mode == 'master' || mode == null || mode.isEmpty) {
        return 'master';
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Dapatkan waktu server terverifikasi (UTC) untuk menghindari manipulasi jam lokal
  Future<DateTime> getServerTime() async {
    try {
      if (SupabaseService.isInitialized) {
        final res = await _supabaseService.client.rpc('get_server_time');
        if (res != null) {
          return DateTime.parse(res as String).toUtc();
        }
      }
    } catch (_) {}
    return DateTime.now().toUtc();
  }

  /// Varian ketat [getServerTime]: tidak pernah jatuh ke jam klien; melempar
  /// bila Supabase belum terinisialisasi atau RPC gagal/tidak valid.
  Future<DateTime> getServerTimeStrict() async {
    if (!SupabaseService.isInitialized) {
      throw StateError('Supabase belum terinisialisasi untuk membaca waktu server.');
    }
    final res = await _supabaseService.client.rpc('get_server_time');
    if (res is! String || res.trim().isEmpty) {
      throw StateError('Respons get_server_time dari server tidak valid.');
    }
    return DateTime.parse(res).toUtc();
  }

  // ── Persistent PIN Lockout & 2FA State ──────────────────────
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {
    try {
      await _secureStorage.write(
        key: 'pin_attempts',
        value: attempts.toString(),
      );
      if (lockedUntil != null) {
        await _secureStorage.write(
          key: 'pin_locked_until',
          value: lockedUntil.toUtc().toIso8601String(),
        );
      } else {
        await _secureStorage.delete(key: 'pin_locked_until');
      }
    } catch (e) {
      debugPrint('Error saving PIN lockout state: $e');
    }
  }

  Future<Map<String, dynamic>> getPinLockout() async {
    try {
      final attemptsStr = await _secureStorage.read(key: 'pin_attempts');
      final lockedUntilStr = await _secureStorage.read(key: 'pin_locked_until');

      final attempts = int.tryParse(attemptsStr ?? '0') ?? 0;
      DateTime? lockedUntil;
      if (lockedUntilStr != null && lockedUntilStr.isNotEmpty) {
        lockedUntil = DateTime.tryParse(lockedUntilStr)?.toUtc();
      }

      return {'attempts': attempts, 'lockedUntil': lockedUntil};
    } catch (_) {
      return {'attempts': 0, 'lockedUntil': null};
    }
  }

  Future<void> clearPinLockout() async {
    try {
      await _secureStorage.delete(key: 'pin_attempts');
      await _secureStorage.delete(key: 'pin_locked_until');
    } catch (_) {}
  }

  String _twoFaVerifiedKey([String? userId]) {
    final uid = userId ?? _supabaseService.currentUserId;
    if (uid != null && uid.isNotEmpty) {
      return '2fa_verified_session_$uid';
    }
    return '2fa_verified_session';
  }

  Future<void> save2faVerified(bool verified, {String? userId}) async {
    try {
      final key = _twoFaVerifiedKey(userId);
      if (verified) {
        await _secureStorage.write(key: key, value: 'true');
      } else {
        await _secureStorage.delete(key: key);
        final effectiveUid = (userId ?? _supabaseService.currentUserId)?.trim();
        if (effectiveUid != null && effectiveUid.isNotEmpty) {
          final prefs = await SharedPreferences.getInstance();
          if (await _ownsUnscopedLegacyMaterial(
            prefs: prefs,
            userId: effectiveUid,
          )) {
            await _secureStorage.delete(key: '2fa_verified_session');
          }
        }
      }
    } catch (_) {}
  }

  Future<bool> is2faVerified({String? userId}) async {
    try {
      final val = await _secureStorage.read(key: _twoFaVerifiedKey(userId));
      return val == 'true';
    } catch (_) {
      return false;
    }
  }
}
