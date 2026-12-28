import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/custom_app_bar.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_qr_code.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../auth/providers/auth_provider.dart';

/// MyQrScreen — Layar QR Code Profil & Integrasi Pemindai ala Telegram.
///
/// Menyajikan kartu QR profil dengan avatar melayang (overlapping),
/// penjajaran presisi terhadap tombol aksi, pencegahan identitas ganda,
/// status permanen kode QR, serta berbagi tautan maupun gambar PNG.
class MyQrScreen extends ConsumerStatefulWidget {
  final Future<void> Function(File file, String fileName)? onShareQrImage;
  final Future<Directory> Function()? tempDirProvider;
  final Future<Uint8List?> Function()? captureQrPngBytes;

  const MyQrScreen({
    super.key,
    this.onShareQrImage,
    this.tempDirProvider,
    this.captureQrPngBytes,
  });

  static String payloadFor(String userId) => 'mekaar://user/$userId';

  /// Baris `@username` hanya tampil bila berbeda dengan nama tampil (`B-2`).
  static bool shouldShowUsernameHandle(String displayName, String username) {
    final cleanUsername = username.trim();
    if (cleanUsername.isEmpty) return false;
    return displayName.trim().toLowerCase() != cleanUsername.toLowerCase();
  }

  /// Nama berkas PNG standar untuk berbagi gambar QR (`B-4`).
  static String shareFileNameFor(String username) {
    final sanitized = username
        .trim()
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '');
    final slug = sanitized.isNotEmpty ? sanitized : 'profil';
    return 'mekaar-qr-$slug.png';
  }

  @override
  ConsumerState<MyQrScreen> createState() => _MyQrScreenState();
}

class _MyQrScreenState extends ConsumerState<MyQrScreen> {
  final GlobalKey _qrCaptureKey = GlobalKey();
  bool _isCapturingLightCard = false;
  bool _isSharingImage = false;

  Future<void> _shareQrAsImage(String username, {required bool isDark}) async {
    if (_isSharingImage) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    setState(() {
      _isSharingImage = true;
      _isCapturingLightCard = isDark;
    });

    try {
      final Uint8List? bytes;
      if (widget.captureQrPngBytes != null) {
        bytes = await widget.captureQrPngBytes!();
      } else {
        if (isDark) {
          await WidgetsBinding.instance.endOfFrame.timeout(
            const Duration(milliseconds: 80),
            onTimeout: () {},
          );
        }
        final boundary =
            _qrCaptureKey.currentContext?.findRenderObject()
                as RenderRepaintBoundary?;
        if (boundary == null) {
          throw StateError('Area kartu QR belum siap ditangkap.');
        }

        final image = await boundary.toImage(pixelRatio: 3.0);
        final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        bytes = byteData?.buffer.asUint8List();
      }

      if (bytes == null || bytes.isEmpty) {
        throw StateError('Gagal mengonversi kartu QR menjadi PNG.');
      }

      final tempDir = await (widget.tempDirProvider ?? getTemporaryDirectory)();
      final fileName = MyQrScreen.shareFileNameFor(username);
      final file = File(
        '${tempDir.path}${Platform.pathSeparator}$fileName',
      );
      file.writeAsBytesSync(bytes, flush: true);

      if (mounted) {
        setState(() => _isCapturingLightCard = false);
      }

      if (widget.onShareQrImage != null) {
        await widget.onShareQrImage!(file, fileName);
      } else {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'image/png')],
            fileNameOverrides: [fileName],
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal membagikan gambar QR: $e');
      }
    } finally {
      if (mounted) {
        setState(() {
          _isCapturingLightCard = false;
          _isSharingImage = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final userId = ref.read(supabaseServiceProvider).currentUserId;
    final name = ProfileNameResolver.resolve(
      displayName: authState.profile?.displayName,
      fullName: authState.profile?.fullName,
      username: authState.profile?.username,
      fallback: 'User',
    );
    final username = authState.profile?.username ?? '';
    final avatarUrl = authState.profile?.avatarUrl;

    final isDark = MekaarColors.isDarkContext(context);
    final captureLight = _isCapturingLightCard;
    final effectiveDarkCard = isDark && !captureLight;
    final cardSurfaceColor =
        effectiveDarkCard ? MekaarColors.cardDark : Colors.white;
    final cardTextPrimary = captureLight
        ? MekaarColors.textPrimaryLight
        : MekaarColors.textPrimaryOf(context);
    final cardTextSecondary = captureLight
        ? MekaarColors.textSecondaryLight
        : MekaarColors.textSecondaryOf(context);
    final chipSafeColor = captureLight
        ? MekaarColors.safeTealInk
        : MekaarColors.safeTextOf(context);
    final primaryColor = Theme.of(context).colorScheme.primary;
    final qrForegroundColor = effectiveDarkCard
        ? MekaarColors.stealthCard
        : MekaarColors.textPrimaryLight;
    final showHandle = MyQrScreen.shouldShowUsernameHandle(name, username);

    return MekaarScaffold(
      flat: false,
      appBar: const CustomAppBar(title: 'Kode QR Profil'),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 8.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              'Tunjukkan kode QR ini ke teman Anda agar dapat langsung terhubung dalam obrolan terenkripsi Mekaar Aegis.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: MekaarColors.textSecondaryOf(context),
                height: 1.35,
              ),
            ),
            const SizedBox(height: 8),
            if (userId == null)
              const MekaarStateView(
                pose: MikaPose.neutral,
                title: 'Menyiapkan Kode QR',
                message: 'Menghasilkan kode profil Anda...',
                semanticLabel: 'Memuat kode QR profil',
              )
            else ...[
              // ──── Telegram-Style Overlapping QR Card (A: Rata penuh dengan tombol) ────
              RepaintBoundary(
                key: _qrCaptureKey,
                child: Container(
                  width: double.infinity,
                  color: captureLight ? Colors.white : Colors.transparent,
                  padding: captureLight
                      ? const EdgeInsets.all(12)
                      : EdgeInsets.zero,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.topCenter,
                    children: [
                      SizedBox(
                        key: const ValueKey('my_qr_card'),
                        width: double.infinity,
                        child: CustomCard(
                          margin: const EdgeInsets.only(top: 40),
                          padding: const EdgeInsets.fromLTRB(24, 46, 24, 18),
                          color: cardSurfaceColor,
                          borderRadius: MekaarRadius.xl,
                          border: Border.all(
                            color: effectiveDarkCard
                                ? Colors.white.withValues(alpha: 0.12)
                                : Colors.black.withValues(alpha: 0.08),
                            width: 1,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // QR Image Container (terpusat via MekaarQrCode + logo Mekaar)
                              MekaarQrCode(
                                data: MyQrScreen.payloadFor(userId),
                                size: 210,
                                foregroundColor: qrForegroundColor,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                name,
                                textAlign: TextAlign.center,
                                style: MekaarTypography.headingMD.copyWith(
                                  fontWeight: FontWeight.w800,
                                  color: cardTextPrimary,
                                ),
                              ),
                              if (showHandle) ...[
                                const SizedBox(height: 4),
                                Text(
                                  '@$username',
                                  textAlign: TextAlign.center,
                                  style: MekaarTypography.labelLG.copyWith(
                                    color: primaryColor,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: chipSafeColor.withValues(alpha: 0.10),
                                  borderRadius: BorderRadius.circular(
                                    MekaarRadius.pill,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      SolarIconsBold.shieldCheck,
                                      size: 13,
                                      color: chipSafeColor,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      'Mekaar Aegis E2EE',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: chipSafeColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                MekaarCopy.myQrPermanentNotice,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.3,
                                  color: cardTextSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      // Overlapping Floating Avatar
                      Positioned(
                        top: 0,
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: cardSurfaceColor,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.15),
                                blurRadius: 10,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Avatar(
                            imageUrl: avatarUrl,
                            initial: name,
                            size: 72,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 10),

              // ──── Baris Aksi Berdampingan: Salin Tautan | Bagikan Gambar (B-4) ────
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 46,
                      child: ElevatedButton.icon(
                        key: const ValueKey('copy_qr_link_btn'),
                        onPressed: () {
                          HapticService.trigger(MekaarHapticIntent.success);
                          Clipboard.setData(
                            ClipboardData(text: MyQrScreen.payloadFor(userId)),
                          );
                          MekaarSnackbar.success(
                            context,
                            'Tautan profil berhasil disalin!',
                          );
                        },
                        icon: const Icon(SolarIconsOutline.copy, size: 18),
                        label: const Text(
                          'Salin Tautan',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primaryColor,
                          foregroundColor: Theme.of(context).colorScheme.onPrimary,
                          elevation: 3,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              MekaarRadius.pill,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SizedBox(
                      height: 46,
                      child: OutlinedButton.icon(
                        key: const ValueKey('share_qr_image_btn'),
                        onPressed: _isSharingImage
                            ? null
                            : () => _shareQrAsImage(username, isDark: isDark),
                        icon: _isSharingImage
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: primaryColor,
                                ),
                              )
                            : Icon(
                                SolarIconsOutline.share,
                                size: 18,
                                color: MekaarColors.accentOf(context),
                              ),
                        label: Text(
                          'Bagikan Gambar',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: isDark
                                ? Colors.white
                                : MekaarColors.canvasTop,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          side: BorderSide(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.16)
                                : Colors.black.withValues(alpha: 0.12),
                            width: 1.2,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              MekaarRadius.pill,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 8),

              // ──── Secondary Action (Full Width): Pindai Kode QR Teman ────
              SizedBox(
                width: double.infinity,
                height: 46,
                child: OutlinedButton.icon(
                  key: const ValueKey('scan_qr_friend_btn'),
                  onPressed: () {
                    HapticService.trigger(MekaarHapticIntent.selection);
                    Navigator.pushNamed(context, AppRoutes.contactQrScan);
                  },
                  icon: Icon(
                    SolarIconsOutline.scanner,
                    size: 20,
                    color: MekaarColors.accentOf(context),
                  ),
                  label: Text(
                    'Pindai Kode QR Teman',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: isDark ? Colors.white : MekaarColors.canvasTop,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.16)
                          : Colors.black.withValues(alpha: 0.12),
                      width: 1.2,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.pill),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
