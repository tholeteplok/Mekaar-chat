import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/pseudo_pending_request_store.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../providers/chat_provider.dart';
import '../../settings/providers/block_provider.dart';
import '../../auth/providers/auth_provider.dart';
import '../../../data/repositories/chat_request_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../providers/private_vault_provider.dart';
import '../widgets/private_vault_dialogs.dart';

class ContactQrScanScreen extends ConsumerStatefulWidget {
  const ContactQrScanScreen({super.key});

  /// Menangani hasil pindai QR di sesi Guest ketika [targetUserId] adalah kontak vault:
  /// membuat pending semu persisten (bukan dialog buka vault & bukan status `accepted`),
  /// lalu mengembalikan `true` agar alur QR reguler berhenti.
  @visibleForTesting
  static Future<bool> tryHandleHiddenVaultScan(
    BuildContext context,
    WidgetRef ref, {
    required String targetUserId,
    required String targetUsername,
    String? targetAvatarUrl,
    PseudoPendingRequestStore? store,
  }) async {
    final gate = ref.read(sessionVisibilityGateProvider);
    if (!gate.isUserHiddenInSession(targetUserId)) return false;

    final senderId = ref.read(authProvider).user?.id ?? 'me';
    final effectiveStore = store ?? PseudoPendingRequestStore.instance;
    try {
      if (store == null) {
        await ref
            .read(chatRequestCoordinationServiceProvider)
            .sendOrCreatePendingRequest(
              receiverId: targetUserId,
              invitationNote: 'Terhubung melalui QR Code',
              viaQrCode: true,
              receiverUsername: targetUsername,
              receiverAvatarUrl: targetAvatarUrl,
            );
      } else {
        final hasRealPending = await ref
            .read(chatRequestRepositoryProvider)
            .hasActiveOutgoingPending(targetUserId);
        if (hasRealPending) {
          throw const DuplicateChatRequestException();
        }
        await effectiveStore.createPseudoPending(
          senderId: senderId,
          receiverId: targetUserId,
          invitationNote: 'Terhubung melalui QR Code',
          viaQrCode: true,
          receiverUsername: targetUsername,
          receiverAvatarUrl: targetAvatarUrl,
        );
      }
      if (context.mounted) {
        MekaarSnackbar.success(
          context,
          'Permintaan chat terkirim ke @$targetUsername. Menunggu persetujuan.',
        );
      }
    } catch (e) {
      if (context.mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal mengirim undangan: ${ErrorResolver.resolve(e)}',
        );
      }
      rethrow;
    }
    return true;
  }

  @override
  ConsumerState<ContactQrScanScreen> createState() => _ContactQrScanScreenState();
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
        _resumeScanner();
        return;
      }

      // 2. Cek apakah diblokir
      final isBlocked = await ref
          .read(blockRepositoryProvider)
          .isBlocked(userId);

      if (!mounted) return;

      if (isBlocked) {
        _showError('Pengguna ini telah Anda blokir.');
        _resumeScanner();
        return;
      }

      // 2b. Sesi Guest + kontak vault: buat pending semu persisten tanpa dialog buka vault
      final targetUsername = profile['username'] as String? ?? 'User';
      try {
        final handledAsPseudo =
            await ContactQrScanScreen.tryHandleHiddenVaultScan(
              context,
              ref,
              targetUserId: userId,
              targetUsername: targetUsername,
              targetAvatarUrl: profile['avatar_url'] as String?,
            );
        if (handledAsPseudo) {
          if (mounted) Navigator.pop(context);
          return;
        }
      } catch (_) {
        if (mounted) _resumeScanner();
        return;
      }

      // 3. Otomatisasi persetujuan chat via QR Code (tatap muka = implied consent)
      try {
        await ref.read(chatRequestRepositoryProvider).sendChatRequest(
              receiverId: userId,
              invitationNote: 'Terhubung melalui QR Code',
              viaQrCode: true,
            );
      } catch (_) {}

      // 4. Proteksi Private Vault: jika kontak disembunyikan & vault terkunci, wajib verifikasi PIN
      if (!mounted) return;
      final isCloaked = VaultIsolationHelper.isContactCloaked(ref, userId);
      final targetSlot = VaultIsolationHelper.getContactVaultSlot(ref, userId);

      if (isCloaked) {
        final unlocked = await PrivateVaultDialogs.showUnlockPasscodeDialog(
          context,
          ref,
          targetSlot,
        );
        if (!unlocked || !mounted) {
          _resumeScanner();
          return;
        }
      }

      // 5. Daftarkan kontak secara eksplisit & sinkronkan state kontak instan
      await ref.read(userContactsProvider.notifier).addContact(userId);

      // 6. Buat atau dapatkan room chat personal
      final roomId = await ref
          .read(chatRoomsProvider.notifier)
          .getOrCreateRoom(
            userId,
            'normal',
            screenshotEnabled: ref.read(screenshotBlockProvider),
          );

      if (mounted) {
        Navigator.pop(context); // Tutup scanner
        Navigator.pushReplacementNamed(
          context,
          AppRoutes.chat,
          arguments: {
            'chatId': roomId,
            'chatName': profile['full_name'] as String? ??
                profile['username'] as String? ??
                'User',
            'chatAvatar': (profile['full_name'] as String? ??
                profile['username'] as String? ??
                'U')[0],
            'chatAvatarUrl': profile['avatar_url'] as String?,
            'isGuardian': false,
            'otherUserId': userId,
          },
        );
      }
    } catch (e) {
      if (mounted) {
        _showError('Gagal memproses kode QR. Coba pindai ulang.');
        _resumeScanner();
      }
    }
  }

  void _resumeScanner() {
    setState(() => _isProcessing = false);
    _controller.start();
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
                  margin: const EdgeInsets.symmetric(horizontal: MekaarSpacing.xxl),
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
