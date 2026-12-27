import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mekaar_glass_blur_container.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_update_bottom_sheet.dart';
import '../../../core/widgets/mekaar_crypto_donation_bottom_sheet.dart';
import '../../../core/widgets/mekaar_permissions_bottom_sheet.dart';
import '../../../core/widgets/mekaar_sliding_segment_bar.dart';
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

  Future<void> _openUrl(String urlString) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final target = urlString.trim().isNotEmpty
        ? urlString.trim()
        : 'https://github.com/tholeteplok/Mekaar_chat';
    final isMail = target.startsWith('mailto:');
    try {
      final uri = Uri.parse(target);
      final launched = await launchUrl(
        uri,
        mode: isMail ? LaunchMode.externalApplication : LaunchMode.externalApplication,
      );
      if (!launched) {
        final fallbackLaunched =
            await launchUrl(uri, mode: LaunchMode.platformDefault);
        if (!fallbackLaunched && !isMail) {
          await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
        }
      }
    } catch (_) {
      try {
        final uri = Uri.parse(target);
        await launchUrl(uri, mode: LaunchMode.platformDefault);
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            isMail
                ? 'Tidak dapat membuka aplikasi email di perangkat ini.'
                : 'Tidak dapat membuka tautan.',
          );
        }
      }
    }
  }

  void _showArchitectureAndPillarsSheet(BuildContext context) {
    HapticService.trigger(MekaarHapticIntent.selection);
    final pillars = [
      (
        tabName: 'Komunikasi',
        pilarTitle: 'Pilar 1: Keamanan Komunikasi',
        subtitle:
            'Data in Motion — Proteksi kriptografi asimetris & privasi jaringan',
        tagline:
            'Menjamin kerahasiaan penuh saat data melintasi jaringan publik tanpa kebocoran jejak metadata komersial.',
        accentColor: MekaarColors.guardianTeal,
        items: [
          (
            icon: SolarIconsBold.shieldKeyhole,
            title: 'Enkripsi Ujung-ke-Ujung',
            desc: 'Pesan dikunci di perangkat Anda dan hanya terbaca lawan bicara.',
          ),
          (
            icon: SolarIconsBold.database,
            title: 'Minim Metadata',
            desc: 'Foto/video dibersihkan dari lokasi dan info kamera; dokumen dikirim utuh.',
          ),
          (
            icon: SolarIconsBold.bellOff,
            title: 'Notifikasi Privat',
            desc: 'Saat terkunci, notifikasi menyembunyikan nama dan isi pesan; SOS tetap berbunyi.',
          ),
          (
            icon: SolarIconsBold.routing,
            title: 'Proteksi IP Panggilan',
            desc: 'Panggilan dapat dirutekan lewat server relay agar alamat IP tidak terlihat lawan.',
          ),
        ],
      ),
      (
        tabName: 'Fisik & SOS',
        pilarTitle: 'Pilar 2: Keselamatan & Respon Krisis',
        subtitle: 'Bantuan darurat saat dibutuhkan',
        tagline:
            'Tanpa pelacakan 24/7 — lokasi hanya terbuka saat darurat atau perjalanan aktif.',
        accentColor: MekaarColors.sosRed,
        items: [
          (
            icon: SolarIconsBold.dangerSquare,
            title: 'SOS Tahan 2 Detik',
            desc: 'Kirim sinyal dan lokasi darurat ringan yang tetap jalan di jaringan lemah.',
          ),
          (
            icon: SolarIconsBold.shieldUser,
            title: 'Jaringan Guardian',
            desc: 'Wali tepercaya memantau lokasi, suara, dan video hanya saat SOS aktif.',
          ),
          (
            icon: SolarIconsBold.mapPointWave,
            title: 'Lokasi Per Sesi',
            desc: 'Berbagi lokasi hanya berlangsung selama darurat atau perjalanan aktif.',
          ),
          (
            icon: SolarIconsBold.radar2,
            title: 'Teman Sekitar',
            desc: 'Menampilkan jarak kasar sesama pengguna aktif tanpa menyimpan riwayat lokasi.',
          ),
        ],
      ),
      (
        tabName: 'Pertahanan',
        pilarTitle: 'Pilar 3: Privasi & Brankas Perangkat',
        subtitle: 'Kontrol akses & pembersihan jejak lokal',
        tagline: 'Dua ruang PIN terbuka dan penghapusan riwayat sesuai kebutuhan Anda.',
        accentColor: MekaarColors.warnAmber,
        items: [
          (
            icon: SolarIconsBold.lockPassword,
            title: 'Model Dua PIN',
            desc: 'PIN utama membuka semua kontak; PIN kedua menyembunyikan kontak tertentu. Kunci otomatis maks 30 menit.',
          ),
          (
            icon: SolarIconsBold.safeSquare,
            title: 'Brankas Kontak',
            desc: 'Sembunyikan kontak dan obrolan pribadi di ruang terkunci.',
          ),
          (
            icon: SolarIconsBold.shieldCross,
            title: 'Anti-Screenshot',
            desc: 'Blokir tangkapan layar dan tampilkan status proteksi di ruang obrolan.',
          ),
          (
            icon: SolarIconsBold.fire,
            title: 'Pembersihan Otomatis',
            desc: 'Hapus riwayat saat keluar ruang atau secara terjadwal setiap hari.',
          ),
        ],
      ),
    ];

    int selectedIndex = 0;

    MekaarBottomSheet.show(
      context: context,
      title: 'Arsitektur & Pilar Pertahanan',
      subtitle: '3 pilar keselamatan fisik & privasi data riil',
      icon: SolarIconsBold.shieldKeyhole,
      iconColor: MekaarColors.guardianTeal,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          final currentPillar = pillars[selectedIndex];

          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.xs),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MekaarSlidingSegmentBar(
                  tabs: pillars.map((p) => p.tabName).toList(),
                  selectedIndex: selectedIndex,
                  onTabSelected: (index) {
                    HapticService.trigger(MekaarHapticIntent.selection);
                    setModalState(() => selectedIndex = index);
                  },
                  margin: EdgeInsets.zero,
                  activeColor: currentPillar.accentColor,
                  height: 36,
                ),
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: currentPillar.accentColor.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(MekaarRadius.md),
                    border: Border.all(
                      color: currentPillar.accentColor.withValues(alpha: 0.20),
                      width: 1,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            SolarIconsBold.infoCircle,
                            size: 15,
                            color: currentPillar.accentColor,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            currentPillar.pilarTitle,
                            style: MekaarTypography.labelMD.copyWith(
                              fontWeight: FontWeight.bold,
                              color: currentPillar.accentColor,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        currentPillar.tagline,
                        style: MekaarTypography.bodySM.copyWith(
                          color: MekaarColors.textPrimaryOf(context),
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        for (int i = 0; i < currentPillar.items.length; i++) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  margin: const EdgeInsets.only(top: 2),
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: currentPillar.accentColor
                                        .withValues(alpha: 0.12),
                                    borderRadius:
                                        BorderRadius.circular(MekaarRadius.sm),
                                  ),
                                  child: Icon(
                                    currentPillar.items[i].icon,
                                    color: currentPillar.accentColor,
                                    size: 18,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        currentPillar.items[i].title,
                                        style: MekaarTypography.bodyMD.copyWith(
                                          fontWeight: FontWeight.bold,
                                          color: MekaarColors.textPrimaryOf(
                                              context),
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        currentPillar.items[i].desc,
                                        style: MekaarTypography.bodySM.copyWith(
                                          color: MekaarColors.textSecondaryOf(
                                              context),
                                          height: 1.4,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (i < currentPillar.items.length - 1)
                            const MekaarCardDivider(fullWidth: true),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
            ),
          );
        },
      ),
    );
  }

  void _showTermsAndPrivacySheet(BuildContext context) {
    HapticService.trigger(MekaarHapticIntent.selection);
    const icons = [
      SolarIconsOutline.shieldKeyhole,
      SolarIconsOutline.forbiddenCircle,
      SolarIconsOutline.keySquare,
      SolarIconsOutline.clockCircle,
      SolarIconsOutline.usersGroupTwoRounded,
    ];
    final items = MekaarCopy.termsItems;
    final terms = [
      for (var i = 0; i < items.length; i++)
        (icon: icons[i], title: items[i].title, desc: items[i].desc),
    ];

    MekaarBottomSheet.show(
      context: context,
      title: 'Syarat Layanan & Privasi',
      subtitle: 'Prinsip perlindungan hukum & zero-knowledge Mekaar',
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.xs),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (int i = 0; i < terms.length; i++) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              margin: const EdgeInsets.only(top: 2),
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: MekaarColors.guardianTeal.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(MekaarRadius.sm),
                              ),
                              child: Icon(
                                terms[i].icon,
                                color: MekaarColors.guardianTeal,
                                size: 18,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    terms[i].title,
                                    style: MekaarTypography.bodyMD.copyWith(
                                      fontWeight: FontWeight.bold,
                                      color: MekaarColors.textPrimaryOf(context),
                                    ),
                                  ),
                                  SizedBox(height: 3),
                                  Text(
                                    terms[i].desc,
                                    style: MekaarTypography.bodySM.copyWith(
                                      color: MekaarColors.textSecondaryOf(context),
                                      height: 1.4,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (i < terms.length - 1)
                        const MekaarCardDivider(fullWidth: true),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Widget _buildActionHubItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color? iconColor,
  }) {
    return Column(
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
          child: InkWell(
            borderRadius: BorderRadius.circular(MekaarRadius.md),
            onTap: onTap,
            child: Center(
              child: Icon(
                icon,
                size: 22,
                color: iconColor ?? MekaarColors.textPrimaryOf(context),
              ),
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

                  // ── 2. Quick Channels Action Hub (3 Frosted Glass Buttons) ──
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 40),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _buildActionHubItem(
                          icon: SolarIconsOutline.letter,
                          label: 'Bantuan',
                          onTap: () => _openUrl('mailto:mekaar.chat@gmail.com?subject=Bantuan%20Aplikasi%20Mekaar'),
                        ),
                        _buildActionHubItem(
                          icon: SolarIconsOutline.code2,
                          label: 'GitHub',
                          onTap: () => _openUrl('https://github.com/tholeteplok/Mekaar_chat'),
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

                  // ── 3. Borderless List (3 Pilar & Pengaturan Utama) ──
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Column(
                      children: [
                        // 1. Arsitektur & Pilar Pertahanan
                        ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                          leading: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: MekaarColors.guardianTeal
                                  .withValues(alpha: 0.12),
                              borderRadius:
                                  BorderRadius.circular(MekaarRadius.sm),
                            ),
                            child: const Icon(
                              SolarIconsBold.shieldKeyhole,
                              color: MekaarColors.guardianTeal,
                              size: 20,
                            ),
                          ),
                          title: const Text(
                            'Arsitektur & Pilar Pertahanan',
                            style: TextStyle(
                                fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            '3 pilar keselamatan fisik & privasi data riil',
                            style: TextStyle(
                              color: MekaarColors.textMutedOf(context),
                            ),
                          ),
                          trailing: Icon(
                            SolarIconsOutline.altArrowRight,
                            size: 16,
                            color: MekaarColors.textMutedOf(context),
                          ),
                          onTap: () =>
                              _showArchitectureAndPillarsSheet(context),
                        ),
                        const SettingsDivider(indent: 68),

                        // 2. Syarat Layanan & Privasi
                        ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                          leading: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: MekaarColors.primaryOf(context)
                                  .withValues(alpha: 0.12),
                              borderRadius:
                                  BorderRadius.circular(MekaarRadius.sm),
                            ),
                            child: Icon(
                              SolarIconsOutline.documentText,
                              color: MekaarColors.primaryOf(context),
                              size: 20,
                            ),
                          ),
                          title: const Text(
                            'Syarat Layanan & Privasi',
                            style: TextStyle(
                                fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            'Komitmen zero-knowledge & hak pengguna',
                            style: TextStyle(
                              color: MekaarColors.textMutedOf(context),
                            ),
                          ),
                          trailing: Icon(
                            SolarIconsOutline.altArrowRight,
                            size: 16,
                            color: MekaarColors.textMutedOf(context),
                          ),
                          onTap: () => _showTermsAndPrivacySheet(context),
                        ),
                        const SettingsDivider(indent: 68),

                        // 3. Perizinan & Hak Akses Perangkat
                        ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                          leading: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: MekaarColors.warnAmber
                                  .withValues(alpha: 0.12),
                              borderRadius:
                                  BorderRadius.circular(MekaarRadius.sm),
                            ),
                            child: const Icon(
                              SolarIconsOutline.shieldCheck,
                              color: MekaarColors.warnAmber,
                              size: 20,
                            ),
                          ),
                          title: const Text(
                            'Perizinan & Hak Akses',
                            style: TextStyle(
                                fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            'Kamera, mikrofon, lokasi, & notifikasi',
                            style: TextStyle(
                              color: MekaarColors.textMutedOf(context),
                            ),
                          ),
                          trailing: Icon(
                            SolarIconsOutline.altArrowRight,
                            size: 16,
                            color: MekaarColors.textMutedOf(context),
                          ),
                          onTap: () => MekaarPermissionsBottomSheet.show(
                            context: context,
                            onGrant: () async {
                              await openAppSettings();
                            },
                          ),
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
