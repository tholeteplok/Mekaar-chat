import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_elastic_pull_scope.dart';
import '../../../core/widgets/mekaar_tab_header.dart';
import '../../../core/widgets/mekaar_header_search_button.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_custom_duration_picker_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/theme_preference.dart';
import '../../../core/constants/webrtc_config.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../data/services/database_key_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../chat/providers/whats_new_feed_provider.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../../guardian/providers/guardian_provider.dart';
import '../../sos/providers/sos_provider.dart';
import '../../../data/models/user_model.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../providers/block_provider.dart';
import '../providers/connected_devices_provider.dart';
import '../providers/privacy_provider.dart';
import '../providers/two_fa_provider.dart';
import '../providers/notification_preferences_provider.dart';
import '../../chat/providers/nearby_friends_provider.dart';
import '../../chat/utils/nearby_permission_helper.dart';
import '../widgets/settings_tiles.dart';
import '../widgets/account_snippet_card.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  /// Membuka bottom sheet durasi Kunci Otomatis (juga dipanggil dari luar).
  static Future<void> showAutoLockBottomSheet(
    BuildContext context,
    WidgetRef ref,
  ) =>
      _SettingsScreenState._showAutoLockBottomSheet(context, ref);

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _isSearchActive = false;
  double _pullProgress = 0.0;
  String _searchQuery = '';
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _searchFocusNode = FocusNode();
    WebRtcConfig.dynamicTurnVersion.addListener(_onDynamicTurnChanged);
    if (!WebRtcConfig.hasAnyTurnServer) {
      unawaited(TurnCredentialsService.fetchIceServerEntry());
    }
  }

  void _onDynamicTurnChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    WebRtcConfig.dynamicTurnVersion.removeListener(_onDynamicTurnChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Widget _buildAccountHeader(BuildContext context, WidgetRef ref) {
    return const AccountSnippetCard();
  }

  // ─────────────────────────────────────────────────
  // SEKSI 1: Privasi — siapa yang bisa melihat & menjangkau saya
  // ─────────────────────────────────────────────────
  Widget _buildPrivacySection(BuildContext context, WidgetRef ref) {
    final blockedListAsync = ref.watch(blockProvider);
    final blockedCount = blockedListAsync.valueOrNull?.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsPrivacySection),
        SettingsNavTile(
          icon: SolarIconsOutline.user,
          title: MekaarCopy.lastSeenTitle,
          valueText: ref.watch(lastSeenPrivacyProvider).label,
          onTap: () => _showLastSeenSheet(context, ref),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.userCircle,
          title: MekaarCopy.avatarPrivacyTitle,
          valueText: ref.watch(avatarPrivacyProvider).label,
          onTap: () => _showAudiencePrivacySheet(
            context,
            title: MekaarCopy.avatarPrivacyTitle,
            current: ref.read(avatarPrivacyProvider),
            onSelected: (sheetRef, value) =>
                sheetRef.read(avatarPrivacyProvider.notifier).setPrivacy(value),
          ),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.documentText,
          title: MekaarCopy.bioPrivacyTitle,
          valueText: ref.watch(bioPrivacyProvider).label,
          onTap: () => _showAudiencePrivacySheet(
            context,
            title: MekaarCopy.bioPrivacyTitle,
            current: ref.read(bioPrivacyProvider),
            onSelected: (sheetRef, value) =>
                sheetRef.read(bioPrivacyProvider.notifier).setPrivacy(value),
          ),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.stopwatch,
          title: MekaarCopy.defaultDisappearingTitle,
          subtitle: MekaarCopy.defaultDisappearingSubtitle,
          valueText: DefaultDisappearingNotifier.labelForHours(
            ref.watch(defaultDisappearingHoursProvider),
          ),
          onTap: () => _showDefaultDisappearingSheet(context, ref),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.checkCircle,
          title: MekaarCopy.readReceiptsTitle,
          value: ref.watch(readReceiptsProvider),
          onChanged: (value) =>
              ref.read(readReceiptsProvider.notifier).setEnabled(value),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.userCheck,
          title: MekaarCopy.chatInvitationsTitle,
          valueText:
              ref.watch(chatInvitationModeProvider) == 'approved_only'
                  ? 'Disetujui'
                  : 'Semua',
          onTap: () => _showChatInvitationModeSheet(context, ref),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.radar2,
          iconColor: MekaarColors.guardianTeal,
          title: MekaarCopy.nearbyFriendsTitle,
          valueText: ref.watch(nearbyFriendsProvider).isEnabled
              ? (ref.watch(nearbyFriendsProvider).visibilityMode == 'everyone'
                  ? 'Semua'
                  : 'Kontak')
              : 'Nonaktif',
          onTap: () => _showNearbyFriendsPrivacySheet(context, ref),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.userBlock,
          iconColor: MekaarColors.sosCoral,
          title: MekaarCopy.blockedListTitle,
          valueText: blockedCount != null ? '$blockedCount' : null,
          onTap: () => Navigator.pushNamed(context, AppRoutes.blockedList),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.shieldNetwork,
          iconColor: MekaarColors.info,
          title: MekaarCopy.relayCallsTitle,
          subtitle: WebRtcConfig.hasAnyTurnServer
              ? MekaarCopy.relayCallsSubtitle
              : MekaarCopy.relayCallsUnavailableSubtitle,
          value: WebRtcConfig.hasAnyTurnServer &&
              ref.watch(relayCallsOnlyProvider),
          onChanged: WebRtcConfig.hasAnyTurnServer
              ? (value) =>
                  ref.read(relayCallsOnlyProvider.notifier).setEnabled(value)
              : null,
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // SEKSI 2: Keamanan — bagaimana akses saya dilindungi
  // ─────────────────────────────────────────────────
  Widget _buildSecuritySection(BuildContext context, WidgetRef ref) {
    final isDecoy = ref.watch(authProvider).isDecoyActive;
    final deviceCount = ref.watch(connectedDevicesProvider).devices.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsSecuritySection),
        SettingsNavTile(
          icon: SolarIconsOutline.lockKeyhole,
          title: isDecoy
              ? MekaarCopy.pinManagementDecoyTitle
              : MekaarCopy.pinManagementTitle,
          subtitle: isDecoy ? null : MekaarCopy.pinManagementSubtitle,
          onTap: () =>
              Navigator.pushNamed(context, AppRoutes.pinManagement),
        ),
        const SettingsDivider(),
        ValueListenableBuilder<Duration>(
          valueListenable:
              ref.watch(autoLockTimeoutProvider.notifier).customDurationListenable,
          builder: (context, customDuration, _) {
            final currentAutoLock = ref.watch(autoLockTimeoutProvider);
            return SettingsNavTile(
              icon: SolarIconsOutline.clockCircle,
              title: MekaarCopy.autoLockTitle,
              valueText: currentAutoLock == AutoLockTimeout.custom
                  ? 'Kustom (${MekaarCustomDurationPickerSheet.formatDuration(customDuration)})'
                  : currentAutoLock.label,
              onTap: () => SettingsScreen.showAutoLockBottomSheet(context, ref),
            );
          },
        ),
        if (!isDecoy) ...[
          const SettingsDivider(),
          SettingsNavTile(
            icon: SolarIconsOutline.shieldKeyhole,
            iconColor: MekaarColors.guardianTeal,
            title: MekaarCopy.twoStepVerificationTitle,
            valueText: ref.watch(twoFaProvider) ? 'Aktif' : 'Nonaktif',
            onTap: () => _handleTwoFactor(context, ref),
          ),
          const SettingsDivider(),
          SettingsNavTile(
            icon: SolarIconsOutline.smartphone,
            title: MekaarCopy.connectedDevicesTitle,
            subtitle: MekaarCopy.connectedDevicesSubtitle,
            valueText: deviceCount > 0 ? '$deviceCount' : null,
            onTap: () =>
                Navigator.pushNamed(context, AppRoutes.connectedDevices),
          ),
        ],
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.monitorCamera,
          iconColor: MekaarColors.guardianTeal,
          title: MekaarCopy.blockScreenshotsTitle,
          subtitle: MekaarCopy.blockScreenshotsSubtitle,
          value: ref.watch(screenshotBlockProvider),
          onChanged: (value) =>
              ref.read(screenshotBlockProvider.notifier).toggle(value),
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // SEKSI 3: Keselamatan & Guardian — fitur pembeda Mekaar
  // ─────────────────────────────────────────────────
  Widget _buildSafetySection(BuildContext context, WidgetRef ref) {
    final isSosEnabled = ref.watch(sosFeatureEnabledProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsSafetySection),
        SettingsSwitchTile(
          icon: SolarIconsOutline.shieldWarning,
          iconColor: MekaarColors.sosCoral,
          title: MekaarCopy.sosFeatureTitle,
          subtitle: MekaarCopy.sosFeatureSubtitle,
          value: isSosEnabled,
          onChanged: (val) => _handleSosToggle(context, ref, val),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.billList,
          iconColor: isSosEnabled
              ? MekaarColors.sosRed
              : MekaarColors.textMutedOf(context),
          title: MekaarCopy.sosLogsTitle,
          subtitle: MekaarCopy.sosLogsSubtitle,
          onTap: () => Navigator.pushNamed(context, AppRoutes.logs),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.playCircle,
          iconColor: isSosEnabled
              ? MekaarColors.warnAmber
              : MekaarColors.textMutedOf(context),
          title: MekaarCopy.sosDrillTitle,
          subtitle: MekaarCopy.sosDrillSubtitle,
          onTap: () => Navigator.pushNamed(context, AppRoutes.sosDrill),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.alarm,
          iconColor: MekaarColors.guardianTeal,
          title: MekaarCopy.guardianAlarmTitle,
          subtitle: MekaarCopy.guardianAlarmSubtitle,
          value: ref.watch(allowGuardianAlarmProvider),
          onChanged: (value) => ref
              .read(allowGuardianAlarmProvider.notifier)
              .setEnabled(value),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.mapPoint,
          iconColor: MekaarColors.guardianTeal,
          title: MekaarCopy.tripsTitle,
          subtitle: MekaarCopy.tripsSubtitle,
          onTap: () => Navigator.pushNamed(context, AppRoutes.tripList),
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // SEKSI 4: Notifikasi & Suara
  // ─────────────────────────────────────────────────
  Widget _buildNotificationSection(BuildContext context, WidgetRef ref) {
    final prefsAsync = ref.watch(notificationPreferencesProvider);
    final hapticsEnabled = prefsAsync.valueOrNull?.hapticsEnabled ?? true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsNotificationSection),
        SettingsNavTile(
          icon: SolarIconsOutline.bell,
          title: MekaarCopy.notificationSoundsTitle,
          subtitle: MekaarCopy.notificationSoundsSubtitle,
          onTap: () => Navigator.pushNamed(context, AppRoutes.soundPicker),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.eyeClosed,
          iconColor: MekaarColors.purpleLight,
          title: MekaarCopy.stealthChatPreviewTitle,
          subtitle: MekaarCopy.stealthChatPreviewSubtitle,
          value: ref.watch(stealthChatPreviewProvider),
          onChanged: (value) => ref
              .read(stealthChatPreviewProvider.notifier)
              .setEnabled(value),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.bellOff,
          iconColor: MekaarColors.warning,
          title: MekaarCopy.notificationMaskingTitle,
          subtitle: MekaarCopy.notificationMaskingSubtitle,
          value: ref.watch(notificationMaskingProvider),
          onChanged: (value) => ref
              .read(notificationMaskingProvider.notifier)
              .setEnabled(value),
        ),
        const SettingsDivider(),
        SettingsSwitchTile(
          icon: SolarIconsOutline.smartphoneVibration,
          title: MekaarCopy.hapticsTitle,
          subtitle: MekaarCopy.hapticsSubtitle,
          value: hapticsEnabled,
          onChanged: prefsAsync.hasValue
              ? (value) => ref
                    .read(notificationPreferencesProvider.notifier)
                    .toggleHaptics(value)
              : null,
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // SEKSI 5: Tampilan — tema aplikasi & ruang obrolan
  // ─────────────────────────────────────────────────
  Widget _buildDisplaySection(BuildContext context, WidgetRef ref) {
    final currentThemePref =
        ref.watch(themePreferenceProvider).valueOrNull ?? ThemePreference.auto;
    final themeLabel = currentThemePref == ThemePreference.light
        ? 'Terang'
        : (currentThemePref == ThemePreference.dark ? 'Gelap' : 'Otomatis');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsDisplaySection),
        SettingsNavTile(
          icon: SolarIconsOutline.palette2,
          title: MekaarCopy.themeSettingsTitle,
          valueText: themeLabel,
          onTap: () =>
              Navigator.pushNamed(context, AppRoutes.themeSettings),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.palette,
          title: MekaarCopy.chatThemeTitle,
          subtitle: MekaarCopy.chatThemeSubtitle,
          onTap: () =>
              Navigator.pushNamed(context, AppRoutes.chatThemeSettings),
        ),
        const SettingsDivider(),
        SettingsNavTile(
          icon: SolarIconsOutline.ssdRound,
          title: MekaarCopy.storageAndDataTitle,
          subtitle: MekaarCopy.storageAndDataSubtitle,
          onTap: () =>
              Navigator.pushNamed(context, AppRoutes.storageSettings),
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // SEKSI 6: Informasi
  // ─────────────────────────────────────────────────
  Widget _buildAboutSection(BuildContext context) {
    final authState = ref.watch(authProvider);
    final feedState = ref.watch(whatsNewFeedProvider);
    final showWhatsNew =
        authState.vaultSpace != VaultSpace.duress && feedState.hasVisibleFeed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader(title: MekaarCopy.settingsAboutSection),
        if (showWhatsNew) ...[
          SettingsNavTile(
            icon: SolarIconsOutline.star,
            title: MekaarCopy.whatsNewTitle,
            subtitle:
                feedState.release?.titleId ?? MekaarCopy.whatsNewSubtitle,
            onTap: () async {
              await Navigator.pushNamed(context, AppRoutes.whatsNewTimeline);
              if (!context.mounted) return;
              await ref.read(whatsNewFeedProvider.notifier).markOpened();
            },
          ),
          const SettingsDivider(),
        ],
        SettingsNavTile(
          icon: SolarIconsOutline.infoCircle,
          title: MekaarCopy.aboutTitle,
          subtitle: MekaarCopy.aboutSubtitle,
          onTap: () => Navigator.pushNamed(context, AppRoutes.about),
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────
  // BUILD UTAMA
  // ─────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final isDecoy = ref.watch(authProvider).isDecoyActive;
    final trimmedQuery = _searchQuery.trim();

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Column(
          children: [
            MekaarTabHeader(
              key: const ValueKey('settings_tab_header'),
              title: MekaarCopy.settingsTitle,
              isSearchActive: _isSearchActive,
              isSubHeaderSearch: true,
              pullProgress: _pullProgress,
              searchController: _searchController,
              searchFocusNode: _searchFocusNode,
              searchHint: MekaarCopy.settingsSearchHint,
              onSearchChanged: (value) =>
                  setState(() => _searchQuery = value),
              onSearchClosed: () => setState(() {
                _isSearchActive = false;
                _searchQuery = '';
                _searchController.clear();
              }),
              action: MekaarHeaderSearchButton(
                key: const ValueKey('settings_search_btn'),
                isSearchActive: _isSearchActive,
                pullProgress: _pullProgress,
                onPressed: () {
                  setState(() {
                    _isSearchActive = !_isSearchActive;
                    if (!_isSearchActive) {
                      _searchQuery = '';
                      _searchController.clear();
                    } else {
                      _searchFocusNode.requestFocus();
                    }
                  });
                },
              ),
            ),
            Expanded(
              child: MekaarElasticPullScope(
                isSearchActive: _isSearchActive,
                onSearchActiveChanged: (val) {
                  setState(() {
                    _isSearchActive = val;
                    if (!val) {
                      _searchQuery = '';
                      _searchController.clear();
                    }
                  });
                },
                searchController: _searchController,
                searchFocusNode: _searchFocusNode,
                onPullProgressChanged: (p) {
                  if (mounted && _pullProgress != p) {
                    setState(() => _pullProgress = p);
                  }
                },
                child: trimmedQuery.isNotEmpty
                    ? _buildSearchResults(context, ref, trimmedQuery, isDecoy)
                    : SingleChildScrollView(
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        padding: const EdgeInsets.only(top: 8, bottom: 20),
                      child: Column(
                        children: [
                          // ── Header Profil (tanpa header 'Akun') ──
                          _buildAccountHeader(context, ref),

                          // ── 1. Privasi (tersembunyi saat decoy/duress) ──
                          if (!isDecoy) ...[_buildPrivacySection(context, ref)],

                          // ── 2. Keamanan ──
                          _buildSecuritySection(context, ref),

                          // ── 3. Keselamatan & Guardian (tersembunyi saat decoy/duress) ──
                          if (!isDecoy) ...[_buildSafetySection(context, ref)],

                          // ── 4. Notifikasi & Suara ──
                          _buildNotificationSection(context, ref),

                          // ── 5. Tampilan & Penyimpanan ──
                          _buildDisplaySection(context, ref),

                          // ── 6. Informasi ──
                          _buildAboutSection(context),

                          const SizedBox(height: 110),
                        ],
                      ),
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchResults(
    BuildContext context,
    WidgetRef ref,
    String query,
    bool isDecoy,
  ) {
    final q = query.toLowerCase();
    final isSosEnabled = ref.watch(sosFeatureEnabledProvider);
    final entries = <({
      String title,
      String? subtitle,
      String keywords,
      bool hiddenInDecoy,
      IconData icon,
      Color? iconColor,
      VoidCallback onTap,
    })>[
      (
        title: MekaarCopy.lastSeenTitle,
        subtitle: ref.watch(lastSeenPrivacyProvider).label,
        keywords: 'privasi online status terakhir dilihat',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.user,
        iconColor: null,
        onTap: () => _showLastSeenSheet(context, ref),
      ),
      (
        title: MekaarCopy.avatarPrivacyTitle,
        subtitle: ref.watch(avatarPrivacyProvider).label,
        keywords: 'privasi foto profil avatar gambar',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.userCircle,
        iconColor: null,
        onTap: () => _showAudiencePrivacySheet(
          context,
          title: MekaarCopy.avatarPrivacyTitle,
          current: ref.read(avatarPrivacyProvider),
          onSelected: (sRef, val) =>
              sRef.read(avatarPrivacyProvider.notifier).setPrivacy(val),
        ),
      ),
      (
        title: MekaarCopy.bioPrivacyTitle,
        subtitle: ref.watch(bioPrivacyProvider).label,
        keywords: 'privasi bio status info profil',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.documentText,
        iconColor: null,
        onTap: () => _showAudiencePrivacySheet(
          context,
          title: MekaarCopy.bioPrivacyTitle,
          current: ref.read(bioPrivacyProvider),
          onSelected: (sRef, val) =>
              sRef.read(bioPrivacyProvider.notifier).setPrivacy(val),
        ),
      ),
      (
        title: MekaarCopy.defaultDisappearingTitle,
        subtitle: MekaarCopy.defaultDisappearingSubtitle,
        keywords: 'timer pesan menghilang default otomatis hapus',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.stopwatch,
        iconColor: null,
        onTap: () => _showDefaultDisappearingSheet(context, ref),
      ),
      (
        title: MekaarCopy.readReceiptsTitle,
        subtitle: null,
        keywords: 'centang biru bukti baca privasi',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.checkCircle,
        iconColor: null,
        onTap: () => ref
            .read(readReceiptsProvider.notifier)
            .setEnabled(!ref.read(readReceiptsProvider)),
      ),
      (
        title: MekaarCopy.chatInvitationsTitle,
        subtitle: null,
        keywords: 'undangan permintaan chat kontak privasi',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.userCheck,
        iconColor: null,
        onTap: () => _showChatInvitationModeSheet(context, ref),
      ),
      (
        title: MekaarCopy.nearbyFriendsTitle,
        subtitle: null,
        keywords: 'teman sekitar radar lokasi privasi',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.radar2,
        iconColor: MekaarColors.guardianTeal,
        onTap: () => _showNearbyFriendsPrivacySheet(context, ref),
      ),
      (
        title: MekaarCopy.blockedListTitle,
        subtitle: null,
        keywords: 'daftar blokir kontak privasi',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.userBlock,
        iconColor: MekaarColors.sosCoral,
        onTap: () => Navigator.pushNamed(context, AppRoutes.blockedList),
      ),
      (
        title: MekaarCopy.relayCallsTitle,
        subtitle: WebRtcConfig.hasAnyTurnServer
            ? MekaarCopy.relayCallsSubtitle
            : MekaarCopy.relayCallsUnavailableSubtitle,
        keywords: 'panggilan relay turn ip leak privasi',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.shieldNetwork,
        iconColor: MekaarColors.info,
        onTap: () {
          if (WebRtcConfig.hasAnyTurnServer) {
            ref
                .read(relayCallsOnlyProvider.notifier)
                .setEnabled(!ref.read(relayCallsOnlyProvider));
          }
        },
      ),
      (
        title: isDecoy
            ? MekaarCopy.pinManagementDecoyTitle
            : MekaarCopy.pinManagementTitle,
        subtitle: isDecoy ? null : MekaarCopy.pinManagementSubtitle,
        keywords: 'pin keamanan brankas sandi',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.lockKeyhole,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.pinManagement),
      ),
      (
        title: MekaarCopy.autoLockTitle,
        subtitle: null,
        keywords: 'kunci otomatis timeout keamanan',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.clockCircle,
        iconColor: null,
        onTap: () => SettingsScreen.showAutoLockBottomSheet(context, ref),
      ),
      (
        title: MekaarCopy.twoStepVerificationTitle,
        subtitle: null,
        keywords: '2fa dua langkah otp keamanan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.shieldKeyhole,
        iconColor: MekaarColors.guardianTeal,
        onTap: () => _handleTwoFactor(context, ref),
      ),
      (
        title: MekaarCopy.connectedDevicesTitle,
        subtitle: MekaarCopy.connectedDevicesSubtitle,
        keywords: 'perangkat tertaut sesi keamanan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.smartphone,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.connectedDevices),
      ),
      (
        title: MekaarCopy.blockScreenshotsTitle,
        subtitle: MekaarCopy.blockScreenshotsSubtitle,
        keywords: 'screenshot tangkapan layar keamanan',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.monitorCamera,
        iconColor: MekaarColors.guardianTeal,
        onTap: () => ref
            .read(screenshotBlockProvider.notifier)
            .toggle(!ref.read(screenshotBlockProvider)),
      ),
      (
        title: MekaarCopy.sosFeatureTitle,
        subtitle: MekaarCopy.sosFeatureSubtitle,
        keywords: 'sos darurat guardian keselamatan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.shieldWarning,
        iconColor: MekaarColors.sosCoral,
        onTap: () => _handleSosToggle(context, ref, !isSosEnabled),
      ),
      (
        title: MekaarCopy.sosLogsTitle,
        subtitle: MekaarCopy.sosLogsSubtitle,
        keywords: 'riwayat sos log keselamatan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.billList,
        iconColor: MekaarColors.sosRed,
        onTap: () => Navigator.pushNamed(context, AppRoutes.logs),
      ),
      (
        title: MekaarCopy.sosDrillTitle,
        subtitle: MekaarCopy.sosDrillSubtitle,
        keywords: 'latihan drill sos keselamatan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.playCircle,
        iconColor: MekaarColors.warnAmber,
        onTap: () => Navigator.pushNamed(context, AppRoutes.sosDrill),
      ),
      (
        title: MekaarCopy.tripsTitle,
        subtitle: MekaarCopy.tripsSubtitle,
        keywords: 'perjalanan check in keselamatan',
        hiddenInDecoy: true,
        icon: SolarIconsOutline.mapPoint,
        iconColor: MekaarColors.guardianTeal,
        onTap: () => Navigator.pushNamed(context, AppRoutes.tripList),
      ),
      (
        title: MekaarCopy.notificationSoundsTitle,
        subtitle: MekaarCopy.notificationSoundsSubtitle,
        keywords: 'nada notifikasi suara dering',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.bell,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.soundPicker),
      ),
      (
        title: MekaarCopy.stealthChatPreviewTitle,
        subtitle: MekaarCopy.stealthChatPreviewSubtitle,
        keywords: 'samarkan cuplikan stealth notifikasi',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.eyeClosed,
        iconColor: MekaarColors.purpleLight,
        onTap: () => ref
            .read(stealthChatPreviewProvider.notifier)
            .setEnabled(!ref.read(stealthChatPreviewProvider)),
      ),
      (
        title: MekaarCopy.themeSettingsTitle,
        subtitle: null,
        keywords: 'tema mode gelap terang tampilan',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.palette2,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.themeSettings),
      ),
      (
        title: MekaarCopy.chatThemeTitle,
        subtitle: MekaarCopy.chatThemeSubtitle,
        keywords: 'tema ruang obrolan wallpaper font tampilan',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.palette,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.chatThemeSettings),
      ),
      (
        title: MekaarCopy.storageAndDataTitle,
        subtitle: MekaarCopy.storageAndDataSubtitle,
        keywords: 'penyimpanan data cache media retensi bersih',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.ssdRound,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.storageSettings),
      ),
      (
        title: MekaarCopy.aboutTitle,
        subtitle: MekaarCopy.aboutSubtitle,
        keywords: 'tentang informasi versi lisensi',
        hiddenInDecoy: false,
        icon: SolarIconsOutline.infoCircle,
        iconColor: null,
        onTap: () => Navigator.pushNamed(context, AppRoutes.about),
      ),
    ];

    final matches = entries.where((item) {
      if (isDecoy && item.hiddenInDecoy) return false;
      final hay =
          '${item.title} ${item.subtitle ?? ''} ${item.keywords}'.toLowerCase();
      return hay.contains(q);
    }).toList();

    if (matches.isEmpty) {
      return const Center(
        child: MekaarStateView(
          illustration: MikaIllustrationType.emptySearch,
          title: MekaarCopy.settingsSearchEmptyTitle,
          message: MekaarCopy.settingsSearchEmptyMessage,
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.only(top: 8, bottom: 110),
      itemCount: matches.length,
      separatorBuilder: (_, _) => const SettingsDivider(),
      itemBuilder: (context, index) {
        final item = matches[index];
        return SettingsNavTile(
          icon: item.icon,
          iconColor: item.iconColor,
          title: item.title,
          subtitle: item.subtitle,
          onTap: item.onTap,
        );
      },
    );
  }

  // ─────────────────────────────────────────────────
  // BOTTOM SHEET: Kunci Otomatis (Auto-Lock Timeout)
  // ─────────────────────────────────────────────────
  static Future<void> _showAutoLockBottomSheet(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final selectedOption = await MekaarBottomSheet.show<AutoLockTimeout>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (sheetContext, sheetRef, _) {
            final current = sheetRef.watch(autoLockTimeoutProvider);
            final customDuration = sheetRef
                .read(autoLockTimeoutProvider.notifier)
                .customDuration;
            final options = AutoLockTimeout.values;

            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    'Kunci Otomatis',
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Tentukan kapan aplikasi meminta PIN kembali setelah ditinggalkan.',
                      style: MekaarTypography.bodySM,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...options.map((opt) {
                    final selected = opt == current;
                    final isCustom = opt == AutoLockTimeout.custom;
                    final isOff = opt == AutoLockTimeout.off;
                    final displayTitle = isCustom && selected
                        ? 'Kustom (${MekaarCustomDurationPickerSheet.formatDuration(customDuration)})'
                        : opt.label;
                    final displayDescription = isCustom && selected
                        ? 'Terkunci jika aplikasi berada di latar belakang selama ${MekaarCustomDurationPickerSheet.formatDuration(customDuration)}.'
                        : opt.description;

                    return ListTile(
                      leading: Icon(
                        isOff
                            ? SolarIconsOutline.lockUnlocked
                            : SolarIconsOutline.clockCircle,
                        color: selected
                            ? MekaarColors.primaryOf(sheetContext)
                            : null,
                      ),
                      title: Text(
                        displayTitle,
                        style: TextStyle(
                          fontWeight:
                              selected ? FontWeight.bold : FontWeight.normal,
                          color: selected
                              ? MekaarColors.primaryOf(sheetContext)
                              : null,
                        ),
                      ),
                      subtitle: Text(
                        displayDescription,
                        style: MekaarTypography.subtitle.copyWith(
                          color: MekaarColors.textSecondaryOf(sheetContext),
                        ),
                      ),
                      trailing: selected
                          ? Icon(
                              MekaarIcons.check,
                              color: MekaarColors.primaryOf(sheetContext),
                            )
                          : null,
                      onTap: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        Navigator.pop(ctx, opt);
                      },
                    );
                  }),
                  const SizedBox(height: 16),
                ],
              ),
            );
          },
        );
      },
    );

    if (selectedOption == null || !context.mounted) return;

    if (selectedOption == AutoLockTimeout.custom) {
      final currentCustom =
          ref.read(autoLockTimeoutProvider.notifier).customDuration;
      final pickedDuration =
          await _showCustomAutoLockPicker(context, currentCustom);
      if (pickedDuration != null && context.mounted) {
        await ref
            .read(autoLockTimeoutProvider.notifier)
            .setCustomDuration(pickedDuration);
        if (context.mounted) {
          MekaarSnackbar.success(
            context,
            'Kunci otomatis diatur: ${MekaarCustomDurationPickerSheet.formatDuration(pickedDuration)}',
          );
        }
      }
      return;
    }

    if (selectedOption == AutoLockTimeout.off) {
      final currentTimeout = ref.read(autoLockTimeoutProvider);
      if (currentTimeout != AutoLockTimeout.off) {
        final confirmed = await MekaarDialog.showConfirmation<bool>(
          context: context,
          isDestructive: true,
          icon: const Icon(
            SolarIconsBold.shieldWarning,
            color: MekaarColors.warnAmber,
            size: 28,
          ),
          title: MekaarCopy.autoLockDisableDialogTitle,
          message: MekaarCopy.autoLockDisableDialogMessage,
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text(MekaarCopy.autoLockDisableKeepActiveAction),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: MekaarColors.sosRed,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text(MekaarCopy.autoLockDisableProceedAction),
            ),
          ],
        );

        if (confirmed != true || !context.mounted) return;

        final isDecoy = ref.read(authProvider).isDecoyActive;
        final verified = await MekaarPinVerificationSheet.verify(
          context,
          title: isDecoy
              ? MekaarCopy.autoLockDisableDecoyVerifyTitle
              : MekaarCopy.autoLockDisablePrimaryVerifyTitle,
          subtitle: isDecoy
              ? MekaarCopy.autoLockDisableDecoyVerifySubtitle
              : MekaarCopy.autoLockDisablePrimaryVerifySubtitle,
          allowDuress: false,
          allowDecoy: false,
          bindToActiveSession: isDecoy,
        );
        if (!verified || !context.mounted) return;
      }

      await ref
          .read(autoLockTimeoutProvider.notifier)
          .setTimeout(AutoLockTimeout.off);
      if (context.mounted) {
        MekaarSnackbar.warning(
          context,
          MekaarCopy.autoLockDisabledSnackbar,
        );
      }
      return;
    }

    await ref.read(autoLockTimeoutProvider.notifier).setTimeout(selectedOption);
    if (context.mounted) {
      MekaarSnackbar.success(
        context,
        'Kunci otomatis diatur: ${selectedOption.label}',
      );
    }
  }

  static Future<Duration?> _showCustomAutoLockPicker(
    BuildContext context,
    Duration initialDuration,
  ) {
    return MekaarCustomDurationPickerSheet.show(
      context: context,
      title: MekaarCopy.customAutoLockTitle,
      subtitle: MekaarCopy.customAutoLockSubtitle,
      headerIcon: SolarIconsBold.clockCircle,
      units: const [
        MekaarDurationUnit.second,
        MekaarDurationUnit.minute,
        MekaarDurationUnit.hour,
      ],
      initialDuration: initialDuration,
      minFor: (unit) => unit == MekaarDurationUnit.second ? 5 : 1,
      maxFor: (unit) {
        switch (unit) {
          case MekaarDurationUnit.second:
            return 59;
          case MekaarDurationUnit.minute:
            return 59;
          case MekaarDurationUnit.hour:
            return 24;
          case MekaarDurationUnit.day:
            return 1;
        }
      },
      quickPresetsFor: (unit) {
        switch (unit) {
          case MekaarDurationUnit.second:
            return const [10, 15, 30, 45];
          case MekaarDurationUnit.minute:
            return const [2, 5, 10, 15, 30];
          case MekaarDurationUnit.hour:
            return const [1, 2, 6, 12];
          case MekaarDurationUnit.day:
            return const [];
        }
      },
      descriptionBuilder: (duration) =>
          'Aplikasi akan meminta PIN otomatis setelah berada di latar belakang selama ${MekaarCustomDurationPickerSheet.formatDuration(duration)}.',
    );
  }

  // ─────────────────────────────────────────────────
  void _showChatInvitationModeSheet(BuildContext context, WidgetRef ref) {
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, sheetRef, _) {
            final current = sheetRef.watch(chatInvitationModeProvider);
            final options = [
              (
                'approved_only',
                'Hanya yang Disetujui',
                'Pengguna baru harus mengirim permintaan chat terlebih dahulu',
              ),
              (
                'everyone',
                'Semua Orang',
                'Siapapun dapat langsung mengirim pesan kepada Anda',
              ),
            ];
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    MekaarCopy.chatInvitationsTitle,
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Tentukan siapa yang dapat mengirim pesan langsung kepada Anda.',
                      style: MekaarTypography.bodySM,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...options.map((opt) {
                    final selected = opt.$1 == current;
                    return ListTile(
                      leading: Icon(
                        SolarIconsOutline.shieldUser,
                        color: selected
                            ? MekaarColors.primaryOf(context)
                            : null,
                      ),
                      title: Text(opt.$2),
                      subtitle: Text(
                        opt.$3,
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: selected
                          ? Icon(
                              MekaarIcons.check,
                              color: MekaarColors.primaryOf(context),
                            )
                          : null,
                      onTap: () {
                        sheetRef
                            .read(chatInvitationModeProvider.notifier)
                            .setMode(opt.$1);
                        Navigator.pop(ctx);
                      },
                    );
                  }),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ─────────────────────────────────────────────────
  void _showNearbyFriendsPrivacySheet(BuildContext context, WidgetRef ref) {
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, sheetRef, _) {
            final state = sheetRef.watch(nearbyFriendsProvider);
            final isEnabled = state.isEnabled;
            final currentMode = state.visibilityMode;
            final isProcessing = state.isLoading;
            final showPreview = sheetRef.watch(nearbyPreviewPreferenceProvider);

            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    'Teman Sekitar & Proksimitas',
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Bagikan radius jarak kasar dengan kontak untuk mengetahui siapa yang sedang berada di dekat Anda.',
                      style: MekaarTypography.bodySM,
                    ),
                  ),
                  const SizedBox(height: 12),
                  SwitchListTile(
                    secondary: Icon(
                      SolarIconsOutline.radar2,
                      color: isEnabled ? MekaarColors.guardianTeal : null,
                    ),
                    title: const Text(MekaarCopy.nearbyFriendsEnableTitle),
                    subtitle: const Text(
                      'Hanya membagikan radius kasar (<500 m, 500 m–2 km, satu kota)',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: isEnabled,
                    onChanged: isProcessing
                        ? null
                        : (value) async {
                            HapticService.trigger(MekaarHapticIntent.selection);
                            if (!value) {
                              await sheetRef
                                  .read(nearbyFriendsProvider.notifier)
                                  .toggleSharing(false);
                            } else {
                              await NearbyPermissionHelper.activateWithPermissionCheck(
                                ctx,
                                sheetRef,
                              );
                            }
                          },
                  ),
                  const Divider(),
                  SwitchListTile(
                    secondary: Icon(
                      showPreview
                          ? SolarIconsOutline.eye
                          : SolarIconsOutline.eyeClosed,
                      color: showPreview ? MekaarColors.guardianTeal : null,
                    ),
                    title: const Text(MekaarCopy.nearbyFriendsPreviewTitle),
                    subtitle: const Text(
                      'Tampilkan kartu radar di atas daftar kontak saat fitur belum diaktifkan',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: showPreview,
                    onChanged: (value) {
                      HapticService.trigger(MekaarHapticIntent.selection);
                      sheetRef
                          .read(nearbyPreviewPreferenceProvider.notifier)
                          .setVisible(value);
                    },
                  ),
                  if (isEnabled) ...[
                    const Divider(),
                    ListTile(
                      leading: Icon(
                        SolarIconsOutline.usersGroupRounded,
                        color: currentMode == 'contacts_only'
                            ? MekaarColors.guardianTeal
                            : null,
                      ),
                      title: const Text(MekaarCopy.nearbyFriendsContactsOnlyTitle),
                      subtitle: const Text(
                        'Hanya kontak yang saling menyimpan yang dapat melihat jarak',
                        style: TextStyle(fontSize: 12),
                      ),
                      trailing: currentMode == 'contacts_only'
                          ? const Icon(
                              MekaarIcons.check,
                              color: MekaarColors.guardianTeal,
                            )
                          : null,
                      onTap: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        sheetRef
                            .read(nearbyFriendsProvider.notifier)
                            .setVisibilityMode('contacts_only');
                      },
                    ),
                    ListTile(
                      leading: Icon(
                        SolarIconsOutline.globus,
                        color: currentMode == 'everyone'
                            ? MekaarColors.guardianTeal
                            : null,
                      ),
                      title: const Text(MekaarCopy.nearbyFriendsEveryoneTitle),
                      subtitle: const Text(
                        'Termasuk pengguna non-kontak yang juga mengaktifkan fitur ini',
                        style: TextStyle(fontSize: 12),
                      ),
                      trailing: currentMode == 'everyone'
                          ? const Icon(
                              MekaarIcons.check,
                              color: MekaarColors.guardianTeal,
                            )
                          : null,
                      onTap: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        sheetRef
                            .read(nearbyFriendsProvider.notifier)
                            .setVisibilityMode('everyone');
                      },
                    ),
                  ],
                  const SizedBox(height: 16),
                ],
              ),
            );
          },
        );
      },
    );
  }

  void _showAudiencePrivacySheet(
    BuildContext context, {
    required String title,
    required LastSeenPrivacy current,
    required Future<void> Function(WidgetRef sheetRef, LastSeenPrivacy value)
        onSelected,
  }) {
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, sheetRef, _) {
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    title,
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 8),
                  ...LastSeenPrivacy.values.map((privacy) {
                    final selected = privacy == current;
                    return ListTile(
                      leading: Icon(
                        SolarIconsOutline.user,
                        color: selected
                            ? MekaarColors.primaryOf(context)
                            : null,
                      ),
                      title: Text(privacy.label),
                      trailing: selected
                          ? Icon(
                              MekaarIcons.check,
                              color: MekaarColors.primaryOf(context),
                            )
                          : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        onSelected(sheetRef, privacy);
                      },
                    );
                  }),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
    );
  }

  void _showDefaultDisappearingSheet(BuildContext context, WidgetRef ref) {
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, sheetRef, _) {
            final current = sheetRef.watch(defaultDisappearingHoursProvider);
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    MekaarCopy.defaultDisappearingTitle,
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      MekaarCopy.defaultDisappearingSubtitle,
                      style: MekaarTypography.bodySM,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...DefaultDisappearingNotifier.presets.map((hours) {
                    final selected = hours == current;
                    return ListTile(
                      leading: Icon(
                        SolarIconsOutline.stopwatch,
                        color: selected
                            ? MekaarColors.primaryOf(context)
                            : null,
                      ),
                      title: Text(
                        DefaultDisappearingNotifier.labelForHours(hours),
                      ),
                      trailing: selected
                          ? Icon(
                              MekaarIcons.check,
                              color: MekaarColors.primaryOf(context),
                            )
                          : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        sheetRef
                            .read(defaultDisappearingHoursProvider.notifier)
                            .setHours(hours);
                      },
                    );
                  }),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      MekaarCopy.defaultDisappearingSheetNote,
                      style: MekaarTypography.bodySM.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ─────────────────────────────────────────────────
  // Bottom sheet: Last Seen Privacy
  // ─────────────────────────────────────────────────
  void _showLastSeenSheet(BuildContext context, WidgetRef ref) {
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, sheetRef, _) {
            final current = sheetRef.watch(lastSeenPrivacyProvider);
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Text(
                    'Terakhir Dilihat & Online',
                    style: MekaarTypography.headingSM,
                  ),
                  const SizedBox(height: 8),
                  ...LastSeenPrivacy.values.map((privacy) {
                    final selected = privacy == current;
                    return ListTile(
                      leading: Icon(
                        SolarIconsOutline.user,
                        color: selected
                            ? MekaarColors.primaryOf(context)
                            : null,
                      ),
                      title: Text(privacy.label),
                      trailing: selected
                          ? Icon(
                              MekaarIcons.check,
                              color: MekaarColors.primaryOf(context),
                            )
                          : null,
                      onTap: () {
                        sheetRef
                            .read(lastSeenPrivacyProvider.notifier)
                            .setPrivacy(privacy);
                        Navigator.pop(ctx);
                      },
                    );
                  }),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ─────────────────────────────────────────────────
  // Dialog: Two Factor Authentication
  // ─────────────────────────────────────────────────
  Future<void> _handleTwoFactor(BuildContext context, WidgetRef ref) async {
    final enabled = ref.read(twoFaProvider);
    if (enabled) {
      final password = await showDialog<String>(
        context: context,
        builder: (_) => const _DisableTwoFactorDialog(),
      );

      if (password != null && password.isNotEmpty && context.mounted) {
        try {
          await ref.read(twoFaProvider.notifier).disable(password);
          if (context.mounted) {
            MekaarSnackbar.success(context, 'Verifikasi 2 Langkah dimatikan.');
          }
        } catch (e) {
          if (context.mounted) {
            MekaarSnackbar.error(
              context,
              'Gagal: ${e.toString().replaceAll('Exception: ', '')}',
            );
          }
        }
      }
    } else {
      if (context.mounted) {
        Navigator.pushNamed(context, AppRoutes.twoFactorSetup);
      }
    }
  }

  // ─────────────────────────────────────────────────
  // Handler & Wizard Fitur Darurat SOS Terpusat
  // ─────────────────────────────────────────────────
  Future<void> _handleSosToggle(
    BuildContext context,
    WidgetRef ref,
    bool enable,
  ) async {
    HapticService.trigger(MekaarHapticIntent.selection);

    if (!enable) {
      // 1. Deaktivasi SOS -> Blocking modal konfirmasi dampak keselamatan
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => MekaarDialog(
          icon: const Icon(
            SolarIconsBold.shieldCross,
            color: MekaarColors.warnAmber,
            size: 28,
          ),
          title: MekaarCopy.sosDisableDialogTitle,
          message:
              'Tombol darurat SOS di layar Guardian dan layar PIN akan disembunyikan. '
              'PIN Darurat (Duress PIN) akan dinonaktifkan, dan siaga sinyal GPS ke Guardian '
              'tidak akan dapat disiarkan jika Anda dalam bahaya.',
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: const Text('Tetap Aktif'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: MekaarColors.sosRed.withValues(alpha: 0.15),
                foregroundColor: MekaarColors.sosRed,
                elevation: 0,
              ),
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: const Text('Nonaktifkan'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        await ref.read(sosFeatureEnabledProvider.notifier).setEnabled(false);
        if (context.mounted) {
          MekaarSnackbar.info(
            context,
            'Fitur Darurat SOS dinonaktifkan. Mode Obrolan Privat Murni aktif.',
          );
        }
      }
    } else {
      // 2. Aktivasi SOS -> Cek kelengkapan Guardian & Duress PIN
      await ref.read(sosFeatureEnabledProvider.notifier).setEnabled(true);

      final hasGuardians =
          activeGuardiansOf(ref.read(guardianProvider)).isNotEmpty;
      final isDuressSet =
          await ref.read(authProvider.notifier).isDuressEnabled();

      if (hasGuardians && isDuressSet) {
        if (context.mounted) {
          MekaarSnackbar.success(
            context,
            'Fitur Darurat SOS aktif. Guardian & PIN Darurat siap sedia.',
          );
        }
        return;
      }

      if (context.mounted) {
        _showSafetySetupWizard(
          context,
          ref,
          hasGuardians: hasGuardians,
          isDuressSet: isDuressSet,
        );
      }
    }
  }

  void _showSafetySetupWizard(
    BuildContext context,
    WidgetRef ref, {
    required bool hasGuardians,
    required bool isDuressSet,
  }) {
    MekaarBottomSheet.show(
      context: context,
      builder: (sheetContext) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: MekaarColors.sosCoral.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      SolarIconsBold.shieldWarning,
                      color: MekaarColors.sosCoral,
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          MekaarCopy.safetyWizardTitle,
                          style: MekaarTypography.headingMD.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          MekaarCopy.safetyWizardSubtitle,
                          style: MekaarTypography.subtitle.copyWith(
                            color: MekaarColors.textMutedOf(sheetContext),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),

              // Item 1: Guardian
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(
                      SolarIconsBold.shieldUser,
                      color: hasGuardians
                          ? MekaarColors.guardianTeal
                          : MekaarColors.warnAmber,
                      size: 28,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Kontak Guardian',
                            style: MekaarTypography.bodyMD.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            hasGuardians
                                ? 'Guardian aktif terhubung'
                                : 'Belum ada Guardian yang menerima sinyal SOS',
                            style: MekaarTypography.subtitle.copyWith(
                              color: MekaarColors.textMutedOf(sheetContext),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (hasGuardians)
                      const Icon(
                        SolarIconsBold.checkCircle,
                        color: MekaarColors.lime,
                        size: 24,
                      )
                    else
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: MekaarColors.guardianTeal,
                          foregroundColor: MekaarColors.textOnTeal,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(MekaarRadius.md),
                          ),
                        ),
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          Navigator.pushNamed(context, AppRoutes.guardianAdd);
                        },
                        child: const Text('Tambah'),
                      ),
                  ],
                ),
              ),
              Divider(
                height: 16,
                thickness: 0.8,
                indent: 42,
                color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
              ),

              // Item 2: Duress PIN
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(
                      SolarIconsBold.shieldKeyhole,
                      color: isDuressSet
                          ? MekaarColors.brandPrimary
                          : MekaarColors.sosCoral,
                      size: 28,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            MekaarCopy.quickResetPinTitle,
                            style: MekaarTypography.bodyMD.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            isDuressSet
                                ? 'Kode telah aktif'
                                : MekaarCopy.quickResetPinSubtitle,
                            style: MekaarTypography.subtitle.copyWith(
                              color: MekaarColors.textMutedOf(sheetContext),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (isDuressSet)
                      const Icon(
                        SolarIconsBold.checkCircle,
                        color: MekaarColors.lime,
                        size: 24,
                      )
                    else
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor:
                              MekaarColors.surface2Of(sheetContext),
                          foregroundColor:
                              MekaarColors.textPrimaryOf(sheetContext),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(MekaarRadius.md),
                            side: BorderSide(
                              color: MekaarColors.borderOf(sheetContext),
                            ),
                          ),
                        ),
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          Navigator.pushNamed(
                            context,
                            AppRoutes.pinManagement,
                          );
                        },
                        child: const Text('Atur PIN'),
                      ),
                  ],
                ),
              ),

              // Button Selesai
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.blue,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.md),
                    ),
                  ),
                  onPressed: () => Navigator.pop(sheetContext),
                  child: const Text('Selesai'),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }
}

class _DisableTwoFactorDialog extends StatefulWidget {
  const _DisableTwoFactorDialog();

  @override
  State<_DisableTwoFactorDialog> createState() =>
      _DisableTwoFactorDialogState();
}

class _DisableTwoFactorDialogState extends State<_DisableTwoFactorDialog> {
  final TextEditingController _passwordController = TextEditingController();

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: MekaarColors.surface2Of(context),
      title: Text(
        MekaarCopy.twoStepDisableDialogTitle,
        style: MekaarTypography.headingSM,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Masukkan password Anda untuk mengonfirmasi penonaktifan 2FA.',
            style: MekaarTypography.bodySM,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passwordController,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Password',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          onPressed: () =>
              Navigator.pop(context, _passwordController.text.trim()),
          child: const Text('Konfirmasi'),
        ),
      ],
    );
  }
}
