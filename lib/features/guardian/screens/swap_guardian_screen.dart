import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_section_header.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_pin_keypad.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../providers/guardian_provider.dart';
import '../../../data/models/guardian_model.dart';
import '../../auth/providers/auth_provider.dart';

class SwapGuardianScreen extends ConsumerStatefulWidget {
  final Guardian guardian;

  const SwapGuardianScreen({super.key, required this.guardian});

  @override
  ConsumerState<SwapGuardianScreen> createState() => _SwapGuardianScreenState();
}

class _SwapGuardianScreenState extends ConsumerState<SwapGuardianScreen> {
  static const String _backspaceKey = 'backspace';
  // Izin untuk arah sebaliknya (B menjaga A)
  bool _gpsForB = true;
  bool _micForB = false;
  bool _videoForB = false;

  // Konfirmasi PIN
  String _pin = '';
  bool _isPinConfirming = false;
  bool _isLoading = false;
  static const int _pinLength = 6;

  void _handlePinKey(String key) {
    HapticService.trigger(MekaarHapticIntent.selection);
    if (key == _backspaceKey) {
      if (_pin.isNotEmpty) {
        setState(() => _pin = _pin.substring(0, _pin.length - 1));
      }
      return;
    }
    if (_pin.length < _pinLength) {
      setState(() => _pin += key);
      if (_pin.length == _pinLength) _verifyAndSwap();
    }
  }

  Future<void> _verifyAndSwap() async {
    setState(() => _isLoading = true);

    // Konfirmasi tukar posisi hanya menerima PIN master sesi aktif:
    // PIN guest tidak boleh mengubah sesi master menjadi guest dari
    // layar ini (lapis kedua di atas teardown terpusat validatePIN).
    final isValid = await ref
        .read(authProvider.notifier)
        .validatePIN(_pin, allowDecoy: false);
    if (!isValid) {
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _pin = '';
        _isLoading = false;
      });
      if (mounted) {
        MekaarSnackbar.error(context, 'PIN salah. Silakan coba lagi.');
      }
      return;
    }

    // PIN valid — kirim permintaan tukar posisi
    try {
      final newPermissions = {
        'gps': _gpsForB,
        'mic': _micForB,
        'video': _videoForB,
      };
      await ref
          .read(guardianProvider.notifier)
          .initiateRoleSwap(
            widget.guardian.id,
            newPermissions: newPermissions,
          );
      if (mounted) {
        MekaarSnackbar.success(
          context,
          'Permintaan Tukar Posisi dikirim ke ${widget.guardian.name}!',
        );
        Navigator.popUntil(
          context,
          (route) => route.isFirst || route.settings.name == '/guardian',
        );
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal: ${e.toString().replaceAll('Exception: ', '')}',
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MekaarScaffold(
      flat: true,
      appBar: const MekaarTopBar(
        title: 'Tukar Posisi',
        subtitle: 'Saling menjaga satu sama lain',
      ),
      body: _isPinConfirming ? _buildPinConfirmView() : _buildPermissionsView(),
    );
  }

  Widget _buildPermissionsView() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Info Banner
          MekaarBanner(
            margin: EdgeInsets.zero,
            padding: const EdgeInsets.all(16),
            color: AppColors.blue,
            icon: SolarIconsOutline.refresh,
            content: Text(
              '${widget.guardian.name} juga menjadi Guardian Anda. Kedua pihak harus menyetujui.',
              style: MekaarTypography.bodySM.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
            ),
          ),

          // Existing direction
          const MekaarSectionHeader(
            title: 'Arah Saat Ini (A → B)',
            padding: EdgeInsets.only(left: 4, top: 20, bottom: 8),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Row(
              children: [
                Avatar(
                  initial: widget.guardian.name.isNotEmpty
                      ? widget.guardian.name[0]
                      : 'U',
                  imageUrl: widget.guardian.avatarUrl,
                  size: 40,
                  isGuardian: true,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.guardian.name,
                        style: MekaarTypography.labelLG,
                      ),
                      Text(
                        'menjaga Anda saat ini',
                        style: MekaarTypography.bodySM,
                      ),
                    ],
                  ),
                ),
                Row(
                  children: [
                    _miniChip(
                      'GPS',
                      widget.guardian.permissions['gps'] ?? false,
                    ),
                    const SizedBox(width: 4),
                    _miniChip(
                      'Mic',
                      widget.guardian.permissions['mic'] ?? false,
                    ),
                    const SizedBox(width: 4),
                    _miniChip(
                      'Video',
                      widget.guardian.permissions['video'] ?? false,
                    ),
                  ],
                ),
              ],
            ),
          ),

          // New direction
          MekaarSectionHeader(
            title: 'Arah Baru (B → A)',
            subtitle: 'Pilih izin yang diberikan kepada Anda saat Anda menjadi guardian untuk ${widget.guardian.name}.',
            padding: const EdgeInsets.only(left: 4, top: 20, bottom: 8),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 0),
            child: Column(
              children: [
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  activeThumbColor: Theme.of(context).colorScheme.primary,
                  activeTrackColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.4),
                  title: Text(
                    'Lacak Lokasi GPS',
                    style: MekaarTypography.labelLG,
                  ),
                  subtitle: Text(
                    'Anda bisa melihat lokasi ${widget.guardian.name} saat SOS aktif.',
                    style: MekaarTypography.bodySM,
                  ),
                  value: _gpsForB,
                  onChanged: (v) => setState(() => _gpsForB = v),
                ),
                const MekaarCardDivider(fullWidth: true),
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  activeThumbColor: Theme.of(context).colorScheme.primary,
                  activeTrackColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.4),
                  title: Text(
                    'Akses Mikrofon',
                    style: MekaarTypography.labelLG,
                  ),
                  subtitle: Text(
                    'Anda bisa mendengar audio sekitar perangkat ${widget.guardian.name} saat SOS.',
                    style: MekaarTypography.bodySM,
                  ),
                  value: _micForB,
                  onChanged: (v) => setState(() => _micForB = v),
                ),
                const MekaarCardDivider(fullWidth: true),
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  activeThumbColor: Theme.of(context).colorScheme.primary,
                  activeTrackColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.4),
                  title: Text(
                    'Akses Kamera (Video Darurat)',
                    style: MekaarTypography.labelLG,
                  ),
                  subtitle: Text(
                    'Anda dapat mengirim video darurat ke guardian saat SOS.',
                    style: MekaarTypography.bodySM,
                  ),
                  value: _videoForB,
                  onChanged: (v) => setState(() => _videoForB = v),
                ),
              ],
            ),
          ),

          const SizedBox(height: 32),

          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton.icon(
              icon: const Icon(SolarIconsOutline.lock),
              label: Text(
                'Lanjutkan & Konfirmasi dengan PIN',
                style: MekaarTypography.buttonLG.copyWith(color: Colors.white),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.primary,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => setState(() => _isPinConfirming = true),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPinConfirmView() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
      child: Column(
        children: [
          const Spacer(),
          Icon(
            SolarIconsOutline.lock,
            size: 52,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(height: 16),
          Text('Konfirmasi dengan PIN', style: MekaarTypography.headingMD),
          const SizedBox(height: 8),
          Text(
            'Masukkan PIN 6 digit Anda untuk mengonfirmasi permintaan Tukar Posisi.',
            textAlign: TextAlign.center,
            style: MekaarTypography.bodyMD,
          ),
          const SizedBox(height: 36),
          // PIN dots
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(
              _pinLength,
              (index) => Container(
                width: 14,
                height: 14,
                margin: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppColors.blue.withValues(alpha: 0.5),
                    width: 2,
                  ),
                  color: _pin.length > index
                      ? AppColors.blue
                      : Colors.transparent,
                ),
              ),
            ),
          ),
          const Spacer(),
          if (_isLoading)
            const MekaarStateView(
              pose: MikaPose.neutral,
              title: 'Memproses perubahan...',
              message: 'Tunggu sebentar ya, Mekaar menyimpan pengaturan Anda.',
              illustrationSize: 96,
            )
          else
            MekaarPinKeypad(
              onKeyTap: _handlePinKey,
              backspaceKey: _backspaceKey,
              buttonHeight: 66,
            ),
          const SizedBox(height: 24),
          TextButton(
            onPressed: () => setState(() {
              _isPinConfirming = false;
              _pin = '';
            }),
            child: Text(
              'Kembali',
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  Widget _miniChip(String label, bool enabled) {
    return MekaarBadge(
      label: label,
      color: enabled
          ? MekaarColors.successTextOf(context)
          : MekaarColors.textMutedOf(context),
      outlined: !enabled,
    );
  }
}
