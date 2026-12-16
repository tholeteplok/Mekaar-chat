import 'dart:math' as math;
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/message_model.dart';
import '../models/trip_model.dart';
import '../repositories/sos_repository.dart';
import '../repositories/trip_repository.dart';
import '../repositories/chat_repository.dart';
import '../../core/services/locked_notification_policy.dart';
import 'notification_service.dart';
import 'push_notification_service.dart';
import 'supabase_service.dart';

/// Menyaring penerima trip terhadap relasi guardian aktif-belum-kedaluwarsa
/// dan (bila [enforceDelay] aktif) menerapkan jeda `delayMinutes` per guardian (`SG-11`).
List<TripGuardianPermission> filterEligibleTripGuardians({
  required List<TripGuardianPermission> tripGuardians,
  required Set<String> activeUnexpiredGuardianIds,
  Duration? elapsedPastAlert,
  bool enforceDelay = false,
}) {
  return tripGuardians.where((g) {
    if (!activeUnexpiredGuardianIds.contains(g.guardianId)) {
      return false;
    }
    if (enforceDelay) {
      final elapsed = elapsedPastAlert ?? Duration.zero;
      if (elapsed < Duration(minutes: g.delayMinutes)) {
        return false;
      }
    }
    return true;
  }).toList(growable: false);
}

/// Otak terpadu fitur Auto Check-In Rute -- menggantikan GeofenceService &
/// DelayedCheckInService dengan 1 pintu masuk untuk kedua jenis deteksi,
/// urutan prioritas jelas (GPS dulu, baru waktu sebagai fallback),
/// dan status disimpan permanen di kolom `user_trips.status`.
class TripMonitorService {
  static final Logger _logger = Logger();

  /// Berapa lama menunggu respons pengguna atas notifikasi konfirmasi
  /// kedatangan sebelum eskalasi ke Guardian.
  static const Duration confirmationTimeout = Duration(minutes: 5);

  static Future<void> evaluate({
    required TripRepository tripRepository,
    required ChatRepository chatRepository,
    double? currentLat,
    double? currentLng,
    Future<({double lat, double lng})?> Function()? fetchCurrentLocation,
  }) async {
    List<UserTrip> trips;
    try {
      trips = await tripRepository.getActiveTripsForMonitoring();
    } catch (e) {
      _logger.w('TripMonitorService: gagal ambil daftar trip aktif: $e');
      return;
    }

    final now = DateTime.now();

    final eligibleTrips = <UserTrip>[];
    for (final trip in trips) {
      if (!trip.isScheduledForToday) continue;

      final status = trip.effectiveStatus;

      // Sudah "selesai" untuk hari ini -- tidak perlu dievaluasi lagi
      // sampai hari berganti (effectiveStatus otomatis reset besok).
      if (status == TripStatus.arrivedAuto ||
          status == TripStatus.arrivedConfirmed ||
          status == TripStatus.delayedAlerted) {
        continue;
      }

      if (status == TripStatus.snoozed &&
          trip.snoozedUntil != null &&
          now.isBefore(trip.snoozedUntil!)) {
        continue; // masih dalam masa tunda, skip dulu
      }

      eligibleTrips.add(trip);
    }

    if (eligibleTrips.isEmpty) {
      return;
    }

    double? resolvedLat = currentLat;
    double? resolvedLng = currentLng;
    if ((resolvedLat == null || resolvedLng == null) &&
        fetchCurrentLocation != null) {
      try {
        final loc = await fetchCurrentLocation();
        if (loc != null) {
          resolvedLat = loc.lat;
          resolvedLng = loc.lng;
        }
      } catch (e) {
        _logger.w('TripMonitorService: gagal ambil lokasi lazy: $e');
      }
    }

    for (final trip in eligibleTrips) {
      final status = trip.effectiveStatus;

      try {
        // --- 1. GPS selalu dicek lebih dulu bila lokasi tersedia. ---
        if (resolvedLat != null && resolvedLng != null) {
          final dest = trip.destinationZone;
          final distance = calculateDistanceMeters(
            resolvedLat,
            resolvedLng,
            dest.latitude,
            dest.longitude,
          );
          if (distance <= dest.radiusMeters) {
            await tripRepository.updateTripStatus(trip.id, TripStatus.arrivedAuto);
            await _sendToGuardians(
              trip: trip,
              chatRepository: chatRepository,
              text: '📍 Auto Check-In: Telah sampai di ${dest.label}',
            );
            _logger.i('Auto check-in (GPS) untuk "${trip.title}"');
            continue;
          }
        }

        // --- 2. Fallback: evaluasi berbasis waktu. ---
        if (trip.expectedTime == null) continue;
        final deadline = _parseDeadline(trip, now);
        if (deadline == null || now.isBefore(deadline)) continue;

        if (status == TripStatus.scheduled || status == TripStatus.snoozed) {
          // Baru pertama kali (atau baru selesai masa tunda) lewat deadline.
          await tripRepository.updateTripStatus(trip.id, TripStatus.delayedWarned);
          final sessionMode =
              await PushNotificationService.getSessionUnlockMode();
          final lockedEnabled =
              await PushNotificationService.getLockedNotificationsEnabledOrNull();
          final policyAction = LockedNotificationPolicy.evaluate(
            isLocked: PushNotificationService.isAppLocked,
            lockedNotificationsEnabled: lockedEnabled,
            kind: LockedNotificationKind.trip,
            sessionMode: sessionMode,
          );
          if (policyAction != LockedNotificationAction.suppressSilent) {
            await NotificationService.showTripConfirmationNotification(
              tripId: trip.id,
              destinationLabel:
                  policyAction == LockedNotificationAction.showGeneric
                      ? 'Mekaar'
                      : trip.destinationZone.label,
              graceMinutes: trip.gracePeriodMinutes,
            );
          }
          _logger.i('Konfirmasi kedatangan ditampilkan untuk "${trip.title}"');
        } else if (status == TripStatus.delayedWarned) {
          final warnedAt = trip.lastTriggeredAt;
          if (warnedAt != null &&
              now.difference(warnedAt) >= confirmationTimeout) {
            final elapsedPastConfirmation =
                now.difference(warnedAt) - confirmationTimeout;
            final currentUserId = SupabaseService().currentUserId;
            if (currentUserId == null) continue;

            final activeIds = await _fetchActiveUnexpiredGuardianIds(
              currentUserId,
            );
            final eligibleAll = filterEligibleTripGuardians(
              tripGuardians: trip.guardians,
              activeUnexpiredGuardianIds: activeIds,
            );

            if (eligibleAll.isEmpty) {
              await tripRepository.updateTripStatus(
                trip.id,
                TripStatus.delayedAlerted,
              );
              continue;
            }

            final prefs = await SharedPreferences.getInstance();
            final dateStamp =
                '${now.year.toString().padLeft(4, '0')}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
            final alertedKey = 'trip_alerted_guardians_${trip.id}_$dateStamp';
            final alreadyNotified =
                (prefs.getStringList(alertedKey) ?? const <String>[]).toSet();

            final pendingGuardians = eligibleAll
                .where((g) => !alreadyNotified.contains(g.guardianId))
                .toList(growable: false);
            final dueNow = filterEligibleTripGuardians(
              tripGuardians: pendingGuardians,
              activeUnexpiredGuardianIds: activeIds,
              elapsedPastAlert: elapsedPastConfirmation,
              enforceDelay: true,
            );

            if (dueNow.isNotEmpty) {
              await _sendToGuardians(
                trip: trip,
                chatRepository: chatRepository,
                text: '⚠️ Peringatan Keterlambatan: Belum check-in di '
                    '${trip.destinationZone.label} (melewati batas waktu '
                    '${trip.gracePeriodMinutes} menit)',
                targetGuardians: dueNow,
                activeGuardianIdsOverride: activeIds,
              );
              for (final g in dueNow) {
                alreadyNotified.add(g.guardianId);
              }
              await prefs.setStringList(alertedKey, alreadyNotified.toList());
              _logger.w(
                'Eskalasi ke ${dueNow.length} Guardian untuk "${trip.title}" (tidak direspons)',
              );
            }

            final allNotified = eligibleAll.every(
              (g) => alreadyNotified.contains(g.guardianId),
            );
            if (allNotified) {
              await tripRepository.updateTripStatus(
                trip.id,
                TripStatus.delayedAlerted,
              );
            }
          }
        }
      } catch (e) {
        _logger.w('Gagal evaluasi trip "${trip.title}": $e');
      }
    }
  }

  static DateTime? _parseDeadline(UserTrip trip, DateTime now) {
    final parts = trip.expectedTime!.split(':');
    if (parts.length < 2) return null;
    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts[1]);
    if (hour == null || minute == null) return null;
    final expected = DateTime(now.year, now.month, now.day, hour, minute);
    return expected.add(Duration(minutes: trip.gracePeriodMinutes));
  }

  static Future<Set<String>> _fetchActiveUnexpiredGuardianIds(
    String currentUserId,
  ) async {
    final supabase = SupabaseService().client;
    final nowUtc = DateTime.now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final rows = await supabase
        .from('guardians')
        .select('guardian_id, status, expires_at')
        .eq('owner_id', currentUserId)
        .eq('status', 'active')
        .or('expires_at.is.null,expires_at.gt.$nowIso');

    return (rows as List<dynamic>)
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
        .toSet();
  }

  static Future<void> _sendToGuardians({
    required UserTrip trip,
    required ChatRepository chatRepository,
    required String text,
    List<TripGuardianPermission>? targetGuardians,
    Set<String>? activeGuardianIdsOverride,
  }) async {
    final supabase = SupabaseService().client;
    final currentUserId = SupabaseService().currentUserId;
    if (currentUserId == null || trip.guardians.isEmpty) return;

    Set<String> activeIds;
    try {
      activeIds =
          activeGuardianIdsOverride ??
          await _fetchActiveUnexpiredGuardianIds(currentUserId);
    } catch (e) {
      _logger.w('Gagal memeriksa relasi guardian aktif untuk trip: $e');
      return;
    }

    final eligibleGuardians =
        targetGuardians ??
        filterEligibleTripGuardians(
          tripGuardians: trip.guardians,
          activeUnexpiredGuardianIds: activeIds,
        );
    if (eligibleGuardians.isEmpty) return;

    List<String> myRoomIds = const [];
    try {
      final roomRes = await supabase
          .from('room_participants')
          .select('room_id')
          .eq('profile_id', currentUserId);
      myRoomIds =
          (roomRes as List<dynamic>).map((r) => r['room_id'] as String).toList();
    } catch (e) {
      _logger.w('Gagal memuat room_participants user saat kirim pesan trip: $e');
      return;
    }
    if (myRoomIds.isEmpty) return;

    for (final guardian in eligibleGuardians) {
      try {
        final matchRes = await supabase
            .from('room_participants')
            .select('room_id')
            .eq('profile_id', guardian.guardianId)
            .filter('room_id', 'in', myRoomIds)
            .maybeSingle();

        if (matchRes != null) {
          final roomId = matchRes['room_id'] as String;
          await chatRepository.sendMessage(roomId, text, type: MessageType.text);
        }
      } catch (e) {
        _logger.w('Gagal kirim pesan trip ke guardian ${guardian.guardianId}: $e');
      }
    }
  }

  /// Rumus Haversine (meter)
  static double calculateDistanceMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const r = 6371000.0;
    final dLat = _toRadians(lat2 - lat1);
    final dLon = _toRadians(lon2 - lon1);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_toRadians(lat1)) *
            math.cos(_toRadians(lat2)) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return r * c;
  }

  static double _toRadians(double degree) => degree * math.pi / 180.0;
}
