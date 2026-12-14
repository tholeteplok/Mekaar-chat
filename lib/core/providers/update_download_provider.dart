import 'dart:io';
import 'dart:math' as math;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/services/update_service.dart';

enum UpdateDownloadStatus {
  idle,
  downloading,
  paused,
  completed,
  error,
}

enum InstallResult {
  success,
  permissionRequired,
  failed,
  corruptApk,
}

class UpdateDownloadState {
  final UpdateDownloadStatus status;
  final AppUpdateInfo? info;
  final double progress;
  final int receivedBytes;
  final int totalBytes;
  final String? downloadedFilePath;
  final bool isMinimized;
  final bool hasAutoPrompted;
  final String? publicExportPath;
  final String? errorMessage;
  final String statusMessage;

  const UpdateDownloadState({
    this.status = UpdateDownloadStatus.idle,
    this.info,
    this.progress = 0.0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.downloadedFilePath,
    this.isMinimized = false,
    this.hasAutoPrompted = false,
    this.publicExportPath,
    this.errorMessage,
    this.statusMessage = '',
  });

  bool get isDownloading => status == UpdateDownloadStatus.downloading;
  bool get isPaused => status == UpdateDownloadStatus.paused;
  bool get isCompleted => status == UpdateDownloadStatus.completed;
  bool get hasActiveTask =>
      status == UpdateDownloadStatus.downloading ||
      status == UpdateDownloadStatus.paused ||
      status == UpdateDownloadStatus.completed;

  UpdateDownloadState copyWith({
    UpdateDownloadStatus? status,
    AppUpdateInfo? info,
    double? progress,
    int? receivedBytes,
    int? totalBytes,
    String? downloadedFilePath,
    bool? isMinimized,
    bool? hasAutoPrompted,
    String? publicExportPath,
    String? errorMessage,
    String? statusMessage,
  }) {
    return UpdateDownloadState(
      status: status ?? this.status,
      info: info ?? this.info,
      progress: progress ?? this.progress,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      downloadedFilePath: downloadedFilePath ?? this.downloadedFilePath,
      isMinimized: isMinimized ?? this.isMinimized,
      hasAutoPrompted: hasAutoPrompted ?? this.hasAutoPrompted,
      publicExportPath: publicExportPath ?? this.publicExportPath,
      errorMessage: errorMessage,
      statusMessage: statusMessage ?? this.statusMessage,
    );
  }
}

final updateDownloadProvider =
    StateNotifierProvider<UpdateDownloadController, UpdateDownloadState>((ref) {
  final updateService = ref.watch(updateServiceProvider);
  return UpdateDownloadController(updateService);
});

class UpdateDownloadController extends StateNotifier<UpdateDownloadState> {
  UpdateDownloadController(this._updateService)
      : super(const UpdateDownloadState());

  final UpdateService _updateService;
  int _lastUiUpdateTime = 0;
  bool _pauseRequested = false;

  /// Memulai atau melanjutkan proses unduhan APK pembaruan
  Future<void> startDownload(AppUpdateInfo updateInfo) async {
    if (!updateInfo.isInAppInstallSupported) {
      state = state.copyWith(
        status: UpdateDownloadStatus.error,
        info: updateInfo,
        statusMessage: 'Tidak didukung',
        errorMessage:
            'Pemasangan APK dalam aplikasi hanya tersedia pada build produksi Android.',
      );
      return;
    }
    if (state.isDownloading) return;
    _pauseRequested = false;

    final targetVersion = updateInfo.latestVersion;
    final expectedBytes = updateInfo.downloadSizeBytes;

    // Cek apakah file sudah 100% tersimpan sebelumnya dan lolos verifikasi SHA-256 + sertifikat
    final isAlreadyComplete = await _updateService.isApkFullyDownloaded(
      targetVersion,
      expectedBytes,
      expectedSha256: updateInfo.expectedSha256,
    );

    if (isAlreadyComplete) {
      final file = await _updateService.getUpdateFile(targetVersion);
      state = state.copyWith(
        status: UpdateDownloadStatus.completed,
        info: updateInfo,
        progress: 1.0,
        receivedBytes: expectedBytes > 0 ? expectedBytes : await file.length(),
        totalBytes: expectedBytes > 0 ? expectedBytes : await file.length(),
        downloadedFilePath: file.path,
        statusMessage: 'Pembaruan siap dipasang',
        errorMessage: null,
      );
      return;
    }

    // Periksa byte yang sudah tersimpan untuk resume
    final existingBytes =
        await _updateService.getDownloadedApkBytes(targetVersion);

    // Preflight ruang kosong penyimpanan sebelum memulai unduhan (U-10)
    if (expectedBytes > 0) {
      final spaceCheck = await _updateService.checkStorageSpaceForUpdate(
        expectedTotalBytes: expectedBytes,
        existingBytes: existingBytes,
      );
      if (!spaceCheck.hasEnoughSpace) {
        state = state.copyWith(
          status: UpdateDownloadStatus.error,
          info: updateInfo,
          receivedBytes: existingBytes,
          totalBytes: expectedBytes,
          errorMessage: spaceCheck.errorMessage,
          statusMessage: 'Ruang penyimpanan tidak cukup',
        );
        return;
      }
    }

    state = state.copyWith(
      status: UpdateDownloadStatus.downloading,
      info: updateInfo,
      receivedBytes: existingBytes,
      totalBytes: expectedBytes,
      progress: expectedBytes > 0
          ? (existingBytes / expectedBytes).clamp(0.0, 1.0)
          : 0.0,
      statusMessage: existingBytes > 0
          ? 'Melanjutkan unduhan...'
          : 'Mengunduh pembaruan...',
      errorMessage: null,
    );

    try {
      final file = await _updateService.downloadApk(
        downloadUrl: updateInfo.downloadUrl,
        version: targetVersion,
        expectedTotalBytes: expectedBytes,
        expectedSha256: updateInfo.expectedSha256,
        onProgress: (prog, received, total) {
          if (_pauseRequested) {
            throw Exception('PAUSED_BY_USER');
          }

          final now = DateTime.now().millisecondsSinceEpoch;
          final currentRec = math.max(state.receivedBytes, received);
          final currentTotal = total > 0 ? total : state.totalBytes;
          final currentProg =
              prog > 0 ? math.max(state.progress, prog) : state.progress;

          // Throttle state update ~60ms
          if ((now - _lastUiUpdateTime > 60) || prog >= 1.0) {
            _lastUiUpdateTime = now;
            final pct = (currentProg * 100).toInt();
            state = state.copyWith(
              receivedBytes: currentRec,
              totalBytes: currentTotal,
              progress: currentProg,
              statusMessage: currentProg >= 1.0
                  ? 'Pembaruan siap dipasang'
                  : 'Mengunduh $pct%...',
            );
          }
        },
      );

      state = state.copyWith(
        status: UpdateDownloadStatus.completed,
        progress: 1.0,
        downloadedFilePath: file.path,
        statusMessage: 'Pembaruan siap dipasang',
        errorMessage: null,
      );
    } catch (e) {
      final errText = e.toString().replaceFirst('Exception: ', '').trim();
      if (errText == 'PAUSED_BY_USER' || _pauseRequested) {
        state = state.copyWith(
          status: UpdateDownloadStatus.paused,
          statusMessage: 'Unduhan dijeda',
          errorMessage: null,
        );
      } else {
        state = state.copyWith(
          status: UpdateDownloadStatus.error,
          errorMessage: errText,
          statusMessage: 'Unduhan terputus',
        );
      }
    }
  }

  /// Menjeda proses unduhan sementara
  void pauseDownload() {
    if (state.isDownloading) {
      _pauseRequested = true;
      state = state.copyWith(
        status: UpdateDownloadStatus.paused,
        statusMessage: 'Unduhan dijeda',
      );
    }
  }

  /// Meminimalkan bottom sheet ke floating pill tanpa memutus proses unduh
  void minimize() {
    state = state.copyWith(isMinimized: true);
  }

  /// Membuka kembali tampilan bottom sheet penuh dari floating pill
  void maximize() {
    state = state.copyWith(isMinimized: false);
  }

  /// Menandai bahwa prompt instalasi telah ditampilkan ke pengguna
  void markAutoPrompted() {
    state = state.copyWith(hasAutoPrompted: true);
  }

  /// Mereset flag auto prompt jika diperlukan
  void resetAutoPrompt() {
    state = state.copyWith(hasAutoPrompted: false);
  }

  /// Membuka file APK untuk instalasi paket native Android atau fallback jika gagal
  Future<InstallResult> triggerInstall() async {
    final path = state.downloadedFilePath;
    if (path == null) return InstallResult.failed;
    final file = File(path);
    if (!await file.exists()) return InstallResult.failed;

    final ver = state.info?.latestVersion ?? '';

    // Verifikasi integritas berkas APK (ZIP, SHA-256 & sertifikat native) sebelum installer
    final isValid = await _updateService.verifyApkFile(
      file,
      expectedBytes: state.totalBytes > 0 ? state.totalBytes : null,
      expectedSha256: state.info?.expectedSha256,
    );
    if (!isValid) {
      if (ver.isNotEmpty) {
        await _updateService.deleteDownloadedApk(ver);
      }
      state = state.copyWith(
        status: UpdateDownloadStatus.error,
        errorMessage:
            'Berkas unduhan rusak atau tidak lengkap. Cache telah dibersihkan.',
        statusMessage: 'Berkas rusak',
      );
      return InstallResult.corruptApk;
    }

    // Periksa izin instalasi aplikasi tidak dikenal
    final canInstall = await _updateService.canRequestPackageInstalls();
    if (!canInstall) {
      await _updateService.openInstallPermissionSettings();
      return InstallResult.permissionRequired;
    }

    // Jalankan installer native Android langsung tanpa menduplikasi berkas
    final success = await _updateService.installApk(path);
    if (success) {
      return InstallResult.success;
    }

    // Periksa kembali apakah gagal karena verifikasi Android menolak paket
    final isValidAfterFail = await _updateService.verifyApkFile(
      file,
      expectedSha256: state.info?.expectedSha256,
    );
    if (!isValidAfterFail) {
      if (ver.isNotEmpty) {
        await _updateService.deleteDownloadedApk(ver);
      }
      state = state.copyWith(
        status: UpdateDownloadStatus.error,
        errorMessage:
            'Berkas APK tidak kompatibel atau rusak. Cache telah dibersihkan.',
        statusMessage: 'Gagal dipasang',
      );
      return InstallResult.corruptApk;
    }

    // Fallback: Jika installer native gagal dibuka langsung di perangkat ini,
    // sediakan salinan di folder Download agar pengguna tetap dapat memasang manual.
    if (state.publicExportPath == null) {
      final fileName = 'Mekaar-v${ver.isNotEmpty ? ver : 'update'}.apk';
      final publicPath =
          await _updateService.exportToPublicDownloads(path, fileName);
      if (publicPath != null) {
        state = state.copyWith(publicExportPath: publicPath);
      }
    }

    return InstallResult.failed;
  }

  /// Menghapus cache APK dan mereset status unduhan (menghilangkan floating pill)
  Future<void> deleteCacheAndReset() async {
    _pauseRequested = true;
    final ver = state.info?.latestVersion;
    if (ver != null && ver.isNotEmpty) {
      await _updateService.deleteDownloadedApk(ver);
    }
    state = const UpdateDownloadState();
  }

  /// Menghapus cache APK lama dan mengunduh ulang dari awal (0%)
  Future<void> deleteAndRetryDownload(AppUpdateInfo updateInfo) async {
    _pauseRequested = true;
    final ver = updateInfo.latestVersion;
    if (ver.isNotEmpty) {
      await _updateService.deleteDownloadedApk(ver);
    }
    state = UpdateDownloadState(
      status: UpdateDownloadStatus.idle,
      info: updateInfo,
      progress: 0.0,
      receivedBytes: 0,
      totalBytes: updateInfo.downloadSizeBytes,
      isMinimized: state.isMinimized,
    );
    await startDownload(updateInfo);
  }

  /// Membuka folder Download publik sistem Android dan memastikan file telah tersedia
  Future<bool> openDownloadsFolder() async {
    final path = state.downloadedFilePath;
    if (path != null && state.publicExportPath == null) {
      final ver = state.info?.latestVersion ?? 'update';
      final fileName = 'Mekaar-v$ver.apk';
      final publicPath =
          await _updateService.exportToPublicDownloads(path, fileName);
      if (publicPath != null) {
        state = state.copyWith(publicExportPath: publicPath);
      }
    }
    return _updateService.openDownloadsFolder();
  }

  /// Membatalkan atau mereset unduhan dan menyembunyikan floating pill
  void dismiss() {
    _pauseRequested = true;
    state = const UpdateDownloadState();
  }
}
