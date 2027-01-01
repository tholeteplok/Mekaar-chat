import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:latlong2/latlong.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/strings.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_map_preview.dart';
import '../../../data/services/alarm_service.dart';
import '../../../core/constants/typography.dart';
import '../../../core/constants/webrtc_config.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/repositories/sos_repository.dart';
import '../../../data/services/location_service.dart';
import '../../../data/services/sos_streaming_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../sos/providers/device_lost_provider.dart';
import '../../sos/providers/sos_provider.dart';
import '../../../data/services/aegis_safety_signature_service.dart';

/// Memeriksa apakah guardian berhak bergabung ke stream media (video/mic) sesi SOS.
bool canGuardianJoinSosMediaStream({
  required String? status,
  DateTime? expiresAt,
  Map<String, dynamic>? permissions,
  DateTime? now,
}) {
  if (!isGuardianRelationActiveAt(
    status: status,
    expiresAt: expiresAt,
    now: now,
  )) {
    return false;
  }
  if (permissions == null) return false;
  return permissions['video'] == true || permissions['mic'] == true;
}

/// Mengembalikan pesan peringatan jika lokasi SOS terakhir melampaui [threshold] (`SG-02`).
String? formatStaleLocationWarning(
  DateTime? updatedAt, {
  DateTime? now,
  Duration threshold = const Duration(minutes: 5),
}) {
  if (updatedAt == null) return null;
  final referenceNow = (now ?? DateTime.now()).toUtc();
  final diff = referenceNow.difference(updatedAt.toUtc());
  if (diff <= threshold) return null;

  final ageText = diff.inHours >= 1
      ? '${diff.inHours} jam lalu'
      : '${diff.inMinutes} menit lalu';
  return 'Lokasi terakhir $ageText — perangkat korban mungkin offline';
}

/// Layar pembaca SOS untuk Guardian.
///
/// Dibuka saat guardian mengetuk notifikasi SOS (FCM maupun realtime).
/// Menampilkan:
/// 1. Feed video & audio WebRTC real-time dari korban (jika korban menyalakan video)
/// 2. Lokasi GPS terakhir & riwayat koordinat darurat
/// 3. Kontrol tombol darurat (Peta & Perintah Sirine Jarak Jauh)
class SOSViewerScreen extends ConsumerStatefulWidget {
  final String sessionId;
  final String? userId;
  final String? userName;
  final String? initialMessage;

  const SOSViewerScreen({
    super.key,
    required this.sessionId,
    this.userId,
    this.userName,
    this.initialMessage,
  });

  @override
  ConsumerState<SOSViewerScreen> createState() => _SOSViewerScreenState();
}

class _SOSViewerScreenState extends ConsumerState<SOSViewerScreen> {
  bool _isLoading = true;
  bool _hasError = false;
  DateTime? _updatedAt;
  Map<String, dynamic>? _ping;
  SosPingSignatureStatus? _signatureStatus;
  String? _sessionStatus;
  String? _sessionEndedReason;
  String? _currentMessage;
  Timer? _autoRefreshTimer;

  // WebRTC Streaming
  SosStreamingService? _streamingService;
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();
  SosStreamState _streamState = SosStreamState.idle;
  String? _streamStatusNote;
  bool _hasRemoteVideo = false;
  bool _hasRemoteAudio = false;

  @override
  void initState() {
    super.initState();
    _currentMessage = widget.initialMessage;
    AlarmService.stopSOSAlarm();
    _initWebRtc();
    _loadPing();

    // Segarkan koordinat otomatis tiap 10 detik
    _autoRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      _loadPing(silent: true);
    });
  }

  Future<void> _initWebRtc() async {
    try {
      await _remoteRenderer.initialize();
      final dynamicTurn =
          TurnCredentialsService.cachedEntry ??
          await TurnCredentialsService.fetchIceServerEntry(
            timeout: const Duration(seconds: 3),
          );
      if (!mounted) return;
      final rtcConfiguration = WebRtcConfig.buildIceConfiguration(
        dynamicTurn: dynamicTurn,
      );
      final service = SosStreamingService(
        Supabase.instance.client,
        configuration: rtcConfiguration,
      );
      _streamingService = service;

      service.onStreamStateChange = (state) {
        if (mounted) setState(() => _streamState = state);
      };

      service.onRemoteStream = (stream) {
        if (mounted) {
          setState(() {
            _remoteRenderer.srcObject = stream;
            _hasRemoteVideo = stream.getVideoTracks().isNotEmpty;
            _hasRemoteAudio = stream.getAudioTracks().isNotEmpty;
          });
        }
      };

      final myUserId = SupabaseService().currentUserId;
      if (myUserId != null) {
        String? ownerId = widget.userId;
        if (ownerId == null || ownerId.isEmpty) {
          final sessionRow = await Supabase.instance.client
              .from('sos_sessions')
              .select('user_id')
              .eq('id', widget.sessionId)
              .maybeSingle();
          ownerId = sessionRow?['user_id'] as String?;
        }

        if (ownerId == null || ownerId.isEmpty) {
          if (mounted) {
            setState(() {
              _streamState = SosStreamState.error;
              _streamStatusNote = 'Izin media tidak diberikan pemilik';
            });
          }
          return;
        }

        if (ownerId != myUserId) {
          final guardianRow = await Supabase.instance.client
              .from('guardians')
              .select('status, expires_at, permissions')
              .eq('owner_id', ownerId)
              .eq('guardian_id', myUserId)
              .maybeSingle();

          final rawExpiry = guardianRow?['expires_at'] as String?;
          final expiresAt =
              rawExpiry != null ? DateTime.tryParse(rawExpiry) : null;
          final rawPerms = guardianRow?['permissions'];
          final permissions = rawPerms is Map
              ? Map<String, dynamic>.from(rawPerms)
              : null;

          final canJoin = canGuardianJoinSosMediaStream(
            status: guardianRow?['status'] as String?,
            expiresAt: expiresAt,
            permissions: permissions,
          );
          if (!canJoin) {
            if (mounted) {
              setState(() {
                _streamState = SosStreamState.error;
                _streamStatusNote = 'Izin media tidak diberikan pemilik';
              });
            }
            return;
          }
        }

        await service.joinStream(
          sessionId: widget.sessionId,
          myUserId: myUserId,
          expectedOwnerUserId: ownerId,
        );
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _autoRefreshTimer?.cancel();
    _streamingService?.cleanUp();
    _remoteRenderer.dispose();
    super.dispose();
  }

  Future<void> _loadPing({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _hasError = false;
      });
    }

    final repo = ref.read(sosRepositoryProvider);
    try {
      final ping = await repo.getLatestLocationPing(widget.sessionId);
      final sessionData = await repo.getSessionById(widget.sessionId);
      if (!mounted) return;

      SosPingSignatureStatus? sigStatus;
      if (ping != null) {
        final senderId = widget.userId ??
            (sessionData != null ? sessionData['user_id'] as String? ?? '' : '');
        sigStatus = await AegisSafetySignatureService.instance
            .verifySessionPingDetailed(
              sessionId: widget.sessionId,
              expectedSenderId: senderId,
              sessionPublicKeyB64: sessionData?['sos_public_key'] as String?,
              ping: ping,
            );
      }

      setState(() {
        _ping = ping;
        _signatureStatus = sigStatus;
        _sessionStatus = sessionData?['status'] as String?;
        _sessionEndedReason = sessionData?['ended_reason'] as String?;
        if (sessionData != null && sessionData['message'] != null) {
          _currentMessage = sessionData['message'] as String?;
        }
        _isLoading = false;
        _updatedAt = DateTime.now();
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _hasError = true;
      });
    }
  }

  String _formatTimestamp(String timestamp) {
    try {
      final dt = DateTime.parse(timestamp).toLocal();
      String two(int n) => n.toString().padLeft(2, '0');
      return '${two(dt.day)}/${two(dt.month)}/${dt.year} ${two(dt.hour)}:${two(dt.minute)}';
    } catch (_) {
      return timestamp;
    }
  }

  Future<void> _openInOpenStreetMap(double lat, double lon) async {
    try {
      final url = Uri.parse(LocationService.getOpenStreetMapUrl(lat, lon));
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Tidak dapat membuka OpenStreetMap.');
    }
  }

  Future<void> _handleTriggerAlarm(String userName) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => MekaarDialog(
        icon: const Icon(
          SolarIconsBold.bellBing,
          color: MekaarColors.sosRed,
          size: 28,
        ),
        title: 'Bunyikan Sirine?',
        message: MekaarCopy.sosSirenConfirmMessage(userName),
        isDestructive: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              'Batal',
              style: TextStyle(color: MekaarColors.textMutedOf(context)),
            ),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            child: const Text('Bunyikan Sirine'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      final victimUserId = widget.userId;
      if (victimUserId == null || victimUserId.isEmpty) {
        MekaarSnackbar.error(
          context,
          'ID korban tidak ditemukan. Tidak dapat mengirim perintah sirine.',
        );
        return;
      }

      try {
        final repo = ref.read(deviceLostRepositoryProvider);
        await repo.sendRemoteCommand(
          targetProfileId: victimUserId,
          targetDeviceId: null, // Broadcast ke semua perangkat korban
          commandType: 'alarm',
          payload: {'sessionId': widget.sessionId},
        );
        if (mounted) {
          MekaarSnackbar.warning(
            context,
            'Perintah sirine darurat dikirim ke perangkat $userName.',
          );
        }
      } catch (e) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Gagal mengirim perintah sirine ke perangkat korban: $e',
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final appBar = CustomAppBar(
      title: 'SOS ${widget.userName ?? 'Darurat'}',
      subtitle: 'Pemantauan darurat real-time',
      actions: [
        IconButton(
          icon: const Icon(SolarIconsOutline.volumeCross),
          tooltip: 'Hentikan Alarm Suara',
          onPressed: () {
            HapticService.trigger(MekaarHapticIntent.selection);
            AlarmService.stopSOSAlarm();
            MekaarSnackbar.info(context, 'Alarm suara darurat dimatikan');
          },
        ),
        IconButton(
          tooltip: 'Muat ulang status SOS',
          icon: const Icon(SolarIconsOutline.refresh),
          onPressed: _isLoading ? null : _loadPing,
        ),
      ],
    );
    return Scaffold(
      appBar: PreferredSize(
        preferredSize: appBar.preferredSizeFor(context),
        child: appBar,
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading && _ping == null) {
      return const MekaarStateView(
        pose: MikaPose.neutral,
        title: 'Memuat Lokasi Darurat',
        message: 'Mengambil koordinat terakhir korban…',
        layout: MekaarStateLayout.centered,
        semanticLabel: 'Memuat lokasi darurat',
      );
    }
    if (_hasError && _ping == null) {
      return _buildMessageState(
        icon: SolarIconsOutline.dangerTriangle,
        message: 'Lokasi darurat tidak dapat dimuat.',
        actionLabel: 'Coba Lagi',
        onPressed: _loadPing,
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadPing(),
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // ── 0. Pesan Darurat Taktis Korban (Prioritas Tertinggi) ──
          _buildTacticalEmergencyBanner(),

          // ── 1. Video Stream Player jika aktif ──
          if (_hasRemoteVideo && _remoteRenderer.srcObject != null) ...[
            _buildVideoStreamCard(),
            const SizedBox(height: 14),
          ] else ...[
            _buildStreamWaitingCard(),
            const SizedBox(height: 14),
          ],

          // ── 2. Info Lokasi GPS ──
          if (_updatedAt != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Diperbarui ${_formatTimestamp(_updatedAt!.toIso8601String())}',
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),

          if (formatStaleLocationWarning(_updatedAt) case final staleWarning?)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: CustomCard(
                margin: EdgeInsets.zero,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    const Icon(
                      MekaarIcons.warning,
                      color: MekaarColors.stealthWarning,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        staleWarning,
                        style: MekaarTypography.caption.copyWith(
                          color: MekaarColors.stealthWarning,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          if (_ping != null) _buildPingCard(),
        ],
      ),
    );
  }

  Widget _buildTacticalEmergencyBanner() {
    if (_currentMessage == null || _currentMessage!.trim().isEmpty) {
      return const SizedBox.shrink();
    }

    final isSilentHiding = _currentMessage!
            .toLowerCase()
            .contains('sembunyi') ||
        _currentMessage!.toLowerCase().contains('jangan telepon');

    return CustomCard(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(14),
      color: isSilentHiding
          ? const Color(0xFF450A0A) // Dark tactical crimson
          : const Color(0xFF422006), // Dark amber
      borderRadius: MekaarRadius.md,
      border: Border.all(
        color: isSilentHiding
            ? const Color(0xFFEF4444)
            : const Color(0xFFF59E0B),
        width: 1.5,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isSilentHiding
                    ? SolarIconsBold.volumeCross
                    : SolarIconsBold.dangerTriangle,
                color: isSilentHiding
                    ? const Color(0xFFFCA5A5)
                    : const Color(0xFFFDE68A),
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isSilentHiding
                      ? '⚠️ PERINGATAN VITAL KORBAN'
                      : 'PESAN DARURAT KORBAN',
                  style: MekaarTypography.labelLG.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: isSilentHiding
                      ? const Color(0xFFDC2626)
                      : const Color(0xFFD97706),
                  borderRadius: BorderRadius.circular(100),
                ),
                child: const Text(
                  'PRIORITAS TINGGI',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(MekaarRadius.sm),
            ),
            child: Text(
              '💬 "${_currentMessage!}"',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w700,
                height: 1.4,
              ),
            ),
          ),
          if (isSilentHiding) ...[
            const SizedBox(height: 8),
            const Row(
              children: [
                Icon(
                  SolarIconsBold.shieldWarning,
                  color: Color(0xFFFCA5A5),
                  size: 14,
                ),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'JANGAN TELEPON KORBAN! Suara ponsel dapat membongkar lokasi sembunyi korban ke pelaku.',
                    style: TextStyle(
                      color: Color(0xFFFECACA),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVideoStreamCard() {
    return CustomCard(
      margin: EdgeInsets.zero,
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(MekaarRadius.lg),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              color: Colors.black87,
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: MekaarColors.sosRed,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Siaran Langsung Korban',
                    style: MekaarTypography.labelSM.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: MekaarColors.sosRed,
                      borderRadius: BorderRadius.circular(MekaarRadius.pill),
                    ),
                    child: const Text(
                      'LIVE',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            AspectRatio(
              aspectRatio: 4 / 3,
              child: RTCVideoView(
                _remoteRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStreamWaitingCard() {
    return CustomCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: MekaarColors.brandPrimary.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(MekaarRadius.sm),
            ),
            child: Icon(
              _hasRemoteAudio && !_hasRemoteVideo
                  ? MekaarIcons.micBold
                  : SolarIconsOutline.videocameraRecord,
              color: _hasRemoteAudio && !_hasRemoteVideo
                  ? MekaarColors.stealthSuccess
                  : MekaarColors.brandPrimary,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _hasRemoteAudio && !_hasRemoteVideo
                      ? 'Audio Langsung Terhubung'
                      : 'Umpan Video Darurat',
                  style: MekaarTypography.bodySM.copyWith(
                    fontWeight: FontWeight.w600,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                Text(
                  _streamStatusNote ??
                      (_hasRemoteAudio && !_hasRemoteVideo
                          ? 'Mendengarkan audio darurat dari korban…'
                          : (_streamState == SosStreamState.waitingForViewer ||
                                  _streamState == SosStreamState.connecting
                              ? 'Menghubungkan ke siaran korban…'
                              : 'Menunggu korban mengaktifkan kamera.')),
                  style: MekaarTypography.caption.copyWith(
                    color: MekaarColors.textMutedOf(context),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageState({
    required IconData icon,
    required String message,
    String? actionLabel,
    VoidCallback? onPressed,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 36, color: MekaarColors.textMutedOf(context)),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textMutedOf(context),
              ),
            ),
            if (actionLabel != null && onPressed != null) ...[
              const SizedBox(height: 16),
              OutlinedButton(onPressed: onPressed, child: Text(actionLabel)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPingCard() {
    final userName = widget.userName ?? 'Korban';
    final ping = _ping!;
    final lat = (ping['latitude'] as num).toDouble();
    final lon = (ping['longitude'] as num).toDouble();
    final timestamp = ping['timestamp'] as String? ?? '';
    final accuracy = (ping['accuracy'] as num?)?.toDouble();

    return CustomCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      userName,
                      style: MekaarTypography.labelLG.copyWith(
                        color: MekaarColors.textPrimaryOf(context),
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Sesi SOS aktif',
                      style: MekaarTypography.bodySM.copyWith(
                        color: MekaarColors.textMutedOf(context),
                      ),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (_sessionStatus == 'auto_ended')
                    const MekaarBadge(
                      label: 'Berakhir Otomatis',
                      color: MekaarColors.warning,
                    )
                  else if (_sessionStatus != null && _sessionStatus != 'active')
                    MekaarBadge(
                      label: _sessionEndedReason == 'cancelled_after_dispatch'
                          ? 'Dibatalkan'
                          : 'SOS Selesai',
                      color: MekaarColors.textMutedOf(context),
                    )
                  else
                    const MekaarBadge(
                      label: 'SOS Aktif',
                      color: MekaarColors.sosRed,
                    ),
                  const SizedBox(height: 4),
                  if (_signatureStatus == SosPingSignatureStatus.verifiedPinned)
                    const MekaarBadge(
                      label: '🛡️ Terverifikasi Ed25519',
                      color: MekaarColors.success,
                    )
                  else if (_signatureStatus ==
                      SosPingSignatureStatus.verifiedTofu)
                    const MekaarBadge(
                      label: '🔐 Terverifikasi (TOFU)',
                      color: MekaarColors.info,
                    )
                  else if (_signatureStatus == SosPingSignatureStatus.mismatch)
                    const MekaarBadge(
                      label: '🚨 Indikasi Spoofing',
                      color: MekaarColors.sosRed,
                    )
                  else
                    const MekaarBadge(
                      label: '⚠️ Tanpa Tanda Tangan (Degraded)',
                      color: MekaarColors.warning,
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Pratinjau Peta Mini Terintegrasi
          ClipRRect(
            borderRadius: BorderRadius.circular(MekaarRadius.md),
            child: SizedBox(
              height: 180,
              width: double.infinity,
              child: Stack(
                children: [
                  MekaarMapPreview(
                    center: LatLng(lat, lon),
                    zoom: 16,
                    interactive: false,
                    radiusMeters: accuracy ?? 50.0,
                    markerChild: const Icon(
                      MekaarIcons.location,
                      color: MekaarColors.sosRed,
                      size: 38,
                    ),
                    onTap: () {
                      Navigator.pushNamed(
                        context,
                        AppRoutes.map,
                        arguments: {
                          'latitude': lat,
                          'longitude': lon,
                          'locationName': 'Lokasi $userName',
                        },
                      );
                    },
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(MekaarSpacing.xs),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            SolarIconsOutline.maximizeSquareMinimalistic,
                            color: Colors.white,
                            size: 12,
                          ),
                          SizedBox(width: 4),
                          Text(
                            'Perbesar',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),

          // Koordinat
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context),
              borderRadius: BorderRadius.circular(MekaarRadius.md),
              border: Border.all(color: MekaarColors.cardBorderOf(context)),
            ),
            child: Column(
              children: [
                _buildInfoRow(
                  SolarIconsOutline.mapPoint,
                  'Latitude',
                  lat.toStringAsFixed(6),
                ),
                const SizedBox(height: 8),
                _buildInfoRow(
                  SolarIconsOutline.mapPoint,
                  'Longitude',
                  lon.toStringAsFixed(6),
                ),
                if (accuracy != null) ...[
                  const SizedBox(height: 8),
                  _buildInfoRow(
                    SolarIconsOutline.gps,
                    'Akurasi',
                    '±${accuracy.toStringAsFixed(1)} m',
                  ),
                ],
                if (timestamp.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  _buildInfoRow(
                    SolarIconsOutline.clockCircle,
                    'Waktu Ping',
                    _formatTimestamp(timestamp),
                  ),
                ],
                if (_signatureStatus != null) ...[
                  const SizedBox(height: 8),
                  _buildInfoRow(
                    switch (_signatureStatus!) {
                      SosPingSignatureStatus.verifiedPinned ||
                      SosPingSignatureStatus.verifiedTofu =>
                        SolarIconsOutline.shieldCheck,
                      SosPingSignatureStatus.unsignedDegraded =>
                        SolarIconsOutline.shieldWarning,
                      SosPingSignatureStatus.mismatch =>
                        SolarIconsOutline.shieldWarning,
                    },
                    'Integritas Sinyal',
                    switch (_signatureStatus!) {
                      SosPingSignatureStatus.verifiedPinned =>
                        'Ed25519 Terverifikasi (Ter-pin)',
                      SosPingSignatureStatus.verifiedTofu =>
                        'Ed25519 Terverifikasi (TOFU)',
                      SosPingSignatureStatus.unsignedDegraded =>
                        'Tanpa Tanda Tangan / Degraded',
                      SosPingSignatureStatus.mismatch =>
                        'Peringatan: Tanda Tangan Tidak Sah',
                    },
                  ),
                ],
                if (_sessionStatus != null && _sessionStatus != 'active') ...[
                  const SizedBox(height: 8),
                  _buildInfoRow(
                    SolarIconsOutline.infoCircle,
                    'Status Sesi',
                    _sessionStatus == 'auto_ended'
                        ? 'Berakhir otomatis (korban diam / batas waktu)'
                        : (_sessionEndedReason == 'cancelled_after_dispatch'
                              ? 'Dibatalkan sesudah terkirim'
                              : 'Diakhiri oleh pengguna'),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Tombol Aksi
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pushNamed(
                      context,
                      AppRoutes.map,
                      arguments: {
                        'latitude': lat,
                        'longitude': lon,
                        'locationName': 'Lokasi $userName',
                      },
                    );
                  },
                  icon: const Icon(SolarIconsOutline.maximizeSquareMinimalistic),
                  label: const Text('Perbesar Peta'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.accentOf(context),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.sm),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => _openInOpenStreetMap(lat, lon),
                icon: const Icon(SolarIconsOutline.link),
                label: const Text('OSM'),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    vertical: 12,
                    horizontal: 14,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Tombol Sirine Peringatan
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => _handleTriggerAlarm(userName),
              icon: const Icon(
                SolarIconsOutline.bellBing,
                color: MekaarColors.sosRed,
              ),
              label: Text(
                'Bunyikan Sirine Peringatan',
                style: TextStyle(color: MekaarColors.sosRed),
              ),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: MekaarColors.sosRed.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(MekaarRadius.sm),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoRow(IconData icon, String label, String value) {
    return Row(
      children: [
        Icon(icon, size: 16, color: MekaarColors.textMutedOf(context)),
        const SizedBox(width: 8),
        Text(
          label,
          style: MekaarTypography.bodySM.copyWith(
            color: MekaarColors.textMutedOf(context),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: MekaarTypography.monoMD.copyWith(
              fontWeight: FontWeight.w600,
              color: MekaarColors.textPrimaryOf(context),
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}