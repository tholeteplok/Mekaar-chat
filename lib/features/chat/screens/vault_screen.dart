import 'dart:async';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:photo_view/photo_view.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/media_attachment_limits.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/video/mekaar_video_player_controller.dart';
import '../../../core/widgets/video/mekaar_video_player_screen.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_toggle_controls.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/vault_item.dart';
import '../../../data/repositories/screen_protection_repository.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/file_export_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/screen_protection_provider.dart';
import '../providers/vault_provider.dart';

/// Layar antarmuka Brankas Berkas Mekaar.
///
/// Menyediakan tempat penyimpanan rahasia yang terproteksi PIN untuk berkas media,
/// foto, video, rekaman suara, dan dokumen yang disimpan dari percakapan obrolan.
class VaultScreen extends ConsumerStatefulWidget {
  const VaultScreen({super.key});

  @override
  ConsumerState<VaultScreen> createState() => _VaultScreenState();
}

class _VaultScreenState extends ConsumerState<VaultScreen>
    with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _searchFocusNode;
  Timer? _searchDebounceTimer;
  bool _isSearchActive = false;
  String _searchQuery = '';
  AudioPlayer? _audioPlayer;
  String? _currentlyPlayingId;
  bool _isPlayingAudio = false;
  String? _currentTempAudioPath;
  final Set<String> _pendingShredTempPaths = <String>{};
  late final ScreenProtectionController _screenProtection;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _screenProtection = ref.read(screenProtectionControllerProvider);
    unawaited(_screenProtection.enterMandatorySurface('vault_screen'));
    _searchFocusNode = FocusNode();
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _shredPendingTempFiles();
    }
  }

  void _shredPendingTempFiles() {
    if (_pendingShredTempPaths.isEmpty) return;
    final paths = _pendingShredTempPaths.toList();
    _pendingShredTempPaths.clear();
    for (final path in paths) {
      unawaited(AegisShredderService.instance.shredFile(path));
    }
  }

  void _onSearchChanged() {
    _searchDebounceTimer?.cancel();
    _searchDebounceTimer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) {
        final query = _searchController.text.trim();
        if (query != _searchQuery) {
          setState(() => _searchQuery = query);
          ref.read(vaultItemsProvider.notifier).loadItems(query: query);
        }
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchDebounceTimer?.cancel();
    _searchFocusNode.dispose();
    _audioPlayer?.stop();
    _audioPlayer?.dispose();
    if (_currentTempAudioPath != null) {
      unawaited(AegisShredderService.instance.shredFile(_currentTempAudioPath!));
      _currentTempAudioPath = null;
    }
    _shredPendingTempFiles();
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    LocalVaultDatabase.instance.close();
    DatabaseKeyService.instance.lockVault();
    unawaited(_screenProtection.leaveMandatorySurface('vault_screen'));
    super.dispose();
  }

  Future<void> _togglePlayAudio(VaultItem item) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    try {
      _audioPlayer ??= AudioPlayer();

      if (_currentlyPlayingId == item.id && _isPlayingAudio) {
        await _audioPlayer!.pause();
        if (mounted) setState(() => _isPlayingAudio = false);
        return;
      }

      await _audioPlayer!.stop();
      _audioPlayer!.onPlayerComplete.listen((_) {
        if (mounted) {
          setState(() {
            _isPlayingAudio = false;
            _currentlyPlayingId = null;
          });
        }
      });

      if (_currentTempAudioPath != null && _currentTempAudioPath != item.localPath) {
        unawaited(AegisShredderService.instance.shredFile(_currentTempAudioPath!));
        _currentTempAudioPath = null;
      }

      final repo = ref.read(vaultRepositoryProvider);
      final playFile = await repo.getDecryptedMedia(item);
      if (playFile.path != item.localPath) {
        _currentTempAudioPath = playFile.path;
      }

      await _audioPlayer!.play(DeviceFileSource(playFile.path));
      if (mounted) {
        setState(() {
          _currentlyPlayingId = item.id;
          _isPlayingAudio = true;
        });
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Tidak dapat memutar rekaman suara.');
      }
    }
  }

  Future<void> _openImageViewer(VaultItem item) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final repo = ref.read(vaultRepositoryProvider);
    final File displayFile;
    try {
      displayFile = await repo.getDecryptedMedia(item);
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal mendekripsi berkas gambar dari brankas.');
      }
      return;
    }

    if (!displayFile.existsSync()) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Berkas fisik sudah tidak ditemukan.');
      }
      return;
    }

    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: Text(
              item.fileName,
              style: const TextStyle(fontSize: 16),
            ),
            actions: [
              IconButton(
                icon: const Icon(MekaarIcons.delete),
                tooltip: 'Hapus dari Brankas',
                onPressed: () {
                  Navigator.pop(context);
                  _confirmDeleteItem(item);
                },
              ),
            ],
          ),
          body: Center(
            child: PhotoView(
              imageProvider: FileImage(displayFile),
              minScale: PhotoViewComputedScale.contained,
              maxScale: PhotoViewComputedScale.covered * 3.0,
            ),
          ),
        ),
      ),
    );

    // Musnahkan berkas dekripsi sementara setelah penampil ditutup
    if (displayFile.path != item.localPath) {
      unawaited(AegisShredderService.instance.shredFile(displayFile.path));
    }
  }

  Future<void> _openVideoViewer(VaultItem item) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    _shredPendingTempFiles();

    final repo = ref.read(vaultRepositoryProvider);
    final File tempFile;
    try {
      tempFile = await repo.getDecryptedMedia(item);
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal mendekripsi video dari brankas.');
      }
      return;
    }

    if (!tempFile.existsSync()) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Berkas fisik sudah tidak ditemukan.');
      }
      return;
    }

    if (!mounted) {
      if (tempFile.path != item.localPath) {
        unawaited(AegisShredderService.instance.shredFile(tempFile.path));
      }
      return;
    }

    if (tempFile.path != item.localPath) {
      _pendingShredTempPaths.add(tempFile.path);
    }

    await MekaarVideoPlayerScreen.open(
      context,
      file: tempFile,
      kind: VideoPlaybackKind.vault,
      title: item.fileName,
      onClosed: (closedFile, _) async {
        if (closedFile.path != item.localPath) {
          _pendingShredTempPaths.remove(closedFile.path);
          await AegisShredderService.instance.shredFile(closedFile.path);
        }
      },
    );
  }

  Future<void> _openExternalFile(VaultItem item) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    _shredPendingTempFiles();

    final repo = ref.read(vaultRepositoryProvider);
    final File tempFile;
    try {
      tempFile = await repo.getDecryptedMedia(item);
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal mendekripsi berkas dari brankas.');
      }
      return;
    }

    if (!tempFile.existsSync()) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Berkas fisik sudah tidak ditemukan.');
      }
      return;
    }

    if (tempFile.path != item.localPath) {
      _pendingShredTempPaths.add(tempFile.path);
    }

    final rawMime = item.mimeType?.trim();
    final resolvedMime = (rawMime != null && rawMime.isNotEmpty)
        ? rawMime
        : VaultFileType.inferMimeType(
            item.fileName,
            fallbackType: item.fileType,
          );

    final opened = await FileExportService.openFileWithChooser(
      file: tempFile,
      mimeType: resolvedMime,
    );
    if (!opened) {
      if (tempFile.path != item.localPath) {
        _pendingShredTempPaths.remove(tempFile.path);
        unawaited(AegisShredderService.instance.shredFile(tempFile.path));
      }
      if (mounted) {
        MekaarSnackbar.info(
          context,
          'Tidak ada aplikasi yang dapat membuka berkas ini.',
        );
      }
    }
  }

  void _openVaultItem(VaultItem item) {
    switch (item.fileType) {
      case VaultFileType.image:
        _openImageViewer(item);
        break;
      case VaultFileType.audio:
        _togglePlayAudio(item);
        break;
      case VaultFileType.video:
        _openVideoViewer(item);
        break;
      case VaultFileType.document:
      case VaultFileType.other:
        _openExternalFile(item);
        break;
    }
  }

  void _confirmDeleteItem(VaultItem item) {
    MekaarDialog.showConfirmation<void>(
      context: context,
      title: 'Hapus dari Brankas?',
      message:
          'Berkas "${item.fileName}" akan dihapus permanen dari brankas penyimpanan rahasia.',
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.sosRed,
            foregroundColor: Colors.white,
          ),
          onPressed: () async {
            Navigator.pop(context);
            if (_currentlyPlayingId == item.id) {
              await _audioPlayer?.stop();
            }
            final success =
                await ref.read(vaultItemsProvider.notifier).deleteItem(item.id);
            if (!mounted) return;
            if (success) {
              MekaarSnackbar.success(
                context,
                'Berkas berhasil dihapus dari Brankas',
              );
            } else {
              MekaarSnackbar.error(
                context,
                'Gagal menghapus berkas dari Brankas.',
              );
            }
          },
          child: const Text('Hapus'),
        ),
      ],
    );
  }

  Future<void> _handleVaultPinLockToggle(bool targetEnabled) async {
    HapticService.trigger(MekaarHapticIntent.selection);

    if (!targetEnabled) {
      final confirmed = await MekaarDialog.showConfirmation<bool>(
        context: context,
        isDestructive: true,
        icon: const Icon(
          SolarIconsBold.shieldWarning,
          color: MekaarColors.warnAmber,
          size: 28,
        ),
        title: 'Nonaktifkan PIN Brankas Berkas?',
        message:
            'Brankas Berkas dapat langsung dibuka tanpa memasukkan PIN, dan kunci akses akan disimpan di Keystore perangkat agar berkas tetap bisa dibuka. Siapa pun yang memegang ponsel dapat melihat seluruh foto, video, suara, dan dokumen di dalam Brankas.',
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Tetap Terkunci'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Lanjutkan'),
          ),
        ],
      );

      if (confirmed != true || !mounted) return;

      final verifiedPin = await MekaarPinVerificationSheet.verifyAndReturnPin(
        context,
        title: 'Verifikasi PIN',
        subtitle:
            'Masukkan 6 digit PIN Anda untuk mematikan kunci Brankas Berkas',
        bindToActiveSession: true,
      );
      if (verifiedPin == null || !mounted) return;

      if (!ref.read(authProvider).isGuestActive) {
        await DatabaseKeyService.instance.storePinlessMasterVaultUnlock(
          verifiedPin,
        );
      }
      await ref.read(vaultPinLockEnabledProvider.notifier).setEnabled(false);
      if (mounted) {
        MekaarSnackbar.warning(
          context,
          'Kunci PIN Brankas Berkas dinonaktifkan.',
        );
      }
      return;
    }

    final verified = await MekaarPinVerificationSheet.verify(
      context,
      title: 'Verifikasi PIN',
      subtitle:
          'Masukkan 6 digit PIN Anda untuk mengaktifkan kembali kunci Brankas Berkas',
      bindToActiveSession: true,
    );
    if (!verified || !mounted) return;

    if (!ref.read(authProvider).isGuestActive) {
      await DatabaseKeyService.instance.clearPinlessMasterVaultUnlock();
    }
    await ref.read(vaultPinLockEnabledProvider.notifier).setEnabled(true);
    if (mounted) {
      MekaarSnackbar.success(
        context,
        'Kunci PIN Brankas Berkas diaktifkan kembali.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedFilter = ref.watch(vaultFilterProvider);
    final vaultItemsState = ref.watch(vaultItemsProvider);
    final vaultPinLockEnabled = ref.watch(vaultPinLockEnabledProvider);
    final authState = ref.watch(authProvider);
    final showPinLockSwitch = !authState.isDuressActive;

    return MekaarScaffold(
      appBar: MekaarTopBar(
        title: 'Brankas Berkas',
        actions: [
          IconButton(
            icon: Icon(
              _isSearchActive
                  ? SolarIconsOutline.closeCircle
                  : SolarIconsOutline.magnifier,
              color: MekaarColors.primaryOf(context),
            ),
            tooltip: _isSearchActive ? 'Tutup Pencarian' : 'Cari Berkas',
            onPressed: () {
              setState(() {
                _isSearchActive = !_isSearchActive;
                if (!_isSearchActive) {
                  _searchDebounceTimer?.cancel();
                  _searchFocusNode.unfocus();
                  _searchController.clear();
                  _searchQuery = '';
                  ref.read(vaultItemsProvider.notifier).loadItems(query: '');
                } else {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && _searchFocusNode.canRequestFocus) {
                      _searchFocusNode.requestFocus();
                    }
                  });
                }
              });
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // Bar Pencarian jika aktif
          if (_isSearchActive)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: TextField(
                key: const ValueKey('vault_search_input'),
                controller: _searchController,
                focusNode: _searchFocusNode,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Cari nama berkas atau pengirim...',
                  prefixIcon: const Icon(SolarIconsOutline.magnifier),
                  filled: true,
                  fillColor: MekaarColors.surface2Of(context),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),

          // Switch On/Off Kunci PIN Brankas Berkas (tampil kedua sesi)
          if (showPinLockSwitch && !_isSearchActive)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                MekaarSpacing.lg,
                MekaarSpacing.sm,
                MekaarSpacing.lg,
                MekaarSpacing.xs,
              ),
              child: CustomCard(
                padding: EdgeInsets.zero,
                child: MekaarSwitchTile(
                  controlKey: const ValueKey('vault_pin_lock_switch'),
                  title: 'Kunci PIN Brankas',
                  subtitle: vaultPinLockEnabled
                      ? 'Wajib PIN setiap membuka brankas'
                      : 'Brankas terbuka langsung tanpa PIN',
                  value: vaultPinLockEnabled,
                  onChanged: _handleVaultPinLockToggle,
                  leading: Icon(
                    vaultPinLockEnabled
                        ? SolarIconsBold.lockKeyhole
                        : SolarIconsOutline.lockUnlocked,
                    color: vaultPinLockEnabled
                        ? MekaarColors.primaryOf(context)
                        : MekaarColors.warnTextOf(context),
                    size: 22,
                  ),
                ),
              ),
            ),

          // Chips Kategori
          _buildCategoryChips(selectedFilter),

          // Daftar Berkas
          Expanded(
            child: vaultItemsState.when(
              loading: () => const Center(
                child: CircularProgressIndicator(),
              ),
              error: (e, _) => Center(
                child: MekaarStateView(
                  illustration: ErrorResolver.resolveIllustration(e),
                  stateIcon: ErrorResolver.resolveIllustration(e) == null
                      ? ErrorResolver.resolveIcon(e)
                      : null,
                  stateIconColor: ErrorResolver.resolveIconColor(e, context),
                  title: 'Gagal Memuat Brankas',
                  message: ErrorResolver.resolve(e),
                  actionLabel: 'Coba Lagi',
                  onAction: () =>
                      ref.read(vaultItemsProvider.notifier).refresh(),
                ),
              ),
              data: (items) {
                if (items.isEmpty) {
                  return Center(
                    child: MekaarStateView(
                      illustration: _searchQuery.isNotEmpty
                          ? MikaIllustrationType.emptySearch
                          : MikaIllustrationType.emptyVault,
                      title: _searchQuery.isNotEmpty
                          ? 'Berkas Tidak Ditemukan'
                          : 'Brankas Terkunci & Aman',
                      message: _searchQuery.isNotEmpty
                          ? 'Tidak ada berkas yang cocok dengan "$_searchQuery".'
                          : MediaAttachmentLimits.vaultRetentionHint,
                    ),
                  );
                }

                return RefreshIndicator(
                  onRefresh: () =>
                      ref.read(vaultItemsProvider.notifier).refresh(),
                  child: ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final item = items[index];
                      return _buildVaultItemTile(context, item);
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryChips(VaultFileType? selectedFilter) {
    final categories = <({String label, VaultFileType? type, IconData icon})>[
      (label: 'Semua', type: null, icon: SolarIconsOutline.folder),
      (label: 'Gambar', type: VaultFileType.image, icon: SolarIconsOutline.gallery),
      (label: 'Video', type: VaultFileType.video, icon: SolarIconsOutline.videocamera),
      (label: 'Audio', type: VaultFileType.audio, icon: SolarIconsOutline.microphone),
      (label: 'Dokumen', type: VaultFileType.document, icon: SolarIconsOutline.document),
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: categories.map((cat) {
          final isSelected = selectedFilter == cat.type;
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              avatar: Icon(
                cat.icon,
                size: 16,
                color: isSelected
                    ? Colors.white
                    : MekaarColors.primaryOf(context),
              ),
              label: Text(cat.label),
              selected: isSelected,
              selectedColor: MekaarColors.primaryOf(context),
              backgroundColor: MekaarColors.surface2Of(context),
              labelStyle: MekaarTypography.caption.copyWith(
                fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                color: isSelected
                    ? Colors.white
                    : MekaarColors.textPrimaryOf(context),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(
                  color: isSelected
                      ? MekaarColors.primaryOf(context)
                      : Colors.transparent,
                ),
              ),
              onSelected: (_) {
                HapticService.trigger(MekaarHapticIntent.selection);
                ref.read(vaultFilterProvider.notifier).state = cat.type;
              },
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildVaultItemTile(BuildContext context, VaultItem item) {
    final dateStr = DateFormat('dd MMM yyyy, HH:mm').format(item.savedAt);
    final isPlayingThis =
        _currentlyPlayingId == item.id && _isPlayingAudio;

    return Column(
      children: [
        InkWell(
          onTap: () => _openVaultItem(item),
          child: Row(
            children: [
              // Thumbnail / Icon
              _buildItemThumbnail(item, isPlayingThis),
              const SizedBox(width: 14),

              // Info
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.fileName,
                      style: MekaarTypography.bodyMD.copyWith(
                        fontWeight: FontWeight.w600,
                        color: MekaarColors.textPrimaryOf(context),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${item.formattedFileSize} • $dateStr',
                      style: MekaarTypography.caption.copyWith(
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                    if (item.senderName != null &&
                        item.senderName!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Dari: ${item.senderName}',
                        style: MekaarTypography.caption.copyWith(
                          color: MekaarColors.primaryOf(context),
                          fontWeight: FontWeight.w500,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),

              // Opsi Menu
              PopupMenuButton<String>(
                icon: Icon(
                  SolarIconsOutline.menuDots,
                  color: MekaarColors.textSecondaryOf(context),
                  size: 20,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                color: MekaarColors.surfaceOf(context),
                onSelected: (val) {
                  if (val == 'open') {
                    _openVaultItem(item);
                  } else if (val == 'delete') {
                    _confirmDeleteItem(item);
                  }
                },
                itemBuilder: (ctx) => [
                  PopupMenuItem(
                    value: 'open',
                    child: Row(
                      children: [
                        Icon(
                          SolarIconsOutline.eye,
                          color: MekaarColors.primaryOf(context),
                          size: 18,
                        ),
                        const SizedBox(width: 10),
                        const Text('Buka Berkas'),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    child: Row(
                      children: [
                        const Icon(
                          MekaarIcons.delete,
                          color: MekaarColors.sosRed,
                          size: 18,
                        ),
                        const SizedBox(width: 10),
                        const Text(
                          'Hapus dari Brankas',
                          style: TextStyle(color: MekaarColors.sosRed),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Divider(
          height: 1,
          thickness: 0.8,
          indent: 72,
          color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
        ),
      ],
    );
  }

  Widget _buildItemThumbnail(VaultItem item, bool isPlayingAudio) {
    if (item.fileType == VaultFileType.image && item.existsOnDisk() && !item.localPath.endsWith('.aegis')) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.file(
          File(item.localPath),
          width: 52,
          height: 52,
          fit: BoxFit.cover,
          errorBuilder: (_, error, stack) => _buildFallbackIcon(item),
        ),
      );
    }

    if (item.fileType == VaultFileType.audio) {
      return Container(
        width: 52,
        height: 52,
        decoration: BoxDecoration(
          color: isPlayingAudio
              ? MekaarColors.primaryOf(context)
              : MekaarColors.primaryOf(context).withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(
          isPlayingAudio
              ? SolarIconsOutline.pause
              : SolarIconsOutline.play,
          color: isPlayingAudio ? Colors.white : MekaarColors.primaryOf(context),
          size: 24,
        ),
      );
    }

    return _buildFallbackIcon(item);
  }

  Widget _buildFallbackIcon(VaultItem item) {
    IconData icon;
    Color color;

    switch (item.fileType) {
      case VaultFileType.image:
        icon = SolarIconsOutline.gallery;
        color = AppColors.blue;
        break;
      case VaultFileType.video:
        icon = SolarIconsOutline.videocamera;
        color = Colors.purple;
        break;
      case VaultFileType.audio:
        icon = SolarIconsOutline.microphone;
        color = Colors.teal;
        break;
      case VaultFileType.document:
        icon = SolarIconsOutline.document;
        color = Colors.orange;
        break;
      case VaultFileType.other:
        icon = SolarIconsOutline.file;
        color = Colors.grey;
        break;
    }

    return Container(
      width: 52,
      height: 52,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(icon, color: color, size: 26),
    );
  }
}
