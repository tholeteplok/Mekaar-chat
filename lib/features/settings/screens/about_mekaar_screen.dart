import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/public_urls.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/public_url_launcher.dart';
import '../../../core/widgets/mekaar_bug_report_sheet.dart';
import '../../../core/widgets/mekaar_glass_blur_container.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_update_bottom_sheet.dart';
import '../../../core/widgets/mekaar_crypto_donation_bottom_sheet.dart';
import '../../../data/services/update_service.dart';
import '../widgets/settings_tiles.dart';

class AboutMekaarScreen extends ConsumerStatefulWidget {
  const AboutMekaarScreen({super.key});

  @override
  ConsumerState<AboutMekaarScreen> createState() => _AboutMekaarScreenState();
}

class _AboutMekaarScreenState extends ConsumerState<AboutMekaarScreen> {
  String _currentVersion = 'Memuat...';
  bool _isCheckingUpdate = false;
  AppUpdateInfo? _updateInfo;

  @override
  void initState() {
    super.initState();
    _loadCurrentVersion();
  }

  Future<void> _loadCurrentVersion() async {
    final updateService = ref.read(updateServiceProvider);
    final version = await updateService.getCurrentVersion();
    if (mounted) {
      setState(() {
        _currentVersion = version;
      });
    }
  }
  String _formatDisplayVersion(String rawVersion) {
    if (rawVersion == 'Memuat...') return rawVersion;
    final semver = rawVersion.split('+').first.trim();
    final clean = semver.toLowerCase().startsWith('v')
        ? semver.substring(1).trim()
        : semver;
    return 'v$clean';
  }


  Future<void> _handleCheckUpdate() async {
    if (_isCheckingUpdate) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    setState(() {
      _isCheckingUpdate = true;
      _updateInfo = null;
    });

    final updateService = ref.read(updateServiceProvider);
    final info = await updateService.checkForUpdate(
      currentVersionOverride:
          _currentVersion != 'Memuat...' ? _currentVersion : null,
    );

    if (!mounted) return;

    setState(() {
      _isCheckingUpdate = false;
      _updateInfo = info;
    });

    if (info.errorMessage != null) {
      MekaarSnackbar.error(context, info.errorMessage!);
    } else if (info.hasUpdate) {
      HapticService.trigger(MekaarHapticIntent.success);
      if (kIsWeb || !Platform.isAndroid) {
        MekaarSnackbar.info(
          context,
          'Versi terbaru (${info.latestVersion}) tersedia. Pembaruan iOS dikelola melalui TestFlight / App Store.',
        );
      } else {
        _showUpdateDialog(info);
      }
    } else {
      HapticService.trigger(MekaarHapticIntent.success);
      MekaarSnackbar.success(
        context,
        'Aplikasi Mekaar Anda sudah versi paling mutakhir (${_formatDisplayVersion(_currentVersion)}).',
      );
    }
  }

  void _showUpdateDialog(AppUpdateInfo info) {
    MekaarUpdateBottomSheet.show(
      context: context,
      info: info,
    );
  }

  Widget _buildAboutLinkTile({
    required BuildContext context,
    required Key key,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required Uri url,
  }) {
    return ListTile(
      key: key,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      leading: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: iconColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(MekaarRadius.sm),
        ),
        child: Icon(
          icon,
          color: iconColor,
          size: 20,
        ),
      ),
      title: Text(
        title,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(
          color: MekaarColors.textMutedOf(context),
        ),
      ),
      trailing: Icon(
        SolarIconsOutline.altArrowRight,
        size: 16,
        color: MekaarColors.textMutedOf(context),
      ),
      onTap: () => MekaarPublicUrlLauncher.open(context, url),
    );
  }

  Widget _buildActionHubItem({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color? iconColor,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(MekaarRadius.md),
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MekaarGlassBlurContainer(
            isFloating: true,
            blurSigma: MekaarColors.frostedBlurSigma,
            width: 56,
            height: 56,
            borderRadius: BorderRadius.circular(MekaarRadius.md),
            padding: EdgeInsets.zero,
            border: Border.all(
              color: MekaarColors.frostedBorderOf(context),
              width: 1.0,
            ),
            customColor: MekaarColors.frostedSurfaceOf(context),
            child: Center(
              child: Icon(
                icon,
                size: 22,
                color: iconColor ?? MekaarColors.textPrimaryOf(context),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            style: MekaarTypography.labelSM.copyWith(
              fontWeight: FontWeight.w600,
              color: MekaarColors.frostedSecondaryInkOf(context),
            ),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasNewUpdate = _updateInfo?.hasUpdate ?? false;

    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SettingsTopBar(title: 'Tentang Mekaar'),

            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 8).copyWith(bottom: 36),
                children: [
                  // ── 1. Hero Brand Header (Terpusat & Bersih) ──
                  Center(
                    child: Column(
                      children: [
                        const SizedBox(height: 8),
                        // Logo Squircle
                        Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(MekaarRadius.xl),
                            boxShadow: [
                              BoxShadow(
                                color: AppColors.blue.withValues(alpha: isDark ? 0.25 : 0.15),
                                blurRadius: 20,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(MekaarRadius.xl),
                            child: Image.asset(
                              'assets/logo/app_icon.webp',
                              width: 88,
                              height: 88,
                              fit: BoxFit.contain,
                              errorBuilder: (context, error, stackTrace) => Container(
                                width: 88,
                                height: 88,
                                decoration: BoxDecoration(
                                  color: AppColors.blue.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(MekaarRadius.xl),
                                ),
                                child: const Icon(
                                  SolarIconsBold.shieldCheck,
                                  size: 48,
                                  color: AppColors.blue,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),

                        // Nama Brand
                        Text(
                          'Mekaar',
                          style: MekaarTypography.brandDisplay(
                            fontSize: MekaarTypography.displayLG.fontSize ?? 32,
                            fontWeight: FontWeight.bold,
                            letterSpacing: -0.5,
                          ),
                        ),
                        SizedBox(height: 4),

                        // Subtitle
                        Text(
                          'Privasimu, pilihanmu',
                          style: MekaarTypography.bodyMD.copyWith(
                            color: MekaarColors.textSecondaryOf(context),
                            fontWeight: FontWeight.w500,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        SizedBox(height: 6),

                        // Versi Aplikasi
                        Text(
                          _formatDisplayVersion(_currentVersion),
                          style: MekaarTypography.caption.copyWith(
                            color: MekaarColors.textMutedOf(context),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 16),

                        // ── Status Pembaruan Pill Button ──
                        InkWell(
                          borderRadius: BorderRadius.circular(MekaarRadius.xl),
                          onTap: _isCheckingUpdate
                              ? null
                              : () {
                                  if (hasNewUpdate) {
                                    _showUpdateDialog(_updateInfo!);
                                  } else {
                                    _handleCheckUpdate();
                                  }
                                },
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                            decoration: BoxDecoration(
                              color: hasNewUpdate
                                  ? MekaarColors.sosRed.withValues(alpha: 0.15)
                                  : AppColors.blue.withValues(alpha: isDark ? 0.18 : 0.12),
                              borderRadius: BorderRadius.circular(MekaarRadius.xl),
                              border: Border.all(
                                color: hasNewUpdate
                                    ? MekaarColors.sosRed.withValues(alpha: 0.4)
                                    : AppColors.blue.withValues(alpha: isDark ? 0.4 : 0.25),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_isCheckingUpdate) ...[
                                  const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: AppColors.blue,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  const Text(
                                    'Memeriksa Pembaruan...',
                                    style: TextStyle(
                                      color: AppColors.blue,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ] else if (hasNewUpdate) ...[
                                  const Icon(
                                    SolarIconsBold.cloudUpload,
                                    color: MekaarColors.sosRed,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Pembaruan Tersedia (${_updateInfo!.latestVersion})',
                                    style: const TextStyle(
                                      color: MekaarColors.sosRed,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ] else ...[
                                  const Icon(
                                    SolarIconsBold.refresh,
                                    color: AppColors.blue,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 6),
                                  const Text(
                                    'Cek Pembaruan',
                                    style: TextStyle(
                                      color: AppColors.blue,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),

                  // ── 2. Quick Channels Action Hub (4 Frosted Glass Buttons) ──
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _buildActionHubItem(
                          icon: SolarIconsOutline.letter,
                          label: 'Bantuan',
                          onTap: () => MekaarPublicUrlLauncher.open(
                            context,
                            MekaarPublicUrls.support(),
                          ),
                        ),
                        _buildActionHubItem(
                          icon: SolarIconsOutline.code2,
                          label: 'GitHub',
                          onTap: () => MekaarPublicUrlLauncher.open(
                            context,
                            Uri.parse(MekaarPublicUrls.githubRepo),
                          ),
                        ),
                        _buildActionHubItem(
                          key: const ValueKey('about_report_bug_action'),
                          icon: MekaarIcons.warningCircle,
                          label: MekaarCopy.bugReportActionLabel,
                          onTap: () => MekaarBugReportSheet.show(context),
                        ),
                        _buildActionHubItem(
                          icon: SolarIconsBold.wallet2,
                          label: 'Donasi',
                          iconColor: AppColors.blue,
                          onTap: () => MekaarCryptoDonationBottomSheet.show(context),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),

                  // ── 3. Borderless List (Tautan Situs Publik Resmi Mekaar) ──
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Column(
                      children: [
                        _buildAboutLinkTile(
                          context: context,
                          key: const ValueKey('about_architecture_tile'),
                          icon: SolarIconsBold.shieldKeyhole,
                          iconColor: MekaarColors.safeTeal,
                          title: 'Arsitektur & Keamanan',
                          subtitle: 'Cara kerja enkripsi, dua PIN & batas privasi',
                          url: MekaarPublicUrls.architecture(),
                        ),
                        const SettingsDivider(indent: 68),
                        _buildAboutLinkTile(
                          context: context,
                          key: const ValueKey('about_privacy_tile'),
                          icon: SolarIconsOutline.shieldCheck,
                          iconColor: MekaarColors.primaryOf(context),
                          title: 'Kebijakan Privasi',
                          subtitle: 'Enkripsi ujung ke ujung, retensi data & hak pengguna',
                          url: MekaarPublicUrls.privacy(),
                        ),
                        const SettingsDivider(indent: 68),
                        _buildAboutLinkTile(
                          context: context,
                          key: const ValueKey('about_terms_tile'),
                          icon: SolarIconsOutline.documentText,
                          iconColor: MekaarColors.primaryOf(context),
                          title: 'Syarat Layanan',
                          subtitle: 'Ketentuan penggunaan & lisensi MIT',
                          url: MekaarPublicUrls.terms(),
                        ),
                        const SettingsDivider(indent: 68),
                        _buildAboutLinkTile(
                          context: context,
                          key: const ValueKey('about_permissions_tile'),
                          icon: SolarIconsOutline.lockKeyhole,
                          iconColor: MekaarColors.warnAmber,
                          title: 'Perizinan Perangkat',
                          subtitle: 'Rincian izin kamera, mikrofon, lokasi & lainnya',
                          url: MekaarPublicUrls.permissions(),
                        ),
                        const SettingsDivider(indent: 68),
                        _buildAboutLinkTile(
                          context: context,
                          key: const ValueKey('about_legal_tile'),
                          icon: SolarIconsOutline.infoCircle,
                          iconColor: MekaarColors.safeTeal,
                          title: 'Pusat Legal & Hapus Akun',
                          subtitle: 'Dokumen legal, keamanan & panduan hapus data',
                          url: MekaarPublicUrls.legal(),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: 28),

                  // ── 4. Footer Kriptografi & Lisensi ──
                  Center(
                    child: Text(
                      'Mekaar 2.0 • Private Chat & Safety Network\nOpen-source di bawah Lisensi MIT untuk lingkaran dekat',
                      style: MekaarTypography.caption.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                        height: 1.5,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
