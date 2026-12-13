import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_pin_keypad.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../widgets/settings_tiles.dart';
import '../../auth/providers/auth_provider.dart';

class DuressPinScreen extends ConsumerStatefulWidget {
  const DuressPinScreen({super.key});

  @override
  ConsumerState<DuressPinScreen> createState() => _DuressPinScreenState();
}

class _DuressPinScreenState extends ConsumerState<DuressPinScreen> {
  bool _isLoading = true;
  bool _enabled = false;
  bool _isEditing = false;
  bool _isSetting = false;
  bool _obscurePin = true;

  String _pin = '';
  String _confirmPin = '';
  bool _isConfirming = false;
  String _status = 'Masukkan Kode Reset Cepat 6 digit.';

  static const int _len = 6;

  @override
  void initState() {
    super.initState();
    _checkStatus();
  }

  Future<void> _checkStatus() async {
    try {
      final enabled = await ref.read(authProvider.notifier).isDuressEnabled();
      if (mounted) {
        setState(() {
          _enabled = enabled;
          _isLoading = false;
          _status = _enabled
              ? 'Kode Reset Cepat aktif.'
              : 'Masukkan Kode Reset Cepat 6 digit.';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _onKey(String key) {
    HapticService.trigger(MekaarHapticIntent.selection);
    if (key == 'Batal') {
      setState(() {
        _isEditing = false;
        _pin = '';
        _confirmPin = '';
        _isConfirming = false;
        _status = 'Kode Reset Cepat aktif.';
      });
      return;
    }
    if (key == '⌫') {
      if (_pin.isNotEmpty) {
        setState(() => _pin = _pin.substring(0, _pin.length - 1));
      }
      return;
    }
    if (_pin.length < _len) {
      setState(() => _pin += key);
      if (_pin.length == _len) {
        _submit();
      }
    }
  }

  Future<void> _submit() async {
    if (!_isConfirming) {
      _confirmPin = _pin;
      setState(() {
        _pin = '';
        _isConfirming = true;
        _status = _isEditing
            ? 'Konfirmasi Kode Reset Cepat 6 digit baru.'
            : 'Konfirmasi Kode Reset Cepat 6 digit.';
      });
      return;
    }

    if (_pin != _confirmPin) {
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _pin = '';
        _isConfirming = false;
        _status = 'Kode tidak cocok. Mulai dari awal.';
      });
      return;
    }

    // Pastikan Duress PIN tidak sama dengan PIN utama
    final isSameAsPrimary =
        await ref.read(authProvider.notifier).validatePIN(_pin, allowDuress: false, allowDecoy: false);
    if (isSameAsPrimary) {
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _pin = '';
        _isConfirming = false;
        _status = 'Kode Reset Cepat tidak boleh sama dengan PIN utama.';
      });
      return;
    }

    // Pastikan Duress PIN tidak sama dengan PIN Tamu
    final isSameAsDecoy =
        await ref.read(authRepositoryProvider).validateDecoyPIN(_pin);
    if (isSameAsDecoy) {
      HapticService.trigger(MekaarHapticIntent.destructive);
      setState(() {
        _pin = '';
        _isConfirming = false;
        _status = 'Kode Reset Cepat tidak boleh sama dengan PIN Tamu.';
      });
      return;
    }

    setState(() => _isSetting = true);
    try {
      await ref.read(authProvider.notifier).setupDuressPIN(_pin);
      if (mounted) {
        final wasEditing = _isEditing;
        setState(() {
          _isSetting = false;
          _enabled = true;
          _isEditing = false;
          _pin = '';
          _confirmPin = '';
          _isConfirming = false;
          _status = 'Kode Reset Cepat aktif.';
        });
        MekaarSnackbar.success(
          context,
          wasEditing
              ? 'Kode Reset Cepat berhasil diperbarui.'
              : 'Kode Reset Cepat berhasil diatur.',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSetting = false);
        MekaarSnackbar.error(context, 'Gagal mengatur Kode Reset Cepat: $e');
      }
    }
  }

  Future<void> _startChangePin() async {
    final isValid = await MekaarPinVerificationSheet.verify(
      context,
      title: 'Verifikasi PIN Utama',
      subtitle: 'Masukkan PIN utama Anda untuk mengubah Kode Reset Cepat',
      allowDuress: false,
      allowDecoy: false,
    );
    if (!mounted || !isValid) return;

    setState(() {
      _isEditing = true;
      _pin = '';
      _confirmPin = '';
      _isConfirming = false;
      _status = 'Masukkan Kode Reset Cepat 6 digit baru.';
    });
  }

  Future<void> _disable() async {
    final isValid = await MekaarPinVerificationSheet.verify(
      context,
      title: 'Nonaktifkan Kode Reset Cepat',
      subtitle: 'Masukkan PIN utama Anda untuk menonaktifkan Kode Reset Cepat',
      allowDuress: false,
      allowDecoy: false,
    );
    if (!mounted || !isValid) return;

    setState(() => _isSetting = true);
    try {
      await ref.read(authProvider.notifier).disableDuressPIN();
      if (mounted) {
        setState(() {
          _isSetting = false;
          _enabled = false;
          _isEditing = false;
          _pin = '';
          _confirmPin = '';
          _isConfirming = false;
          _status = 'Masukkan Kode Reset Cepat 6 digit.';
        });
        MekaarSnackbar.success(context, 'Kode Reset Cepat berhasil dinonaktifkan.');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSetting = false);
        MekaarSnackbar.error(context, 'Gagal menonaktifkan Kode Reset Cepat: $e');
      }
    }
  }

  Widget _buildActiveView() {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context),
              borderRadius: BorderRadius.circular(MekaarRadius.card),
              border: Border.all(
                color: MekaarColors.success.withValues(alpha: 0.35),
                width: 1.5,
              ),
            ),
            child: Column(
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: MekaarColors.successLight,
                    shape: BoxShape.circle,
                  ),
                  child: const Center(
                    child: Icon(
                      SolarIconsOutline.shieldCheck,
                      color: MekaarColors.success,
                      size: 34,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Kode Reset Cepat Aktif',
                  style: MekaarTypography.headingSM.copyWith(
                    color: MekaarColors.successTextOf(context),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Fitur perlindungan darurat sedang aktif untuk akun Anda.',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: MekaarColors.surfaceOf(context),
              borderRadius: BorderRadius.circular(MekaarRadius.card),
              border: Border.all(
                color: MekaarColors.borderOf(context),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  SolarIconsOutline.infoCircle,
                  color: MekaarColors.brandPrimary,
                  size: 22,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Jika Anda dipaksa membuka aplikasi dalam kondisi ancaman, '
                    'masukkan kode ini pada layar kunci.\n\n'
                    'Aplikasi akan membuka tampilan obrolan kosong alami untuk mengelabui pelaku, '
                    'tetapi sistem secara diam-diam memicu sinyal bantuan ke Guardian Anda.',
                    style: MekaarTypography.bodySM.copyWith(
                      color: MekaarColors.textSecondaryOf(context),
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 28),
          ElevatedButton.icon(
            onPressed: _startChangePin,
            icon: const Icon(SolarIconsOutline.pen),
            label: const Text('Ubah Kode Reset Cepat'),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.brandPrimary,
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(50),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
              ),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _disable,
            icon: const Icon(MekaarIcons.delete),
            label: const Text('Nonaktifkan Kode Reset Cepat'),
            style: OutlinedButton.styleFrom(
              foregroundColor: MekaarColors.sosRed,
              side: BorderSide(
                color: MekaarColors.sosRed.withValues(alpha: 0.5),
              ),
              minimumSize: const Size.fromHeight(50),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInputView() {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const ClampingScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: IntrinsicHeight(
              child: Column(
                children: [
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                    child: Column(
                      children: [
                        MekaarBanner(
                          margin: EdgeInsets.zero,
                          padding: const EdgeInsets.all(14),
                          color: MekaarColors.sosRed,
                          icon: SolarIconsOutline.shieldWarning,
                          content: Text(
                            'Kode Reset Cepat TIDAK BOLEH sama dengan PIN utama. '
                            'Saat dimasukkan, aplikasi terbuka normal namun diam-diam memicu sinyal bantuan ke Guardian.',
                            style: MekaarTypography.bodySM.copyWith(
                              color: MekaarColors.sosDeep,
                              fontWeight: FontWeight.w500,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          _status,
                          textAlign: TextAlign.center,
                          style: MekaarTypography.labelLG.copyWith(
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  IconButton(
                    constraints: const BoxConstraints(),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    icon: Icon(
                      _obscurePin
                          ? SolarIconsOutline.eyeClosed
                          : SolarIconsOutline.eye,
                      size: 22,
                      color: MekaarColors.textSecondaryOf(context),
                    ),
                    tooltip: _obscurePin ? 'Tampilkan PIN' : 'Sembunyikan PIN',
                    onPressed: () =>
                        setState(() => _obscurePin = !_obscurePin),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(_len, (i) {
                      final isEntered = _pin.length > i;
                      final isDark = MekaarColors.isDarkContext(context);
                      return Container(
                        margin: const EdgeInsets.symmetric(horizontal: 7),
                        width: 18,
                        height: 18,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: isEntered
                                ? MekaarColors.brandPrimary
                                : MekaarColors.borderOf(context),
                            width: 2,
                          ),
                          color: isEntered
                              ? MekaarColors.textPrimaryOf(context)
                              : Colors.transparent,
                        ),
                        child: (!_obscurePin && isEntered)
                            ? Center(
                                child: Text(
                                  _pin[i],
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: isDark ? Colors.black : Colors.white,
                                  ),
                                ),
                              )
                            : null,
                      );
                    }),
                  ),
                  const Spacer(),
                  // Papan keypad PIN — selalu tampil saat mode input/ubah PIN
                  MekaarPinKeypad(
                    onKeyTap: _onKey,
                    buttonHeight: 64,
                    bottomLeftLabel: _isEditing ? 'Batal' : null,
                    bottomLeftSemanticLabel:
                        _isEditing ? 'Batal ubah PIN darurat' : null,
                    onBottomLeftTap:
                        _isEditing ? () => _onKey('Batal') : null,
                  ),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isEditing,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _isEditing) {
          setState(() {
            _isEditing = false;
            _pin = '';
            _confirmPin = '';
            _isConfirming = false;
            _status = 'Kode Reset Cepat aktif.';
          });
        }
      },
      child: MekaarScaffold(
        flat: true,
        body: SafeArea(
          child: Column(
            children: [
              SettingsTopBar(
                title: _enabled && !_isEditing
                    ? MekaarCopy.quickResetPinTitle
                    : (_isEditing ? 'Ubah ${MekaarCopy.quickResetPinTitle}' : 'Buat ${MekaarCopy.quickResetPinTitle}'),
                onBack: _isEditing
                    ? () {
                        setState(() {
                          _isEditing = false;
                          _pin = '';
                          _confirmPin = '';
                          _isConfirming = false;
                          _status = 'Kode Reset Cepat aktif.';
                        });
                      }
                    : null,
              ),
              Expanded(
                child: _isLoading
                    ? const Center(
                        child: CircularProgressIndicator(),
                      )
                    : _isSetting
                        ? const Center(
                            child: MekaarStateView(
                              pose: MikaPose.neutral,
                              title: 'Memproses Kode Reset Cepat',
                              message:
                                  'Tunggu sebentar, kami mengamankan akun Anda.',
                              illustrationSize: 96,
                              semanticLabel: 'Memproses Kode Reset Cepat',
                            ),
                          )
                        : _enabled && !_isEditing
                            ? _buildActiveView()
                            : _buildInputView(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
