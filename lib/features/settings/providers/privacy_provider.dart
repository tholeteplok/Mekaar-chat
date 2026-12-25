import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../data/models/user_model.dart';
import '../../../data/repositories/auth_repository.dart';
import '../../auth/providers/auth_provider.dart';

final authRepositoryPrivacyProvider = Provider<AuthRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  return AuthRepository(supabaseService);
});

/// Provider untuk mengontrol siapa yang dapat melihat "terakhir dilihat & online".
class LastSeenPrivacyNotifier extends StateNotifier<LastSeenPrivacy> {
  final AuthRepository _repo;
  final Ref _ref;

  LastSeenPrivacyNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.lastSeenPrivacy ??
            LastSeenPrivacy.everyone);

  Future<void> setPrivacy(LastSeenPrivacy privacy) async {
    final previous = state;
    state = privacy;
    try {
      final updated = await _repo.updateLastSeenPrivacy(privacy.value);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(lastSeenPrivacy: updated.lastSeenPrivacy),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final lastSeenPrivacyProvider =
    StateNotifierProvider<LastSeenPrivacyNotifier, LastSeenPrivacy>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  return LastSeenPrivacyNotifier(repo, ref);
});

/// Provider untuk mengontrol siapa yang dapat melihat foto profil pengguna.
class AvatarPrivacyNotifier extends StateNotifier<LastSeenPrivacy> {
  final AuthRepository _repo;
  final Ref _ref;

  AvatarPrivacyNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.avatarPrivacy ??
            LastSeenPrivacy.everyone);

  void syncFromProfile(LastSeenPrivacy privacy) {
    if (state != privacy) state = privacy;
  }

  Future<void> setPrivacy(LastSeenPrivacy privacy) async {
    final previous = state;
    state = privacy;
    try {
      final updated = await _repo.updateAvatarPrivacy(privacy.value);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(avatarPrivacy: updated.avatarPrivacy),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final avatarPrivacyProvider =
    StateNotifierProvider<AvatarPrivacyNotifier, LastSeenPrivacy>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  final notifier = AvatarPrivacyNotifier(repo, ref);
  ref.listen<LastSeenPrivacy?>(
    authProvider.select((a) => a.profile?.avatarPrivacy),
    (_, next) {
      if (next != null) notifier.syncFromProfile(next);
    },
  );
  return notifier;
});

/// Provider untuk mengontrol siapa yang dapat melihat bio profil pengguna.
class BioPrivacyNotifier extends StateNotifier<LastSeenPrivacy> {
  final AuthRepository _repo;
  final Ref _ref;

  BioPrivacyNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.bioPrivacy ??
            LastSeenPrivacy.everyone);

  void syncFromProfile(LastSeenPrivacy privacy) {
    if (state != privacy) state = privacy;
  }

  Future<void> setPrivacy(LastSeenPrivacy privacy) async {
    final previous = state;
    state = privacy;
    try {
      final updated = await _repo.updateBioPrivacy(privacy.value);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(bioPrivacy: updated.bioPrivacy),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final bioPrivacyProvider =
    StateNotifierProvider<BioPrivacyNotifier, LastSeenPrivacy>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  final notifier = BioPrivacyNotifier(repo, ref);
  ref.listen<LastSeenPrivacy?>(
    authProvider.select((a) => a.profile?.bioPrivacy),
    (_, next) {
      if (next != null) notifier.syncFromProfile(next);
    },
  );
  return notifier;
});

/// Provider untuk timer default pesan menghilang pada obrolan baru (0, 24, 168, 720 jam).
class DefaultDisappearingNotifier extends StateNotifier<int> {
  static const List<int> presets = [0, 24, 168, 720];

  static String labelForHours(int hours) {
    switch (hours) {
      case 0:
        return 'Nonaktif';
      case 24:
        return '24 Jam';
      case 168:
        return '7 Hari';
      case 720:
        return '30 Hari';
      default:
        return hours > 0 ? '$hours Jam' : 'Nonaktif';
    }
  }

  final AuthRepository _repo;
  final Ref _ref;

  DefaultDisappearingNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.autoDeleteDefaultHours ?? 0);

  void syncFromProfile(int hours) {
    if (state != hours) state = hours;
  }

  Future<void> setHours(int hours) async {
    final previous = state;
    state = hours;
    try {
      final updated = await _repo.updateAutoDeleteDefault(hours);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(
                autoDeleteDefaultHours: updated.autoDeleteDefaultHours,
              ),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final defaultDisappearingHoursProvider =
    StateNotifierProvider<DefaultDisappearingNotifier, int>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  final notifier = DefaultDisappearingNotifier(repo, ref);
  ref.listen<int?>(
    authProvider.select((a) => a.profile?.autoDeleteDefaultHours),
    (_, next) {
      if (next != null) notifier.syncFromProfile(next);
    },
  );
  return notifier;
});

/// Provider untuk mengontrol bukti baca (read receipts).
class ReadReceiptsNotifier extends StateNotifier<bool> {
  final AuthRepository _repo;
  final Ref _ref;

  ReadReceiptsNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.readReceiptsEnabled ?? true);

  void syncFromProfile(bool enabled) {
    if (state != enabled) {
      state = enabled;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    final previous = state;
    state = enabled;
    try {
      final updated = await _repo.updateReadReceipts(enabled);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(readReceiptsEnabled: updated.readReceiptsEnabled),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final readReceiptsProvider =
    StateNotifierProvider<ReadReceiptsNotifier, bool>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  final notifier = ReadReceiptsNotifier(repo, ref);
  ref.listen<bool?>(
    authProvider.select((a) => a.profile?.readReceiptsEnabled),
    (_, next) {
      if (next != null) {
        notifier.syncFromProfile(next);
      }
    },
  );
  return notifier;
});

/// Provider untuk mengontrol mode proteksi undangan chat.
class ChatInvitationModeNotifier extends StateNotifier<String> {
  final AuthRepository _repo;
  final Ref _ref;

  ChatInvitationModeNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.chatInvitationMode ??
            'approved_only');

  Future<void> setMode(String mode) async {
    final previous = state;
    state = mode;
    try {
      final updated = await _repo.updateChatInvitationMode(mode);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(chatInvitationMode: updated.chatInvitationMode),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final chatInvitationModeProvider =
    StateNotifierProvider<ChatInvitationModeNotifier, String>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  return ChatInvitationModeNotifier(repo, ref);
});

/// Provider untuk mengontrol mode proteksi undangan grup (terpisah dari 1:1).
class GroupInvitationModeNotifier extends StateNotifier<String> {
  final AuthRepository _repo;
  final Ref _ref;

  GroupInvitationModeNotifier(this._repo, this._ref)
      : super(_ref.read(authProvider).profile?.groupInvitationMode ??
            'approved_only');

  Future<void> setMode(String mode) async {
    final previous = state;
    state = mode;
    try {
      final updated = await _repo.updateGroupInvitationMode(mode);
      final current = _ref.read(authProvider).profile;
      if (current != null) {
        _ref.read(authProvider.notifier).setProfileSilently(
              current.copyWith(groupInvitationMode: updated.groupInvitationMode),
            );
      }
    } catch (e) {
      state = previous;
      rethrow;
    }
  }
}

final groupInvitationModeProvider =
    StateNotifierProvider<GroupInvitationModeNotifier, String>((ref) {
  final repo = ref.watch(authRepositoryPrivacyProvider);
  return GroupInvitationModeNotifier(repo, ref);
});

/// Provider preferensi opt-in tunggal untuk log diagnostik Panggilan + Chat.
class DiagnosticsOptInNotifier extends StateNotifier<bool> {
  static const String key = 'opt_in_diagnostics_enabled';

  DiagnosticsOptInNotifier() : super(false) {
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(key) ?? false;
      if (mounted) {
        state = saved;
      }
      OptInDiagnosticsService.instance.setOptIn(saved);
    } catch (_) {}
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    OptInDiagnosticsService.instance.setOptIn(enabled);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, enabled);
    } catch (_) {}
  }
}

final diagnosticsOptInProvider =
    StateNotifierProvider<DiagnosticsOptInNotifier, bool>((ref) {
  return DiagnosticsOptInNotifier();
});

/// Provider untuk mengontrol fitur Sembunyikan Cuplikan Pesan (Stealth Preview).
/// Mengganti cuplikan teks di daftar obrolan dengan titik-titik (••••••••) demi privasi dari intipan orang lain.
class StealthChatPreviewNotifier extends StateNotifier<bool> {
  static const String key = 'stealth_chat_preview';
  final SharedPreferences? _prefs;

  StealthChatPreviewNotifier([this._prefs]) : super(false) {
    if (_prefs != null) {
      state = _prefs.getBool(key) ?? false;
    } else {
      _load();
    }
  }

  Future<void> reload() => _load();

  Future<void> _load() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    final saved = prefs.getBool(key) ?? false;
    if (mounted) state = saved;
  }

  Future<void> toggle() async {
    await setEnabled(!state);
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setBool(key, enabled);
  }
}

final stealthChatPreviewProvider =
    StateNotifierProvider<StealthChatPreviewNotifier, bool>((ref) {
  return StealthChatPreviewNotifier();
});


/// Provider untuk mengontrol fitur Anti-IP Leak WebRTC (Selalu Reroute Panggilan via Relay).
/// Memaksa WebRTC menggunakan TURN relay server secara eksklusif agar alamat IP asli tidak bocor ke lawan bicara.
class RelayCallsOnlyNotifier extends StateNotifier<bool> {
  static const String key = 'relay_calls_only';
  final SharedPreferences? _prefs;
  Future<bool>? _loadFuture;
  bool _hasExplicitUpdate = false;

  RelayCallsOnlyNotifier([this._prefs]) : super(false) {
    if (_prefs != null) {
      state = _prefs.getBool(key) ?? false;
      _loadFuture = Future<bool>.value(state);
    } else {
      _loadFuture = _load();
    }
  }

  Future<bool> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getBool(key) ?? false;
    if (!_hasExplicitUpdate) {
      state = saved;
      return saved;
    }
    return state;
  }

  /// Memastikan preferensi relay dari [SharedPreferences] sudah dimuat sebelum dibaca.
  Future<bool> ensureLoaded() async {
    if (_prefs != null) {
      return state;
    }
    return _loadFuture ??= _load();
  }

  Future<void> toggle() async {
    _hasExplicitUpdate = true;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    state = !state;
    _loadFuture = Future<bool>.value(state);
    await prefs.setBool(key, state);
  }

  Future<void> setEnabled(bool enabled) async {
    _hasExplicitUpdate = true;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    state = enabled;
    _loadFuture = Future<bool>.value(enabled);
    await prefs.setBool(key, enabled);
  }
}

final relayCallsOnlyProvider =
    StateNotifierProvider<RelayCallsOnlyNotifier, bool>((ref) {
  return RelayCallsOnlyNotifier();
});

/// Alias untuk relayCallsOnlyProvider
final relayCallsProvider = relayCallsOnlyProvider;

/// Provider untuk mengontrol Mode Hemat Data Panggilan (250 kbps dua arah).
/// Saat aktif, plafon video awal & maksimum dibatasi ke tingkat hemat data
/// sementara prioritas dan kejernihan suara tetap dijaga penuh.
class CallDataSaverNotifier extends StateNotifier<bool> {
  static const String key = 'call_data_saver_enabled';
  final SharedPreferences? _prefs;
  Future<bool>? _loadFuture;
  bool _hasExplicitUpdate = false;

  CallDataSaverNotifier([this._prefs]) : super(false) {
    if (_prefs != null) {
      state = _prefs.getBool(key) ?? false;
      _loadFuture = Future<bool>.value(state);
    } else {
      _loadFuture = _load();
    }
  }

  Future<bool> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getBool(key) ?? false;
    if (!_hasExplicitUpdate) {
      if (mounted) state = saved;
      return saved;
    }
    return state;
  }

  /// Memastikan preferensi hemat data dari [SharedPreferences] sudah dimuat sebelum dibaca.
  Future<bool> ensureLoaded() async {
    if (_prefs != null) {
      return state;
    }
    return _loadFuture ??= _load();
  }

  Future<void> toggle() async {
    await setEnabled(!state);
  }

  Future<void> setEnabled(bool enabled) async {
    _hasExplicitUpdate = true;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    if (mounted) state = enabled;
    _loadFuture = Future<bool>.value(enabled);
    await prefs.setBool(key, enabled);
  }
}

final callDataSaverProvider =
    StateNotifierProvider<CallDataSaverNotifier, bool>((ref) {
  return CallDataSaverNotifier();
});
