/// Resolver tunggal terpusat untuk nama tampilan efektif profil/kontak.
///
/// Urutan prioritas:
/// `alias` (opsional, khusus kontak) → `displayName` → `fullName` → `username` → `fallback`.
/// Setiap kandidat di-trim terlebih dahulu sehingga string kosong atau spasi saja
/// dianggap tidak terisi dan jatuh ke tingkat berikutnya.
class ProfileNameResolver {
  const ProfileNameResolver._();

  static String resolve({
    String? alias,
    String? displayName,
    String? fullName,
    String? username,
    String fallback = 'Pengguna Mekaar',
  }) {
    for (final candidate in [alias, displayName, fullName, username]) {
      final trimmed = candidate?.trim();
      if (trimmed != null && trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return fallback;
  }

  static String fromMap(
    Map<String, dynamic>? profile, {
    String? alias,
    String fallback = 'Pengguna Mekaar',
  }) {
    return resolve(
      alias: alias,
      displayName: profile?['display_name'] as String?,
      fullName: profile?['full_name'] as String?,
      username: profile?['username'] as String?,
      fallback: fallback,
    );
  }
}
