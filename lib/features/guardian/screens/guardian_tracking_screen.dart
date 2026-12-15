import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../data/services/aegis_safety_signature_service.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/location_payload.dart';
import '../../../data/services/alarm_service.dart';
import '../../../data/services/location_service.dart';
import '../../sos/providers/sos_provider.dart';

class GuardianTrackingScreen extends ConsumerStatefulWidget {
  const GuardianTrackingScreen({super.key});

  @override
  ConsumerState<GuardianTrackingScreen> createState() =>
      _GuardianTrackingScreenState();
}

class _GuardianTrackingScreenState
    extends ConsumerState<GuardianTrackingScreen> {
  bool _isLoading = true;
  bool _hasError = false;
  DateTime? _updatedAt;
  List<Map<String, dynamic>> _sessions = [];

  @override
  void initState() {
    super.initState();
    Future.microtask(_loadSessions);
  }

  Future<void> _loadSessions() async {
    setState(() {
      _isLoading = true;
      _hasError = false;
    });

    final repo = ref.read(sosRepositoryProvider);
    final result = <Map<String, dynamic>>[];

    try {
      final rawSessions = await repo.getActiveSessionsForMe();
      final sessions =
          ref.read(sessionVisibilityGateProvider).filterSosSessions(rawSessions);
      for (final session in sessions) {
        final sessionId = session['id'] as String;
        Map<String, dynamic>? ping;
        bool? isSignatureValid;
        try {
          ping = await repo.getLatestLocationPing(sessionId);
          if (ping != null) {
            isSignatureValid =
                await AegisSafetySignatureService.instance.verifySessionPing(
              sessionId: sessionId,
              expectedSenderId: session['user_id'] as String? ?? '',
              sessionPublicKeyB64: session['sos_public_key'] as String?,
              ping: ping,
            );
          }
        } catch (_) {
          result.add({'session': session, 'pingError': true});
          continue;
        }
        result.add({
          'session': session,
          'ping': ping,
          'isSignatureValid': isSignatureValid,
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _hasError = true;
      });
      return;
    }

    if (!mounted) return;
    setState(() {
      _sessions = result;
      _isLoading = false;
      _updatedAt = DateTime.now();
    });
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
        message:
            'Sirine darurat akan dibunyikan pada perangkat untuk membantu menemukan dan memberi sinyal peringatan kepada orang di sekitar $userName.',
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
      await AlarmService.playSOSAlarm();
      if (mounted) {
        MekaarSnackbar.warning(
          context,
          'Sirine peringatan darurat dibunyikan.',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final appBar = CustomAppBar(
      title: 'Lokasi Darurat',
      subtitle: 'Lokasi terakhir dari sesi SOS yang Anda jaga',
      actions: [
        IconButton(
          tooltip: 'Muat ulang lokasi',
          icon: const Icon(SolarIconsOutline.refresh),
          onPressed: _isLoading ? null : _loadSessions,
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
    if (_isLoading) {
      return const MekaarStateView(
        pose: MikaPose.neutral,
        title: 'Memuat Lokasi Darurat',
        message: 'Mengambil sesi SOS yang sedang Anda jaga…',
        layout: MekaarStateLayout.centered,
        semanticLabel: 'Memuat lokasi darurat',
      );
    }
    if (_hasError) {
      return _buildMessageState(
        icon: SolarIconsOutline.dangerTriangle,
        message: 'Lokasi darurat tidak dapat dimuat.',
        actionLabel: 'Coba Lagi',
        onPressed: _loadSessions,
      );
    }
    if (_sessions.isEmpty) {
      return _buildMessageState(
        icon: SolarIconsOutline.shieldCheck,
        message: 'Tidak ada sesi SOS aktif yang sedang Anda jaga.',
      );
    }

    return RefreshIndicator(
      onRefresh: _loadSessions,
      child: ListView.builder(
        padding: const EdgeInsets.all(20),
        itemCount: _sessions.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                'Diperbarui ${_formatDateTime(_updatedAt!)}',
                style: MekaarTypography.bodySM,
              ),
            );
          }
          final item = _sessions[index - 1];
          final session = item['session'] as Map<String, dynamic>;
          final ping = item['ping'] as Map<String, dynamic>?;
          return _buildSessionCard(
            session,
            ping,
            isSignatureValid: item['isSignatureValid'] as bool?,
            pingError: item['pingError'] == true,
          );
        },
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
            SizedBox(height: 12),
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

  String _formatDateTime(DateTime dateTime) {
    final dt = dateTime.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(dt.day)}/${two(dt.month)}/${dt.year} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }

  Widget _buildSessionCard(
    Map<String, dynamic> session,
    Map<String, dynamic>? ping, {
    bool? isSignatureValid,
    bool pingError = false,
  }) {
    final userName = session['user_name'] as String? ?? 'User';
    final userEmail = session['user_email'] as String? ?? '';

    return CustomCard(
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
                      userEmail,
                      style: MekaarTypography.bodySM,
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: MekaarColors.sosLight,
                      borderRadius: BorderRadius.circular(100),
                    ),
                    child: Text(
                      'SOS Aktif',
                      style: MekaarTypography.labelSM.copyWith(
                        color: MekaarColors.sosRed,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  if (isSignatureValid == true)
                    const MekaarBadge(
                      label: '🛡️ Terverifikasi Ed25519',
                      color: MekaarColors.success,
                    )
                  else if (isSignatureValid == false)
                    const MekaarBadge(
                      label: '⚠️ Indikasi Spoofing',
                      color: MekaarColors.sosRed,
                    )
                  else if (ping != null)
                    MekaarBadge(
                      label: 'ℹ️ Telemetri Standar',
                      color: MekaarColors.textMutedOf(context),
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (pingError)
            Row(
              children: [
                Icon(
                  SolarIconsOutline.dangerTriangle,
                  size: 16,
                  color: MekaarColors.warning,
                ),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Koordinat terakhir tidak dapat dimuat. Coba perbarui.',
                    style: MekaarTypography.bodySM,
                  ),
                ),
              ],
            )
          else if (ping == null)
            Row(
              children: [
                Icon(
                  SolarIconsOutline.gps,
                  size: 16,
                  color: MekaarColors.textMutedOf(context),
                ),
                SizedBox(width: 8),
                Text(
                  'Menunggu koordinat...',
                  style: MekaarTypography.bodySM,
                ),
              ],
            )
          else
            _buildPingInfo(ping, isSignatureValid: isSignatureValid),
          const SizedBox(height: 16),
          if (ping != null)
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: Icon(SolarIconsOutline.map, size: 18),
                    label: Text('Lihat di Peta'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: MekaarColors.textPrimaryOf(context),
                      side: BorderSide(color: MekaarColors.borderOf(context)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => Navigator.pushNamed(
                      context,
                      AppRoutes.map,
                      arguments: {
                        'latitude': ping['latitude'] as double,
                        'longitude': ping['longitude'] as double,
                        'locationName': 'Lokasi $userName',
                        'lastUpdatedAtUtc': ping['timestamp'],
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(SolarIconsOutline.globus, size: 18),
                    label: const Text('OpenStreetMap'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: MekaarColors.sosRed,
                      foregroundColor: MekaarColors.surface,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => _openInOpenStreetMap(
                      ping['latitude'] as double,
                      ping['longitude'] as double,
                    ),
                  ),
                ),
              ],
            ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              icon: const Icon(
                SolarIconsOutline.volumeLoud,
                size: 18,
                color: MekaarColors.sosRed,
              ),
              label: const Text(
                'Bunyikan Sirine Peringatan',
                style: TextStyle(
                  color: MekaarColors.sosRed,
                  fontWeight: FontWeight.w600,
                ),
              ),
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: MekaarColors.sosRed),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => _handleTriggerAlarm(userName),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPingInfo(
    Map<String, dynamic> ping, {
    bool? isSignatureValid,
  }) {
    final lat = (ping['latitude'] as num).toDouble();
    final lon = (ping['longitude'] as num).toDouble();
    final timestamp = ping['timestamp'] as String;
    final accuracy = (ping['accuracy'] as num?)?.toDouble();
    final pingUtc = DateTime.tryParse(timestamp)?.toUtc();
    final nowUtc = DateTime.now().toUtc();
    final relLabel = LocationPayload.formatLastUpdated(pingUtc, nowUtc);
    final isStale = LocationPayload.isTimestampStale(pingUtc, nowUtc);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(
              SolarIconsOutline.mapPoint,
              size: 16,
              color: MekaarColors.sosRed,
            ),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                '${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}',
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(context),
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: 6),
        Row(
          children: [
            Icon(
              SolarIconsOutline.clockSquare,
              size: 16,
              color: isStale
                  ? MekaarColors.warning
                  : MekaarColors.textMutedOf(context),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '$relLabel (${_formatTimestamp(timestamp)})',
                style: MekaarTypography.bodySM.copyWith(
                  color: isStale ? MekaarColors.warning : null,
                ),
              ),
            ),
          ],
        ),
        if (isStale) ...[
          const SizedBox(height: 6),
          const MekaarBadge(
            label: 'Lokasi mungkin tidak akurat',
            color: MekaarColors.warning,
            icon: SolarIconsOutline.dangerTriangle,
          ),
        ],
        if (accuracy != null) ...[
          SizedBox(height: 6),
          Row(
            children: [
              Icon(
                SolarIconsOutline.gps,
                size: 16,
                color: MekaarColors.textMutedOf(context),
              ),
              const SizedBox(width: 8),
              Text(
                'Akurasi: ${accuracy.toStringAsFixed(1)} m',
                style: MekaarTypography.bodySM,
              ),
            ],
          ),
        ],
        if (isSignatureValid != null) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(
                isSignatureValid
                    ? SolarIconsOutline.shieldCheck
                    : SolarIconsOutline.shieldWarning,
                size: 16,
                color: isSignatureValid
                    ? MekaarColors.success
                    : MekaarColors.sosRed,
              ),
              const SizedBox(width: 8),
              Text(
                isSignatureValid
                    ? 'Ed25519 Terverifikasi'
                    : 'Peringatan: Tanda Tangan Tidak Sah',
                style: MekaarTypography.bodySM.copyWith(
                  color: isSignatureValid
                      ? MekaarColors.success
                      : MekaarColors.sosRed,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}