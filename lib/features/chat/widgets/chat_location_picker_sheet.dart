import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/shadows.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_map_preview.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/services/location_service.dart';
import '../../../data/services/nominatim_service.dart';
import '../providers/chat_provider.dart';

/// Bottom sheet pengiriman lokasi interaktif ala Telegram/WhatsApp.
///
/// Memungkinkan pengguna menggeser pin di peta, melihat alamat hasil reverse
/// geocoding OSM Nominatim, mengirim titik lokasi terpilih, atau menyiarkan/
/// menghentikan *Lokasi Live* (5m / 15m / 1 jam / 8 jam).
class ChatLocationPickerSheet extends ConsumerStatefulWidget {
  final String chatId;
  final Future<void> Function({double? latitude, double? longitude})?
  onSendLocation;
  final Future<void> Function(int durationMinutes)? onShareLiveLocation;

  const ChatLocationPickerSheet({
    super.key,
    required this.chatId,
    this.onSendLocation,
    this.onShareLiveLocation,
  });

  static Future<void> show({
    required BuildContext context,
    required String chatId,
    Future<void> Function({double? latitude, double? longitude})?
    onSendLocation,
    Future<void> Function(int durationMinutes)? onShareLiveLocation,
  }) {
    return MekaarBottomSheet.show<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => ChatLocationPickerSheet(
        chatId: chatId,
        onSendLocation: onSendLocation,
        onShareLiveLocation: onShareLiveLocation,
      ),
    );
  }

  @override
  ConsumerState<ChatLocationPickerSheet> createState() =>
      _ChatLocationPickerSheetState();
}

class _ChatLocationPickerSheetState
    extends ConsumerState<ChatLocationPickerSheet> {
  static const LatLng _fallbackJakarta = LatLng(-6.2088, 106.8456);
  static const List<(int minutes, String label)> _liveDurations = [
    (5, '5 mnt'),
    (15, '15 mnt'),
    (60, '1 jam'),
    (480, '8 jam'),
  ];

  final MapController _mapController = MapController();
  final NominatimService _nominatim = NominatimService();

  LatLng _selectedPoint = _fallbackJakarta;
  String? _resolvedAddress;
  bool _isLoadingGps = true;
  bool _isResolvingAddress = false;
  bool _isSubmitting = false;
  int _selectedDurationMinutes = 15;

  @override
  void initState() {
    super.initState();
    _loadCurrentLocation();
  }

  @override
  void dispose() {
    _nominatim.dispose();
    _mapController.dispose();
    super.dispose();
  }

  Future<void> _loadCurrentLocation() async {
    if (mounted) setState(() => _isLoadingGps = true);
    try {
      final loc = await LocationService.getCurrentLocation();
      if (!mounted) return;
      if (loc != null) {
        final gpsPoint = LatLng(loc.latitude, loc.longitude);
        setState(() {
          _selectedPoint = gpsPoint;
          _resolvedAddress = null;
          _isLoadingGps = false;
        });
        try {
          _mapController.move(gpsPoint, 16.5);
        } catch (_) {}
        return;
      }
    } catch (_) {}

    if (mounted) {
      setState(() {
        _resolvedAddress = null;
        _isLoadingGps = false;
      });
    }
  }

  void _onPinMoved(LatLng target, {bool recenterMap = false}) {
    setState(() {
      _selectedPoint = target;
      _resolvedAddress = null;
    });
    if (recenterMap) {
      try {
        _mapController.move(target, 16.5);
      } catch (_) {}
    }
  }

  Future<void> _resolveAddressManually() async {
    if (_isResolvingAddress) return;
    setState(() => _isResolvingAddress = true);
    final address = await _nominatim.reverseGeocode(
      _selectedPoint.latitude,
      _selectedPoint.longitude,
    );
    if (!mounted) return;
    setState(() {
      _resolvedAddress = address;
      _isResolvingAddress = false;
    });
  }

  Future<void> _sendSelected() async {
    if (_isSubmitting || widget.onSendLocation == null) return;
    setState(() => _isSubmitting = true);
    HapticService.trigger(MekaarHapticIntent.selection);
    final target = _selectedPoint;
    if (mounted) Navigator.pop(context);
    await widget.onSendLocation!(
      latitude: target.latitude,
      longitude: target.longitude,
    );
  }

  Future<void> _startLiveShare() async {
    if (_isSubmitting || widget.onShareLiveLocation == null) return;
    setState(() => _isSubmitting = true);
    HapticService.trigger(MekaarHapticIntent.success);
    final duration = _selectedDurationMinutes;
    if (mounted) Navigator.pop(context);
    await widget.onShareLiveLocation!(duration);
  }

  Future<void> _stopLiveShare() async {
    HapticService.trigger(MekaarHapticIntent.warning);
    final activeLive = ref.read(activeLiveLocationProvider);
    final choice = await MekaarDialog.showStopLiveLocationDialog(
      context: context,
    );
    if (choice == null || !mounted) return;
    final actions = ref.read(chatActionsProvider);
    try {
      if (choice == StopLiveLocationAction.stopAndDelete &&
          activeLive != null) {
        await actions.deleteMessageForEveryone(
          activeLive.messageId,
          roomId: activeLive.roomId,
        );
      } else {
        await actions.stopLiveLocationShare();
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal menghentikan lokasi live: $e',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeLive = ref.watch(activeLiveLocationProvider);
    final isLiveInThisRoom =
        activeLive != null && activeLive.roomId == widget.chatId;
    final coordLabel =
        '${_selectedPoint.latitude.toStringAsFixed(5)}, '
        '${_selectedPoint.longitude.toStringAsFixed(5)}';
    final addressSubtitle = _isResolvingAddress
        ? 'Mencari nama lokasi...'
        : (_resolvedAddress ?? coordLabel);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          MekaarSpacing.lg,
          0,
          MekaarSpacing.lg,
          MekaarSpacing.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── Header Sheet ──
            Row(
              children: [
                Text(
                  'Bagikan Lokasi',
                  style: MekaarTypography.headingSM.copyWith(
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Tutup'),
                ),
              ],
            ),
            const SizedBox(height: MekaarSpacing.sm),

            // ── Peta Interaktif + Pin Tengah + Tombol GPS ──
            SizedBox(
              height: 220,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  MekaarMapPreview(
                    center: _selectedPoint,
                    zoom: 16.5,
                    mapController: _mapController,
                    interactive: true,
                    borderRadius: BorderRadius.circular(MekaarRadius.card),
                    onMapTap: (_, latLng) => _onPinMoved(latLng, recenterMap: true),
                    onCenterChanged: (center) => _onPinMoved(center),
                  ),
                  IgnorePointer(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: MekaarColors.sosRed,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2.5),
                            boxShadow: MekaarShadows.floating,
                          ),
                          child: const Icon(
                            SolarIconsBold.mapPoint,
                            color: Colors.white,
                            size: 19,
                          ),
                        ),
                        Container(
                          width: 6,
                          height: 6,
                          margin: const EdgeInsets.only(top: 2),
                          decoration: BoxDecoration(
                            color: MekaarColors.sosRed.withValues(alpha: 0.45),
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    right: MekaarSpacing.md,
                    bottom: MekaarSpacing.md,
                    child: Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Pusatkan ke lokasi GPS saya',
                      onTap: _isLoadingGps ? null : _loadCurrentLocation,
                      child: Material(
                        color: MekaarColors.surfaceOf(context),
                        shape: const CircleBorder(),
                        elevation: 2,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _isLoadingGps ? null : _loadCurrentLocation,
                          child: SizedBox(
                            width: 42,
                            height: 42,
                            child: Center(
                              child: _isLoadingGps
                                  ? SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: MekaarColors.accentOf(context),
                                      ),
                                    )
                                  : Icon(
                                      SolarIconsBold.gps,
                                      size: 20,
                                      color: MekaarColors.accentOf(context),
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: MekaarSpacing.md),

            // ── Aksi 1: Kirim Lokasi Terpilih (Statis) ──
            if (widget.onSendLocation != null)
              CustomCard(
                padding: EdgeInsets.zero,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: _isSubmitting ? null : _sendSelected,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(MekaarRadius.lg),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: MekaarSpacing.lg,
                          vertical: MekaarSpacing.md,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              decoration: BoxDecoration(
                                color: AppColors.blue.withValues(alpha: 0.14),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                SolarIconsBold.mapPoint,
                                color: AppColors.blue,
                                size: 20,
                              ),
                            ),
                            const SizedBox(width: MekaarSpacing.md),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Kirim Lokasi Ini',
                                    style: MekaarTypography.labelLG.copyWith(
                                      color: MekaarColors.textPrimaryOf(context),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    addressSubtitle,
                                    style: MekaarTypography.subtitle.copyWith(
                                      color: MekaarColors.textSecondaryOf(
                                        context,
                                      ),
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              SolarIconsOutline.altArrowRight,
                              size: 18,
                              color: MekaarColors.textMutedOf(context),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Divider(
                      height: 1,
                      thickness: 1,
                      color: MekaarColors.cardBorderOf(context),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: TextButton(
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: MekaarSpacing.lg,
                            vertical: 12,
                          ),
                          minimumSize: const Size(double.infinity, 48),
                          foregroundColor: MekaarColors.accentOf(context),
                        ),
                        onPressed: _isResolvingAddress
                            ? null
                            : _resolveAddressManually,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              SolarIconsOutline.map,
                              size: 16,
                              color: MekaarColors.accentOf(context),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _isResolvingAddress
                                  ? 'Mencari nama area...'
                                  : 'Lihat Nama Area',
                              style: MekaarTypography.labelSM.copyWith(
                                color: MekaarColors.accentOf(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),

            // ── Aksi 2: Bagikan Lokasi Live / Hentikan ──
            if (widget.onShareLiveLocation != null) ...[
              const SizedBox(height: MekaarSpacing.md),
              if (isLiveInThisRoom)
                CustomCard(
                  onTap: _stopLiveShare,
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.lg,
                    vertical: MekaarSpacing.md,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: MekaarColors.sosCoral.withValues(alpha: 0.14),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          SolarIconsOutline.stopCircle,
                          color: MekaarColors.sosCoral,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: MekaarSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Hentikan Berbagi Lokasi Live',
                              style: MekaarTypography.labelLG.copyWith(
                                color: MekaarColors.sosCoral,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Sesi lokasi real-time Anda sedang aktif di obrolan ini',
                              style: MekaarTypography.subtitle.copyWith(
                                color: MekaarColors.textSecondaryOf(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                )
              else
                CustomCard(
                  padding: const EdgeInsets.all(MekaarSpacing.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: MekaarColors.safeTextOf(
                                context,
                              ).withValues(alpha: 0.14),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              SolarIconsBold.gps,
                              color: MekaarColors.safeTextOf(context),
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: MekaarSpacing.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Bagikan Lokasi Live',
                                  style: MekaarTypography.labelLG.copyWith(
                                    color: MekaarColors.textPrimaryOf(context),
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'Pergerakan Anda diperbarui otomatis selama durasi dipilih',
                                  style: MekaarTypography.subtitle.copyWith(
                                    color: MekaarColors.textSecondaryOf(
                                      context,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: MekaarSpacing.md),
                      Wrap(
                        spacing: MekaarSpacing.sm,
                        runSpacing: MekaarSpacing.sm,
                        children: _liveDurations.map((item) {
                          final selected = _selectedDurationMinutes == item.$1;
                          final accent = MekaarColors.safeTextOf(context);
                          return ChoiceChip(
                            label: Text(item.$2),
                            selected: selected,
                            selectedColor: accent,
                            backgroundColor: MekaarColors.surface2Of(context),
                            labelStyle: MekaarTypography.labelSM.copyWith(
                              color: selected
                                  ? Colors.white
                                  : MekaarColors.textPrimaryOf(context),
                            ),
                            onSelected: (_) {
                              HapticService.trigger(MekaarHapticIntent.selection);
                              setState(
                                () => _selectedDurationMinutes = item.$1,
                              );
                            },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: MekaarSpacing.md),
                      ElevatedButton.icon(
                        onPressed: _isSubmitting ? null : _startLiveShare,
                        icon: const Icon(SolarIconsBold.gps, size: 18),
                        label: const Text('Mulai Berbagi Lokasi Live'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: MekaarColors.safeTextOf(context),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              MekaarRadius.base,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
