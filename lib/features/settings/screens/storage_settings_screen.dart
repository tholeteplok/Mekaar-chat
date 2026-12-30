import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/services/local_storage_usage_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/privacy_provider.dart';
import '../widgets/settings_tiles.dart';

/// Layar Penyimpanan & Data untuk memantau rincian cache media lokal,
/// ukuran database & Brankas sesuai isolasi sesi, pembersihan otomatis,
/// serta transparansi retensi server 7 hari.
class StorageSettingsScreen extends ConsumerStatefulWidget {
  final LocalStorageUsageService? storageService;

  const StorageSettingsScreen({
    super.key,
    this.storageService,
  });

  @override
  ConsumerState<StorageSettingsScreen> createState() =>
      _StorageSettingsScreenState();
}

class _StorageSettingsScreenState
    extends ConsumerState<StorageSettingsScreen> {
  late final LocalStorageUsageService _service;
  LocalStorageUsageSnapshot? _snapshot;
  AutoCacheCleanInterval _autoCleanInterval = AutoCacheCleanInterval.oneWeek;
  DateTime? _lastCleanedAt;
  bool _isLoading = true;
  bool _isClearing = false;

  @override
  void initState() {
    super.initState();
    final uid = ref.read(authProvider).user?.id;
    _service = widget.storageService ?? LocalStorageUsageService(userId: uid);
    _loadUsage();
  }

  Future<void> _loadUsage() async {
    if (mounted) {
      setState(() => _isLoading = true);
    }
    final authState = ref.read(authProvider);
    final accountId = authState.user?.id ?? authState.profile?.id;
    final interval = await _service.loadAutoCleanInterval(accountId: accountId);
    await _service.runAutoCleanIfNeeded(
      interval: interval,
      accountId: accountId,
    );
    final lastCleaned = await _service.loadLastCleanedAt(accountId: accountId);
    final snapshot = await _service.measureStorageOverview(
      isDecoyDatabase: authState.isDecoyActive,
      vaultSpace: authState.vaultSpace,
      isDuressSession: false,
    );
    if (!mounted) return;
    setState(() {
      _autoCleanInterval = interval;
      _lastCleanedAt = lastCleaned;
      _snapshot = snapshot;
      _isLoading = false;
    });
  }

  Future<void> _confirmClearCache() async {
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: MekaarCopy.storageClearCacheConfirmTitle,
      message: MekaarCopy.storageClearCacheConfirmMessage,
      isDestructive: false,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: MekaarColors.primaryOf(context),
            foregroundColor: MekaarColors.textOnBlue,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Bersihkan'),
        ),
      ],
    );

    if (confirmed != true || !mounted) return;
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() => _isClearing = true);

    final authState = ref.read(authProvider);
    final accountId = authState.user?.id ?? authState.profile?.id;
    int? deletedCount;
    Object? clearError;
    try {
      deletedCount = await _service.clearMediaCache(accountId: accountId);
    } catch (e) {
      clearError = e;
    } finally {
      final lastCleaned = await _service.loadLastCleanedAt(accountId: accountId);
      final updated = await _service.measureStorageOverview(
        isDecoyDatabase: authState.isDecoyActive,
        vaultSpace: authState.vaultSpace,
        isDuressSession: false,
      );
      if (mounted) {
        setState(() {
          _snapshot = updated;
          _lastCleanedAt = lastCleaned;
          _isClearing = false;
        });
      }
    }
    if (!mounted) return;
    if (clearError != null) {
      MekaarSnackbar.error(
        context,
        'Sebagian berkas cache media gagal dibersihkan. Coba lagi.',
      );
      return;
    }
    final count = deletedCount ?? 0;
    MekaarSnackbar.success(
      context,
      count > 0
          ? '$count berkas cache media dibersihkan.'
          : 'Cache media sudah bersih.',
    );
  }

  Future<void> _showAutoCleanSheet() async {
    final picked = await MekaarBottomSheet.show<AutoCacheCleanInterval>(
      context: context,
      title: MekaarCopy.storageAutoCleanTitle,
      subtitle: MekaarCopy.storageAutoCleanSubtitle,
      headerAlignment: MekaarSheetHeaderAlignment.center,
      showDragHandle: true,
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ...AutoCacheCleanInterval.values.map((option) {
                final selected = option == _autoCleanInterval;
                return ListTile(
                  leading: Icon(
                    SolarIconsOutline.clockCircle,
                    color: selected ? MekaarColors.primaryOf(ctx) : null,
                  ),
                  title: Text(option.label),
                  trailing: selected
                      ? Icon(
                          MekaarIcons.check,
                          color: MekaarColors.primaryOf(ctx),
                        )
                      : null,
                  onTap: () {
                    HapticService.trigger(MekaarHapticIntent.selection);
                    Navigator.pop(ctx, option);
                  },
                );
              }),
              const SizedBox(height: MekaarSpacing.md),
            ],
          ),
        );
      },
    );

    if (picked == null || !mounted) return;
    final authState = ref.read(authProvider);
    final accountId = authState.user?.id ?? authState.profile?.id;
    await _service.saveAutoCleanInterval(picked, accountId: accountId);
    await _loadUsage();
  }

  IconData _iconForCategory(MediaCacheCategory category) {
    switch (category) {
      case MediaCacheCategory.photos:
        return SolarIconsOutline.gallery;
      case MediaCacheCategory.videos:
        return SolarIconsOutline.videoFramePlayVertical;
      case MediaCacheCategory.audio:
        return SolarIconsOutline.microphone;
      case MediaCacheCategory.documents:
        return SolarIconsOutline.documentText;
    }
  }

  Widget _buildUsageRow({
    Key? rowKey,
    required IconData icon,
    required Color iconColor,
    required String label,
    required String value,
    bool emphasize = false,
  }) {
    return Padding(
      key: rowKey,
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 18, color: iconColor),
          const SizedBox(width: MekaarSpacing.sm),
          Expanded(
            child: Text(
              label,
              style: (emphasize
                      ? MekaarTypography.labelLG
                      : MekaarTypography.bodyMD)
                  .copyWith(
                    fontWeight: emphasize ? FontWeight.w700 : FontWeight.w500,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
            ),
          ),
          Text(
            value,
            style: (emphasize
                    ? MekaarTypography.labelLG
                    : MekaarTypography.labelMD)
                .copyWith(
                  fontWeight: emphasize ? FontWeight.w700 : FontWeight.w600,
                  color: emphasize
                      ? MekaarColors.accentTextOf(context)
                      : MekaarColors.textSecondaryOf(context),
                ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    final sizeLabel = _isLoading
        ? 'Menghitung...'
        : (snapshot?.formattedSize ?? '0 B');
    final fileCount = snapshot?.mediaCacheFileCount ?? 0;
    final nonEmptyCategories =
        snapshot?.nonEmptyCategories ?? const [];

    return MekaarScaffold(
      flat: true,
      appBar: const SettingsTopBar(title: MekaarCopy.storageScreenTitle),
      body: ListView(
        padding: const EdgeInsets.only(bottom: MekaarSpacing.xxxl),
        children: [
          // ──── Seksi 1: Cache Media Lokal + Rincian Kategori + Auto-Clean ────
          SettingsSectionHeader(
            title: MekaarCopy.storageLocalCacheTitle,
            padding: const EdgeInsets.fromLTRB(
              20,
              MekaarSpacing.lg,
              20,
              MekaarSpacing.xs,
            ),
            trailing: MekaarBadge(
              label: sizeLabel,
              color: MekaarColors.accentTextOf(context),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$fileCount berkas sementara terdekripsi di perangkat ini.',
                  style: MekaarTypography.labelMD.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  MekaarCopy.storageLocalCacheSubtitle,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textMutedOf(context),
                  ),
                ),
                if (nonEmptyCategories.isNotEmpty) ...[
                  const SizedBox(height: MekaarSpacing.sm),
                  ...nonEmptyCategories.map((entry) {
                    final cat = entry.key;
                    final usage = entry.value;
                    return Padding(
                      key: ValueKey('cache_cat_${cat.name}'),
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Icon(
                            _iconForCategory(cat),
                            size: 16,
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                          const SizedBox(width: MekaarSpacing.sm),
                          Expanded(
                            child: Text(
                              '${cat.label} (${usage.fileCount} berkas)',
                              style: MekaarTypography.bodySM.copyWith(
                                color: MekaarColors.textPrimaryOf(context),
                              ),
                            ),
                          ),
                          Text(
                            LocalStorageUsageService.formatBytes(usage.bytes),
                            style: MekaarTypography.labelMD.copyWith(
                              color: MekaarColors.textSecondaryOf(context),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ],
            ),
          ),
          const SizedBox(height: MekaarSpacing.xs),
          SettingsGroupCard(
            children: [
              SettingsNavTile(
                key: const ValueKey('storage_auto_clean_tile'),
                icon: SolarIconsOutline.clockCircle,
                title: MekaarCopy.storageAutoCleanTitle,
                valueText: _autoCleanInterval.label,
                onTap: _showAutoCleanSheet,
              ),
            ],
          ),
          if (_lastCleanedAt != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                20,
                0,
                20,
                MekaarSpacing.xs,
              ),
              child: Text(
                'Terakhir dibersihkan: ${LocalStorageUsageService.formatRelativeCleanedAt(_lastCleanedAt!)}',
                key: const ValueKey('storage_last_cleaned_label'),
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              20,
              MekaarSpacing.sm,
              20,
              MekaarSpacing.md,
            ),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('clear_media_cache_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: MekaarColors.primaryOf(context),
                  foregroundColor: MekaarColors.textOnBlue,
                ),
                onPressed: (_isLoading || _isClearing)
                    ? null
                    : _confirmClearCache,
                icon: const Icon(MekaarIcons.delete, size: 18),
                label: Text(
                  _isClearing
                      ? 'Membersihkan...'
                      : MekaarCopy.storageClearCacheAction,
                ),
              ),
            ),
          ),

          const SettingsDivider(indent: 20),

          // ──── Seksi 2: Penyimpanan Aplikasi (SQLCipher DB, Brankas, Total) ────
          Column(
            key: const ValueKey('storage_app_usage_card'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SettingsSectionHeader(
                title: MekaarCopy.storageAppSectionTitle,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Column(
                  children: [
                    _buildUsageRow(
                      rowKey: const ValueKey('storage_db_row'),
                      icon: SolarIconsOutline.chatSquareCode,
                      iconColor: MekaarColors.textSecondaryOf(context),
                      label: MekaarCopy.storageChatDatabaseTitle,
                      value: _isLoading
                          ? '...'
                          : (snapshot?.chatDatabaseBytes != null
                                ? LocalStorageUsageService.formatBytes(
                                    snapshot!.chatDatabaseBytes!,
                                  )
                                : '—'),
                    ),
                    if (snapshot?.showVaultRow == true)
                      _buildUsageRow(
                        rowKey: const ValueKey('storage_vault_row'),
                        icon: SolarIconsOutline.lock,
                        iconColor: MekaarColors.textSecondaryOf(context),
                        label: MekaarCopy.storageVaultFilesTitle,
                        value: _isLoading
                            ? '...'
                            : (snapshot?.vaultBytes != null
                                  ? LocalStorageUsageService.formatBytes(
                                      snapshot!.vaultBytes!,
                                    )
                                  : '—'),
                      ),
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: MekaarSpacing.xs),
                      child: SettingsDivider(indent: 0),
                    ),
                    _buildUsageRow(
                      rowKey: const ValueKey('storage_total_row'),
                      icon: SolarIconsOutline.pieChart2,
                      iconColor: MekaarColors.accentTextOf(context),
                      label: MekaarCopy.storageTotalTitle,
                      value: _isLoading
                          ? '...'
                          : LocalStorageUsageService.formatBytes(
                              snapshot?.totalStorageBytes ?? 0,
                            ),
                      emphasize: true,
                    ),
                  ],
                ),
              ),
            ],
          ),

          // ──── Seksi 3: Retensi Media Server ────
          MekaarBanner(
            key: const ValueKey('storage_server_retention_banner'),
            margin: const EdgeInsets.fromLTRB(20, MekaarSpacing.lg, 20, 0),
            color: MekaarColors.safeTextOf(context),
            icon: SolarIconsOutline.cloudStorage,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        MekaarCopy.storageServerRetentionTitle,
                        style: MekaarTypography.headingSM.copyWith(
                          color: MekaarColors.textPrimaryOf(context),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  MekaarCopy.storageServerRetentionSubtitle,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: MekaarSpacing.lg),
          const SettingsDivider(indent: 20),
          const SettingsSectionHeader(
            title: MekaarCopy.storageCallsSectionTitle,
          ),
          SettingsSwitchTile(
            key: const ValueKey('storage_call_data_saver_tile'),
            icon: MekaarIcons.dataSaver,
            iconColor: MekaarColors.guardianTeal,
            title: MekaarCopy.callDataSaverTitle,
            subtitle: MekaarCopy.callDataSaverSubtitle,
            value: ref.watch(callDataSaverProvider),
            onChanged: (value) =>
                ref.read(callDataSaverProvider.notifier).setEnabled(value),
          ),
        ],
      ),
    );
  }
}
