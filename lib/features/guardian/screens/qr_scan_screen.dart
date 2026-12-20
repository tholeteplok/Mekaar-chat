import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/constants/colors.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/avatar.dart';
import '../providers/guardian_provider.dart';

// Layar pemindai QR: pindai kode teman → preview profil → atur izin →
// kirim undangan guardian (relasi pending, pemilik QR tetap harus accept).
class QrScanScreen extends ConsumerStatefulWidget {
  const QrScanScreen({super.key});

  @override
  ConsumerState<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends ConsumerState<QrScanScreen> {
  final MobileScannerController _controller = MobileScannerController();
  bool _isProcessing = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _extractToken(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    const prefix = 'mekaar://invite/';
    if (value.startsWith(prefix)) {
      final token = value.substring(prefix.length).trim();
      return token.length >= 16 ? token : null;
    }
    // Terima juga token mentah (hasil "Salin Kode").
    return value.length >= 16 ? value : null;
  }

  Future<void> _handleDetect(BarcodeCapture capture) async {
    if (_isProcessing) return;
    final raw = capture.barcodes.isEmpty
        ? null
        : capture.barcodes.first.rawValue;
    if (raw == null) return;

    final token = _extractToken(raw);
    if (token == null) return;

    setState(() => _isProcessing = true);
    await _controller.stop();

    var popped = false;
    try {
      final profile = await ref
          .read(guardianRepositoryProvider)
          .previewInviteToken(token);
      if (!mounted) return;
      if (profile == null) {
        _showError('Kode undangan tidak valid atau sudah diperbarui.');
        return;
      }
      final sent = await _showInviteSheet(profile, token);
      if (sent == true && mounted) {
        popped = true;
        Navigator.pop(context, true);
        return;
      }
    } catch (e) {
      if (mounted) {
        _showError(
          e.toString().replaceAll('Exception: ', ''),
        );
      }
    } finally {
      if (mounted && !popped) {
        setState(() => _isProcessing = false);
        try {
          await _controller.start();
        } catch (_) {
          if (mounted) {
            _showError(
              'Gagal melanjutkan kamera pemindai. Coba buka ulang layar ini.',
            );
          }
        }
      }
    }
  }

  void _showError(String message) {
    if (mounted) {
      MekaarSnackbar.error(context, message);
    }
  }

  Future<bool?> _showInviteSheet(
    Map<String, dynamic> profile,
    String token,
  ) {
    bool gps = true;
    bool mic = false;
    bool video = false;
    bool sending = false;

    final name =
        profile['full_name'] as String? ??
        profile['username'] as String? ??
        'User';
    final username = profile['username'] as String? ?? '';

    return MekaarBottomSheet.show<bool?>(
      showDragHandle: true,
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return Padding(
              padding: EdgeInsets.only(
                left: 24,
                right: 24,
                top: 24,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Avatar(
                        initial: name,
                        imageUrl: profile['avatar_url'] as String?,
                        size: 56,
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              name,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: MekaarColors.textPrimaryOf(context),
                              ),
                            ),
                            if (username.isNotEmpty)
                              Text(
                                '@$username',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: MekaarColors.textSecondaryOf(context),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Izin Keamanan (hanya aktif saat SOS Anda):',
                    style: TextStyle(
                      fontSize: 13,
                      color: MekaarColors.textSecondaryOf(context),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Lacak Lokasi (GPS)'),
                    value: gps,
                    onChanged: (v) => setSheetState(() => gps = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Akses Mikrofon (Audio)'),
                    value: mic,
                    onChanged: (v) => setSheetState(() => mic = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Akses Kamera (Video Darurat)'),
                    value: video,
                    onChanged: (v) => setSheetState(() => video = v),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: sending
                          ? null
                          : () async {
                              final confirmed =
                                  await MekaarDialog.showConfirmation<bool>(
                                context: context,
                                icon: const Icon(
                                  SolarIconsOutline.infoCircle,
                                  color: MekaarColors.guardianTeal,
                                ),
                                title: 'Catatan Penting',
                                message:
                                    'Dengan menambahkan Guardian via QR, Anda memberikan izin kepada orang ini untuk memantau keberadaan Anda HANYA saat Anda mengaktifkan tombol SOS.\n\n'
                                    'Guardian TIDAK BISA memantau Anda secara diam-diam. Akses hanya tersedia saat SOS aktif dan tercatat di Riwayat SOS.',
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(context, false),
                                    child: const Text('Batal'),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(context, true),
                                    child: const Text(
                                      'Saya Mengerti, Kirim',
                                      style: TextStyle(
                                        color: MekaarColors.softCoral,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              );
                              if (confirmed != true) return;

                              setSheetState(() => sending = true);
                              try {
                                await ref
                                    .read(guardianRepositoryProvider)
                                    .redeemInviteToken(token, {
                                      'gps': gps,
                                      'mic': mic,
                                      'video': video,
                                    });
                                await ref
                                    .read(guardianProvider.notifier)
                                    .refreshGuardians();
                                if (ctx.mounted) {
                                  Navigator.pop(ctx, true);
                                }
                                if (mounted) {
                                  MekaarSnackbar.success(
                                    context,
                                    'Undangan Guardian berhasil dikirim!',
                                  );
                                }
                              } catch (e) {
                                setSheetState(() => sending = false);
                                if (ctx.mounted) {
                                  MekaarSnackbar.error(
                                    ctx,
                                    e.toString().replaceAll(
                                      'Exception: ',
                                      '',
                                    ),
                                  );
                                }
                              }
                            },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Theme.of(ctx).colorScheme.primary,
                        foregroundColor: Theme.of(ctx).colorScheme.onPrimary,
                        shape: const StadiumBorder(),
                      ),
                      child: sending
                          ? SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                color: Theme.of(ctx).colorScheme.onPrimary,
                                strokeWidth: 2,
                              ),
                            )
                          : const Text('Kirim Undangan'),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return MekaarScaffold(
      flat: true,
      appBar: const CustomAppBar(title: 'Pindai Kode QR'),
      body: Stack(
        children: [
          MobileScanner(controller: _controller, onDetect: _handleDetect),
          Center(
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                border: Border.all(color: MekaarColors.softCoral, width: 3),
                borderRadius: BorderRadius.circular(24),
              ),
            ),
          ),
          const Positioned(
            left: 24,
            right: 24,
            bottom: 48,
            child: Text(
              'Arahkan kamera ke kode QR milik teman terpercaya Anda.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.white),
            ),
          ),
          if (_isProcessing)
            const ColoredBox(
              color: Colors.black54,
              child: Center(
                child: MekaarStateView(
                  pose: MikaPose.neutral,
                  title: 'Memproses kode...',
                  message: 'Mekaar sedang memeriksa undangan Anda.',
                  illustrationSize: 96,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
