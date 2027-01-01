import '../../core/utils/profile_name_resolver.dart';
import '../models/sos_session_model.dart';
import '../services/supabase_service.dart';

/// Memeriksa apakah relasi guardian berstatus aktif dan belum kedaluwarsa pada [now].
bool isGuardianRelationActiveAt({
  required String? status,
  DateTime? expiresAt,
  DateTime? now,
}) {
  if (status != 'active') return false;
  if (expiresAt == null) return true;
  final referenceNow = (now ?? DateTime.now()).toUtc();
  return expiresAt.toUtc().isAfter(referenceNow);
}

class SOSRepository {
  final SupabaseService _supabaseService;

  SOSRepository(this._supabaseService);

  // Activate SOS via RPC idempoten `start_sos` (tanpa check-then-insert langsung).
  Future<SOSSession> startSOS({
    bool gps = true,
    bool mic = false,
    bool video = false,
    String? sosPublicKey,
    String? clientRequestId,
    DateTime? pressedAt,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('User belum masuk');

    final params = <String, dynamic>{
      'p_gps': gps,
      'p_mic': mic,
      'p_video': video,
      'p_sos_public_key':
          (sosPublicKey != null && sosPublicKey.isNotEmpty) ? sosPublicKey : null,
      'p_client_request_id':
          (clientRequestId != null && clientRequestId.isNotEmpty)
              ? clientRequestId
              : null,
      'p_pressed_at': pressedAt?.toUtc().toIso8601String(),
    };

    final raw = await _supabaseService.client.rpc('start_sos', params: params);
    final Map<String, dynamic> row;
    if (raw is Map<String, dynamic>) {
      row = raw;
    } else if (raw is Map) {
      row = Map<String, dynamic>.from(raw);
    } else if (raw is List && raw.isNotEmpty && raw.first is Map) {
      row = Map<String, dynamic>.from(raw.first as Map);
    } else {
      throw StateError('RPC start_sos mengembalikan payload tidak valid.');
    }
    return SOSSession.fromJson(row);
  }

  // Heartbeat tanpa koordinat untuk memperbarui `last_seen_at` (Keputusan §3).
  Future<Map<String, dynamic>?> heartbeatSession(String sessionId) async {
    final raw = await _supabaseService.client.rpc(
      'heartbeat_sos',
      params: {'p_session_id': sessionId},
    );
    if (raw is Map<String, dynamic>) return raw;
    if (raw is Map) return Map<String, dynamic>.from(raw);
    return null;
  }

  // End SOS Session dengan CAS status ('active' -> 'ended').
  // Mengembalikan `true` bila sesi aktif benar-benar ditutup oleh panggilan ini.
  Future<bool> endSession(String sessionId, {String reason = 'manual'}) async {
    final rows = await _supabaseService.client
        .from('sos_sessions')
        .update({
          'status': 'ended',
          'ended_at': DateTime.now().toUtc().toIso8601String(),
          'ended_reason': reason,
        })
        .eq('id', sessionId)
        .eq('status', 'active')
        .select('id, status');
    return (rows as List).isNotEmpty;
  }

  // Fetch active SOS session for current user (defensif order + limit)
  Future<SOSSession?> getActiveSOS() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return null;

    final response = await _supabaseService.client
        .from('sos_sessions')
        .select()
        .eq('user_id', userId)
        .eq('status', 'active')
        .order('started_at', ascending: false)
        .limit(1)
        .maybeSingle();

    if (response == null) return null;
    return SOSSession.fromJson(response);
  }

  // Stream active SOS session changes for current user (defensif order terbaru)
  Stream<SOSSession?> streamActiveSOS() {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return Stream.value(null);

    return _supabaseService.client
        .from('sos_sessions')
        .stream(primaryKey: ['id'])
        .eq('user_id', userId)
        .map((events) {
          final activeEvents =
              events.where((e) => e['status'] == 'active').toList()
                ..sort((a, b) {
                  final ta = DateTime.tryParse(a['started_at'] as String? ?? '') ??
                      DateTime.fromMillisecondsSinceEpoch(0);
                  final tb = DateTime.tryParse(b['started_at'] as String? ?? '') ??
                      DateTime.fromMillisecondsSinceEpoch(0);
                  return tb.compareTo(ta);
                });
          if (activeEvents.isEmpty) return null;
          return SOSSession.fromJson(activeEvents.first);
        });
  }

  // Stream satu sesi SOS spesifik termasuk status terminal ('auto_ended'/'ended').
  Stream<SOSSession?> streamSessionById(String sessionId) {
    if (sessionId.isEmpty) return Stream.value(null);
    return _supabaseService.client
        .from('sos_sessions')
        .stream(primaryKey: ['id'])
        .eq('id', sessionId)
        .map((events) {
          if (events.isEmpty) return null;
          return SOSSession.fromJson(events.first);
        });
  }

  // Fetch all active SOS sessions (for Guardians)
  Future<List<Map<String, dynamic>>> getActiveSOSForGuardians() async {
    final sessionsResponse = await _supabaseService.client
        .from('sos_sessions')
        .select('*, profiles:user_id(display_name, full_name, username, email)')
        .eq('status', 'active');

    return (sessionsResponse as List).map((e) {
      final sessionMap = Map<String, dynamic>.from(e);
      final profile = sessionMap['profiles'] as Map<String, dynamic>;
      sessionMap['user_name'] = ProfileNameResolver.fromMap(
        profile,
        fallback: 'User',
      );
      sessionMap['user_email'] = profile['email'] as String? ?? '';
      return sessionMap;
    }).toList();
  }

  // Ping location dengan perlindungan tanda tangan digital Ed25519 (Aegis Safety Signature)
  Future<void> pingLocation(
    String sessionId,
    double latitude,
    double longitude, {
    double? accuracy,
    String? signature,
    String? publicKey,
    String? canonicalPayload,
  }) async {
    final payload = <String, dynamic>{
      'session_id': sessionId,
      'latitude': latitude,
      'longitude': longitude,
      'accuracy': accuracy,
    };
    if (signature != null) payload['signature'] = signature;
    if (publicKey != null) payload['public_key'] = publicKey;
    if (canonicalPayload != null) payload['canonical_payload'] = canonicalPayload;

    await _supabaseService.client.from('location_pings').insert(payload);
  }

  // Get active SOS sessions from owners who added me as guardian
  Future<List<Map<String, dynamic>>> getActiveSessionsForMe() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    // 1. Fetch userIds where I am the active, unexpired guardian (SG-03 & SG-08)
    final nowUtc = DateTime.now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final guardiansResponse = await _supabaseService.client
        .from('guardians')
        .select('owner_id, status, expires_at')
        .eq('guardian_id', userId)
        .eq('status', 'active')
        .or('expires_at.is.null,expires_at.gt.$nowIso');

    final List<String> ownerIds = (guardiansResponse as List)
        .where((e) {
          final rawExpiry = e['expires_at'] as String?;
          final expiresAt =
              rawExpiry != null ? DateTime.tryParse(rawExpiry) : null;
          return isGuardianRelationActiveAt(
            status: e['status'] as String?,
            expiresAt: expiresAt,
            now: nowUtc,
          );
        })
        .map((e) => e['owner_id'] as String)
        .toList();

    if (ownerIds.isEmpty) return [];

    // 2. Fetch active SOS sessions of those owners
    final sessionsResponse = await _supabaseService.client
        .from('sos_sessions')
        .select('*, profiles:user_id(username, display_name, full_name, email, avatar_url)')
        .inFilter('user_id', ownerIds)
        .eq('status', 'active');

    return (sessionsResponse as List).map((e) {
      final sessionMap = Map<String, dynamic>.from(e);
      final profile = sessionMap['profiles'] as Map<String, dynamic>;
      sessionMap['user_name'] = ProfileNameResolver.fromMap(
        profile,
        fallback: 'User',
      );
      sessionMap['user_email'] = profile['email'] as String? ?? '';
      return sessionMap;
    }).toList();
  }

  Future<Map<String, dynamic>?> getLatestLocationPing(String sessionId) async {
    try {
      // Coba ambil beserta field kriptografi Ed25519
      final response = await _supabaseService.client
          .from('location_pings')
          .select('latitude, longitude, timestamp, accuracy, signature, public_key, canonical_payload')
          .eq('session_id', sessionId)
          .order('timestamp', ascending: false)
          .limit(1)
          .maybeSingle();

      if (response == null) return null;

      return {
        'latitude': (response['latitude'] as num).toDouble(),
        'longitude': (response['longitude'] as num).toDouble(),
        'timestamp': response['timestamp'] as String,
        'accuracy': response['accuracy'] == null
            ? null
            : (response['accuracy'] as num).toDouble(),
        'signature': response['signature'] as String?,
        'public_key': response['public_key'] as String?,
        'canonical_payload': response['canonical_payload'] as String?,
      };
    } catch (_) {
      // Fallback jika kolom signature/public_key belum ada di database
      try {
        final response = await _supabaseService.client
            .from('location_pings')
            .select('latitude, longitude, timestamp, accuracy')
            .eq('session_id', sessionId)
            .order('timestamp', ascending: false)
            .limit(1)
            .maybeSingle();

        if (response == null) return null;

        return {
          'latitude': (response['latitude'] as num).toDouble(),
          'longitude': (response['longitude'] as num).toDouble(),
          'timestamp': response['timestamp'] as String,
          'accuracy': response['accuracy'] == null
              ? null
              : (response['accuracy'] as num).toDouble(),
        };
      } catch (_) {
        return null;
      }
    }
  }

  // Get active guardian IDs for the current user (owners' guardians)
  Future<List<String>> getMyActiveGuardians() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    try {
      final nowUtc = DateTime.now().toUtc();
      final nowIso = nowUtc.toIso8601String();
      final response = await _supabaseService.client
          .from('guardians')
          .select('guardian_id, status, expires_at')
          .eq('owner_id', userId)
          .eq('status', 'active')
          .or('expires_at.is.null,expires_at.gt.$nowIso');

      return (response as List)
          .where((e) {
            final rawExpiry = e['expires_at'] as String?;
            final expiresAt =
                rawExpiry != null ? DateTime.tryParse(rawExpiry) : null;
            return isGuardianRelationActiveAt(
              status: e['status'] as String?,
              expiresAt: expiresAt,
              now: nowUtc,
            );
          })
          .map((e) => e['guardian_id'] as String)
          .toList();
    } catch (_) {
      return [];
    }
  }

  // Get active guardian IDs for the current user who have media (video or mic) permission
  Future<Set<String>> getMyActiveMediaGuardians() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return <String>{};

    try {
      final nowUtc = DateTime.now().toUtc();
      final nowIso = nowUtc.toIso8601String();
      final response = await _supabaseService.client
          .from('guardians')
          .select('guardian_id, status, expires_at, permissions')
          .eq('owner_id', userId)
          .eq('status', 'active')
          .or('expires_at.is.null,expires_at.gt.$nowIso');

      final result = <String>{};
      for (final e in response as List) {
        final rawExpiry = e['expires_at'] as String?;
        final expiresAt =
            rawExpiry != null ? DateTime.tryParse(rawExpiry) : null;
        if (!isGuardianRelationActiveAt(
          status: e['status'] as String?,
          expiresAt: expiresAt,
          now: nowUtc,
        )) {
          continue;
        }
        final perms = e['permissions'];
        final hasMedia = perms is Map &&
            (perms['video'] == true || perms['mic'] == true);
        if (hasMedia) {
          final gid = e['guardian_id'] as String?;
          if (gid != null && gid.isNotEmpty) {
            result.add(gid);
          }
        }
      }
      return result;
    } catch (_) {
      return <String>{};
    }
  }

  Future<void> updateSessionMessage(String sessionId, String message) async {
    try {
      await _supabaseService.client
          .from('sos_sessions')
          .update({'message': message})
          .eq('id', sessionId);
    } catch (_) {
      // Non-fatal fallback
    }
  }

  Future<Map<String, dynamic>?> getSessionById(String sessionId) async {
    try {
      final response = await _supabaseService.client
          .from('sos_sessions')
          .select('*, profiles:user_id(username, display_name, full_name, email, avatar_url)')
          .eq('id', sessionId)
          .maybeSingle();
      if (response == null) return null;
      final sessionMap = Map<String, dynamic>.from(response);
      if (sessionMap['profiles'] is Map) {
        final profile = sessionMap['profiles'] as Map<String, dynamic>;
        sessionMap['user_name'] = ProfileNameResolver.fromMap(
          profile,
          fallback: 'User',
        );
        sessionMap['user_email'] = profile['email'] as String? ?? '';
      }
      return sessionMap;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> getOwnActiveSessionWithPing() async {
    try {
      final userId = _supabaseService.currentUserId;
      if (userId == null) return null;

      final sessionResponse = await _supabaseService.client
          .from('sos_sessions')
          .select()
          .eq('user_id', userId)
          .eq('status', 'active')
          .order('started_at', ascending: false)
          .limit(1)
          .maybeSingle();

      if (sessionResponse == null) return null;

      final sessionId = sessionResponse['id'] as String;
      final ping = await getLatestLocationPing(sessionId);

      return {'session': sessionResponse, 'ping': ping};
    } catch (_) {
      return null;
    }
  }
}
