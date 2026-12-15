/// Utilitas bersama untuk sanitasi, validasi, dan pembandingan SemVer numerik per segmen.
class AppVersionUtils {
  AppVersionUtils._();

  static final RegExp _digitsOnly = RegExp(r'^\d+$');

  /// Membersihkan prefix 'v'/'V' dan whitespace dari string versi.
  static String sanitizeVersion(String version) {
    var clean = version.trim();
    if (clean.toLowerCase().startsWith('v')) {
      clean = clean.substring(1).trim();
    }
    return clean;
  }

  /// Mengembalikan true jika [version] (setelah sanitasi) berbentuk SemVer numerik valid
  /// seperti `2.12.1`, `v2.12.1`, `2.12`, atau `2.12.1+123`.
  static bool isValidSemver(String version) {
    final clean = sanitizeVersion(version);
    if (clean.isEmpty) return false;
    final parts = clean.split('+');
    if (parts.length > 2) return false;
    final mainSegments = parts[0].split('.');
    if (mainSegments.isEmpty) return false;
    for (final seg in mainSegments) {
      if (!_digitsOnly.hasMatch(seg)) return false;
    }
    if (parts.length == 2 && !_digitsOnly.hasMatch(parts[1])) {
      return false;
    }
    return true;
  }

  /// Membandingkan dua string SemVer (misal "1.1.0" vs "1.0.0+1").
  /// Mengembalikan true jika [latestVersion] lebih baru daripada [currentVersion].
  static bool isNewerVersion(String latestVersion, String currentVersion) {
    final cleanLatest = sanitizeVersion(latestVersion);
    final cleanCurrent = sanitizeVersion(currentVersion);

    final latestParts = cleanLatest.split('+');
    final currentParts = cleanCurrent.split('+');

    final latestSemver = latestParts[0].split('.');
    final currentSemver = currentParts[0].split('.');

    final maxLen = latestSemver.length > currentSemver.length
        ? latestSemver.length
        : currentSemver.length;

    for (int i = 0; i < maxLen; i++) {
      final lNum =
          i < latestSemver.length ? int.tryParse(latestSemver[i]) ?? 0 : 0;
      final cNum =
          i < currentSemver.length ? int.tryParse(currentSemver[i]) ?? 0 : 0;

      if (lNum > cNum) return true;
      if (lNum < cNum) return false;
    }

    if (latestParts.length > 1 && currentParts.length > 1) {
      final lBuild = int.tryParse(latestParts[1]) ?? 0;
      final cBuild = int.tryParse(currentParts[1]) ?? 0;
      if (lBuild > cBuild) return true;
    }

    return false;
  }

  /// Menentukan apakah [releaseVersion] boleh ditampilkan pada aplikasi [installedVersion].
  /// Fail-closed (`false`) jika salah satu versi kosong/tidak valid atau [releaseVersion]
  /// lebih baru daripada [installedVersion].
  static bool isReleaseEligibleForInstalledVersion({
    required String releaseVersion,
    required String installedVersion,
  }) {
    if (!isValidSemver(releaseVersion) || !isValidSemver(installedVersion)) {
      return false;
    }
    return !isNewerVersion(releaseVersion, installedVersion);
  }
}
