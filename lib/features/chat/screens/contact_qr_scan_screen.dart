import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/repositories/chat_request_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/block_provider.dart';
import '../providers/chat_provider.dart';

class ContactQrScanScreen extends ConsumerStatefulWidget {
  const ContactQrScanScreen({super.key});

  /// Menangani target pindai QR yang sudah lolos cek diri sendiri/blokir/ditemukan:
  /// bila target terlihat sudah memiliki relasi diterima, tampilkan pemberitahuan
  /// "Sudah menjadi kontak" tanpa membuat permintaan baru. Untuk selebihnya
  /// (termasuk kontak vault di sesi Guest agar anti-oracle), berakhir seragam
  /// dengan status `pending` (semu hanya untuk kontak vault di sesi Guest).
  @visibleForTesting
  static Future<void> handleResolvedTargetScan(
    BuildContext context,
    WidgetRef ref, {
    required String targetUserId,
    required String targetUsername,
    String? targetAvatarUrl,
  }) async {
    try {
      final gate = ref.read(sessionVisibilityGateProvider);
      if (!gate.isUserHiddenInSession(targetUserId)) {
        final alreadyContact = await ref
            .read(chatRequestRepositoryProvider)
            .hasAcceptedRelation(targetUserId);
        if (alreadyContact) {
          if (context.mounted) {
            MekaarSnackbar.info(context, 'Sudah menjadi kontak');
            Navigator.pop(context);
          }
          return;
        }
      }

      await ref
          .read(chatRequestCoordinationServiceProvider)
          .sendOrCreatePendingRequest(
            receiverId: targetUserId,
            invitationNote: 'Terhubung melalui QR Code',
            viaQrCode: true,
            receiverUsername: targetUsername,
            receiverAvatarUrl: targetAvatarUrl,
          );
      if (context.mounted) {
        MekaarSnackbar.success(
          context,
          'Permintaan chat terkirim ke @$targetUsername. Menunggu persetujuan.',
        );
        Navigator.pop(context);
      }
    } on AlreadyContactException {
      if (context.mounted) {
        MekaarSnackbar.info(context, 'Sudah menjadi kontak');
        Navigator.pop(context);
      }
    } catch (e) {
      if (context.mounted) {
        if (ChatRequestCoordinationService.isAlreadyContactError(e)) {
          MekaarSnackbar.info(context, 'Sudah menjadi kontak');
          Navigator.pop(context);
          return;
        }
        MekaarSnackbar.error(
          context,
          'Gagal mengirim undangan: ${ErrorResolver.resolve(e)}',
        );
        Navigator.pop(context);
      }
    }
  }

  @override
  ConsumerState<ContactQrScanScreen> createState() =>
      _ContactQrScanScreenState();
}

class _ContactQrScanScreenState extends ConsumerState<ContactQrScanScreen> {
  final MobileScannerController _controller = MobileScannerController();
  bool _isProcessing = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _extractUserId(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    const prefix = 'mekaar://user/';
    if (value.startsWith(prefix)) {
      final userId = value.substring(prefix.length).trim();
      return userId.isNotEmpty ? userId : null;
    }
    return null;
  }

  Future<void> _handleDetect(BarcodeCapture capture) async {
    if (_isProcessing) return;
    final raw = capture.barcodes.isEmpty
        ? null
        : capture.barcodes.first.rawValue;
    if (raw == null) return;

    final userId = _extractUserId(raw);
    if (userId == null) return;

    final myId = ref.read(supabaseServiceProvider).currentUserId;
    if (userId == myId) {
      _showError('Tidak bisa memulai chat dengan diri sendiri.');
      return;
    }

    setState(() => _isProcessing = true);
    await _controller.stop();

    try {
      // 1. Cari profil target
      final profile = await ref
          .read(chatRepositoryProvider)
          .searchProfileById(userId);

      if (!mounted) return;

      if (profile == null) {
        _showError('Pengguna tidak ditemukan.');
        await _resumeScanner();
        return;
      }

      // 2. Cek apakah diblokir
      final isBlocked = await ref
          .read(blockRepositoryProvider)
          .isBlocked(userId);

      if (!mounted) return;

      if (isBlocked) {
        _showError('Pengguna ini telah Anda blokir.');
        await _resumeScanner();
        return;
      }

      // 3. Seragam untuk seluruh target (vault/baru/terlihat × master/guest):
      // kirim pending (atau pending semu di guest) dan tutup pemindai.
      final targetUsername = profile['username'] as String? ?? 'User';
      await ContactQrScanScreen.handleResolvedTargetScan(
        context,
        ref,
        targetUserId: userId,
        targetUsername: targetUsername,
        targetAvatarUrl: profile['avatar_url'] as String?,
      );
    } catch (e) {
      if (mounted) {
        _showError('Gagal memproses kode QR. Coba pindai ulang.');
        await _resumeScanner();
      }
    }
  }

  Future<void> _resumeScanner() async {
    if (!mounted) return;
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

  void _showError(String message) {
    MekaarSnackbar.error(context, message);
  }

  @override
  Widget build(BuildContext context) {
    return MekaarScaffold(
      flat: true,
      appBar: const CustomAppBar(title: 'Pindai QR Kontak'),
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
          Positioned(
            left: 24,
            right: 24,
            bottom: 48,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.lg,
                vertical: MekaarSpacing.md,
              ),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(MekaarRadius.md),
              ),
              child: const Text(
                'Arahkan kamera ke kode QR profil teman Anda untuk memulai obrolan.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: Colors.white),
              ),
            ),
          ),
          // Panel pemrosesan: latar kartu gelap solid agar teks StateView
          // (token tema) selalu terbaca di atas feed kamera terang.
          if (_isProcessing)
            ColoredBox(
              color: Colors.black54,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.all(MekaarSpacing.xl),
                  margin: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.xxl,
                  ),
                  decoration: BoxDecoration(
                    color: MekaarColors.cardDark,
                    borderRadius: BorderRadius.circular(MekaarRadius.lg),
                  ),
                  child: const MekaarStateView(
                    pose: MikaPose.neutral,
                    title: 'Memproses kode...',
                    message: 'Mekaar sedang mengenali profil teman Anda.',
                    illustrationSize: 96,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
