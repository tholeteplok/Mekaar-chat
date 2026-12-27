import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_tab_header.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_sliding_segment_bar.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/utils/permissions.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/sos_button.dart';
import '../../sos/providers/sos_provider.dart';
import '../../sos/utils/sos_quick_trigger.dart';
import '../providers/guardian_provider.dart';
import '../../../data/models/guardian_model.dart';
import '../widgets/active_trip_card.dart';
import '../widgets/quick_trip_sheet.dart';
import '../widgets/start_hangout_sheet.dart';

class GuardianListScreen extends ConsumerStatefulWidget {
  const GuardianListScreen({super.key});

  @override
  ConsumerState<GuardianListScreen> createState() => _GuardianListScreenState();
}

class _GuardianListScreenState extends ConsumerState<GuardianListScreen>
    with SingleTickerProviderStateMixin, AutomaticKeepAliveClientMixin {
  late TabController _tabController;
  int _selectedTabIndex = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (_tabController.indexIsChanging) return;
      if (_selectedTabIndex != _tabController.index) {
        setState(() => _selectedTabIndex = _tabController.index);
      }
    });
    Future.microtask(() {
      ref.read(guardianProvider.notifier).refreshGuardians();
      ref.read(whoAddedMeProvider.notifier).refresh();
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final isSosEnabled = ref.watch(sosFeatureEnabledProvider);
    final isSosActive = ref.watch(
      sosProvider.select((s) => s.status == SOSStatus.active),
    );
    final myGuardians = ref.watch(visibleMyGuardiansProvider);
    final whoAddedMe = ref.watch(visibleWhoAddedMeProvider);
    final myGuardiansStatus = ref.watch(guardianLoadStatusProvider);
    final whoAddedMeStatus = ref.watch(whoAddedMeLoadStatusProvider);
    final pendingCount = ref.watch(pendingIncomingGuardianCountProvider);
    final showSosFab = shouldShowSosFab(
      isSosEnabled: isSosEnabled,
      guardians: myGuardians,
      isDecoy: false,
      isDuress: false,
    );

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Column(
          children: [
            MekaarTabHeader(
              key: const ValueKey('guardian_list_tab_header'),
              title: 'Guardian',
              action: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isSosEnabled && myGuardians.isNotEmpty)
                          IconButton(
                            icon: Icon(
                              SolarIconsOutline.userPlus,
                              color: MekaarColors.textPrimaryOf(context),
                            ),
                            tooltip: 'Tambah Guardian Baru',
                            onPressed: () => Navigator.pushNamed(
                              context,
                              AppRoutes.guardianAdd,
                            ),
                          ),
                        IconButton(
                          icon: Icon(
                            SolarIconsOutline.gps,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                          tooltip: 'Lacak Guardian',
                          onPressed: () => Navigator.pushNamed(
                            context,
                            AppRoutes.guardianTracking,
                          ),
                        ),
                        if (isSosEnabled)
                          IconButton(
                            icon: Icon(
                              SolarIconsOutline.shieldCheck,
                              color: MekaarColors.textPrimaryOf(context),
                            ),
                            tooltip: 'Latihan SOS (Simulasi)',
                            onPressed: () =>
                                Navigator.pushNamed(context, AppRoutes.sosDrill),
                          ),
                        IconButton(
                          icon: Icon(
                            SolarIconsOutline.usersGroupRounded,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                          tooltip: 'Mulai Sesi Hangout',
                          onPressed: () => StartHangoutSheet.show(context),
                        ),
                        IconButton(
                          icon: Icon(
                            SolarIconsOutline.routing,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                          tooltip: 'Antar Aku Pulang',
                          onPressed: () => QuickTripSheet.show(context),
                        ),
                      ],
                    ),
            ),
            const ActiveTripCard(
              margin: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            ),
            const SizedBox(height: 6),
            MekaarSlidingSegmentBar(
              tabs: const ['Dijaga', 'Menjaga'],
              selectedIndex: _selectedTabIndex,
              badges: pendingCount > 0 ? {1: pendingCount} : null,
              onTabSelected: (index) {
                setState(() => _selectedTabIndex = index);
                _tabController.animateTo(index);
              },
            ),
            const SizedBox(height: 8),
            Expanded(
              child: TabBarView(
                controller: _tabController,
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  _buildMyGuardiansTab(myGuardians, myGuardiansStatus),
                  _buildWhoAddedMeTab(whoAddedMe, whoAddedMeStatus),
                ],
              ),
            ),
          ],
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: !showSosFab
          ? null
          : Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 20,
              ).copyWith(bottom: 90),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  SOSButton(
                    key: const ValueKey('guardian_sos_fab'),
                    size: 54,
                    isActive: isSosActive,
                    onPressed: () => triggerSosFromQuickButton(
                      context: context,
                      ref: ref,
                      isMounted: () => mounted,
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _buildMyGuardiansTab(
    List<Guardian> guardians,
    GuardianLoadStatus status,
  ) {
    final isSosEnabled = ref.watch(sosFeatureEnabledProvider);
    if (!isSosEnabled) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 8.0),
        child: AnimatedAppear(
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const MikaIllustration(
                    type: MikaIllustrationType.emptyGuardian,
                    size: 160,
                    semanticLabel: 'Fitur Guardian belum aktif',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Fitur Guardian Belum Aktif',
                    style: MekaarTypography.headingMD,
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      'Aktifkan Fitur Darurat SOS untuk menambahkan kontak tepercaya sebagai pelindung darurat Anda.',
                      style: MekaarTypography.bodyMD,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    onPressed: () async {
                      await ref
                          .read(sosFeatureEnabledProvider.notifier)
                          .setEnabled(true);
                      var grantedAll = false;
                      try {
                        grantedAll =
                            await PermissionsHelper.hasAllSOSPermissions();
                        if (!grantedAll) {
                          await PermissionsHelper.requestSOSPermissions();
                          grantedAll =
                              await PermissionsHelper.hasAllSOSPermissions();
                        }
                      } catch (_) {}
                      if (mounted) {
                        if (grantedAll) {
                          MekaarSnackbar.success(
                            context,
                            'Fitur Darurat SOS & Guardian berhasil diaktifkan',
                          );
                        } else {
                          MekaarSnackbar.warning(
                            context,
                            'Fitur Guardian aktif, tetapi izin lokasi/mikrofon/kamera belum lengkap untuk SOS penuh.',
                          );
                        }
                      }
                    },
                    icon: const Icon(SolarIconsBold.shieldCheck, size: 20),
                    label: Text(
                      'Aktifkan Fitur Guardian',
                      style: MekaarTypography.labelLG.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.blue,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 14,
                      ),
                      shape: const StadiumBorder(),
                      elevation: 0,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: () =>
                        Navigator.pushNamed(context, AppRoutes.settings),
                    icon: const Icon(SolarIconsOutline.settings, size: 18),
                    label: Text(
                      'Buka Pengaturan Keamanan',
                      style: MekaarTypography.labelMD.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (status == GuardianLoadStatus.loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 20.0, vertical: 8.0),
        child: MekaarStateView(
          pose: MikaPose.neutral,
          title: 'Memuat Guardian',
          message: 'Sedang mengambil daftar Guardian Anda...',
          layout: MekaarStateLayout.centered,
        ),
      );
    }

    if (status == GuardianLoadStatus.error) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 8.0),
        child: _buildLoadError(
          () => ref.read(guardianProvider.notifier).refreshGuardians(),
        ),
      );
    }

    if (guardians.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 8.0),
        child: AnimatedAppear(
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const MikaIllustration(
                    type: MikaIllustrationType.emptyGuardian,
                    size: 160,
                    semanticLabel: 'Belum ada guardian',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Belum Ada Guardian',
                    style: MekaarTypography.headingMD,
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      'Tambahkan kontak tepercaya sebagai pelindung darurat Anda.',
                      style: MekaarTypography.bodyMD,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    onPressed: () =>
                        Navigator.pushNamed(context, AppRoutes.guardianAdd),
                    icon: const Icon(SolarIconsBold.addCircle, size: 20),
                    label: Text(
                      'Tambah Guardian Baru',
                      style: MekaarTypography.labelLG.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.blue,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 14,
                      ),
                      shape: const StadiumBorder(),
                      elevation: 0,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: () =>
                        Navigator.pushNamed(context, AppRoutes.sosDrill),
                    icon: const Icon(
                      SolarIconsOutline.shieldCheck,
                      size: 18,
                    ),
                    label: Text(
                      'Coba Latihan SOS (Simulasi)',
                      style: MekaarTypography.labelMD.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  TextButton.icon(
                    onPressed: () => StartHangoutSheet.show(context),
                    icon: const Icon(
                      SolarIconsOutline.usersGroupRounded,
                      size: 18,
                    ),
                    label: Text(
                      'Mulai Sesi Hangout',
                      style: MekaarTypography.labelMD.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  TextButton.icon(
                    onPressed: () => QuickTripSheet.show(context),
                    icon: const Icon(SolarIconsOutline.routing, size: 18),
                    label: Text(
                      'Antar Aku Pulang (Mulai Cepat)',
                      style: MekaarTypography.labelMD.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.only(top: 8, bottom: 110),
      itemCount: guardians.length,
      separatorBuilder: (context, index) => Divider(
        height: 1,
        thickness: 0.8,
        indent: 78,
        endIndent: 0,
        color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
      ),
      itemBuilder: (context, index) {
        final guardian = guardians[index];
        return AnimatedAppear(
          delay: Duration(milliseconds: (index * 40).clamp(0, 240)),
          child: _buildGuardianCard(guardian, true),
        );
      },
    );
  }

  Widget _buildWhoAddedMeTab(List<Guardian> list, GuardianLoadStatus status) {
    if (status == GuardianLoadStatus.loading) {
      return const Padding(
        padding: EdgeInsets.all(20.0),
        child: MekaarStateView(
          pose: MikaPose.neutral,
          title: 'Memuat Daftar',
          message: 'Sedang mengambil daftar yang menjaga Anda...',
          layout: MekaarStateLayout.centered,
        ),
      );
    }

    if (status == GuardianLoadStatus.error) {
      return Padding(
        padding: const EdgeInsets.all(20.0),
        child: _buildLoadError(
          () => ref.read(whoAddedMeProvider.notifier).refresh(),
        ),
      );
    }

    if (list.isEmpty) {
      return AnimatedAppear(
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const MikaIllustration(
                type: MikaIllustrationType.emptyGuardian,
                size: 160,
                semanticLabel: 'Belum menjaga siapapun',
              ),
              const SizedBox(height: 16),
              Text(
                'Belum Menjaga Siapapun',
                style: MekaarTypography.headingMD,
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  'Belum ada kontak yang menambahkan Anda sebagai Guardian mereka.',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodyMD.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.only(top: 8, bottom: 110),
      itemCount: list.length,
      separatorBuilder: (context, index) => Divider(
        height: 1,
        thickness: 0.8,
        indent: 78,
        endIndent: 0,
        color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
      ),
      itemBuilder: (context, index) {
        final guardian = list[index];
        return AnimatedAppear(
          delay: Duration(milliseconds: (index * 40).clamp(0, 240)),
          child: _buildGuardianCard(guardian, false),
        );
      },
    );
  }

  Widget _buildGuardianCard(Guardian guardian, bool isMyGuardian) {
    final isPending = guardian.status == 'pending';
    final isExpired = guardian.isExpired;

    return InkWell(
      onTap: isMyGuardian
          ? () => Navigator.pushNamed(
              context,
              AppRoutes.guardianDetail,
              arguments: {'guardian': guardian},
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // ── 1. Header: Avatar + Nama + Status Badge + Arrow ──
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Avatar(
                  initial: guardian.name.isNotEmpty ? guardian.name[0] : 'U',
                  imageUrl: guardian.avatarUrl,
                  size: 44,
                  isGuardian: guardian.status == 'active',
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        guardian.name,
                        style: MekaarTypography.bodyMD.copyWith(
                          fontWeight: FontWeight.w600,
                          fontSize: 16,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (guardian.email.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          guardian.email,
                          style: MekaarTypography.subtitle.copyWith(
                            color: MekaarColors.textMutedOf(context),
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (isPending)
                  _buildBadge(
                    'Menunggu',
                    MekaarColors.warning,
                    MekaarColors.warningLight,
                  )
                else if (isExpired)
                  _buildBadge(
                    'Kadaluarsa',
                    MekaarColors.sosRed,
                    MekaarColors.sosLight,
                  )
                else
                  _buildBadge(
                    'Aktif',
                    MekaarColors.success,
                    MekaarColors.successLight,
                  ),
                if (isMyGuardian) ...[
                  const SizedBox(width: 6),
                  Icon(
                    SolarIconsOutline.altArrowRight,
                    color: MekaarColors.textMutedOf(context),
                    size: 16,
                  ),
                ],
              ],
            ),

            const SizedBox(height: 8),

            // ── 2. Footer: Permissions & Remaining Time / Actions ──
            Padding(
              padding: const EdgeInsets.only(left: 58),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _buildPermissionChip(
                    'GPS',
                    guardian.permissions['gps'] ?? false,
                  ),
                  const SizedBox(width: 6),
                  _buildPermissionChip(
                    'Audio',
                    guardian.permissions['mic'] ?? false,
                  ),
                  const Spacer(),
                  if (!isPending && !isExpired)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          guardian.isPermanent
                              ? SolarIconsOutline.infinity
                              : SolarIconsOutline.clockCircle,
                          size: 13,
                          color: !guardian.isPermanent &&
                                  guardian.daysRemaining <= 3
                              ? MekaarColors.warning
                              : MekaarColors.successTextOf(context),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          guardian.isPermanent
                              ? 'Permanen'
                              : (guardian.daysRemaining == 0
                                    ? '< 1 hari lagi'
                                    : '${guardian.daysRemaining} hari lagi'),
                          style: MekaarTypography.labelSM.copyWith(
                            color: !guardian.isPermanent &&
                                    guardian.daysRemaining <= 3
                                ? MekaarColors.warning
                                : MekaarColors.successTextOf(context),
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  if (!isMyGuardian && isPending) ...[
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(
                        SolarIconsOutline.checkCircle,
                        color: MekaarColors.success,
                        size: 22,
                      ),
                      tooltip: 'Terima undangan Guardian',
                      onPressed: () async {
                        try {
                          await ref
                              .read(whoAddedMeProvider.notifier)
                              .accept(guardian.id);
                        } catch (e) {
                          if (mounted) {
                            MekaarSnackbar.error(
                              context,
                              'Gagal menerima undangan: ${ErrorResolver.resolve(e)}',
                            );
                          }
                        }
                      },
                    ),
                    const SizedBox(width: 2),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(
                        SolarIconsOutline.closeCircle,
                        color: MekaarColors.sosRed,
                        size: 22,
                      ),
                      tooltip: 'Tolak undangan Guardian',
                      onPressed: () => _confirmRejectGuardian(guardian),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _confirmRejectGuardian(Guardian guardian) {
    MekaarDialog.showConfirmation<void>(
      context: context,
      title: 'Tolak undangan Guardian?',
      message:
          'Undangan dari ${guardian.name} akan dihapus dan tidak dapat dipulihkan.',
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        TextButton(
          onPressed: () async {
            final navigator = Navigator.of(context);
            try {
              await ref.read(whoAddedMeProvider.notifier).reject(guardian.id);
            } catch (e) {
              if (mounted) {
                MekaarSnackbar.error(context, 'Gagal menolak undangan.');
              }
            }
            navigator.pop();
          },
          child: const Text(
            'Tolak',
            style: TextStyle(color: MekaarColors.sosRed),
          ),
        ),
      ],
    );
  }

  Widget _buildLoadError(Future<void> Function() onRetry) {
    return Center(
      child: MekaarStateView(
        stateIcon: SolarIconsOutline.serverSquare,
        stateIconColor: MekaarColors.warnAmber,
        title: 'Gagal Memuat Guardian',
        message: 'Guardian gagal dimuat. Periksa koneksi, lalu coba lagi.',
        actionLabel: 'Coba Lagi',
        onAction: () => onRetry(),
      ),
    );
  }

  Widget _buildBadge(String text, Color textColor, Color bgColor) {
    return MekaarBadge(label: text, color: textColor);
  }

  Widget _buildPermissionChip(String label, bool isEnabled) {
    // Warna adaptif: chip pastel terang menyala di dark mode.
    final activeColor = MekaarColors.successTextOf(context);
    final inactiveColor = MekaarColors.textMutedOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: isEnabled
            ? activeColor.withValues(alpha: 0.12)
            : MekaarColors.borderOf(context),
        borderRadius: BorderRadius.circular(100),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isEnabled
                ? SolarIconsOutline.checkCircle
                : SolarIconsOutline.closeCircle,
            size: 10,
            color: isEnabled ? activeColor : inactiveColor,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: MekaarTypography.labelSM.copyWith(
              color: isEnabled ? activeColor : inactiveColor,
            ),
          ),
        ],
      ),
    );
  }
}
