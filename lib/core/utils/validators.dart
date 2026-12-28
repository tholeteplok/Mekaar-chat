/// MekaarValidators — Kumpulan validator input terpusat.
/// Dipakai oleh semua form field di app (login, register, add_guardian, etc.)
class MekaarValidators {
  MekaarValidators._();

  // ─────────────────────────────────────────
  // Email
  // ─────────────────────────────────────────
  static String? email(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Email tidak boleh kosong';
    }
    final emailRegex = RegExp(r'^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$');
    if (!emailRegex.hasMatch(value.trim())) {
      return 'Format email tidak valid';
    }
    return null;
  }

  // ─────────────────────────────────────────
  // Password
  // ─────────────────────────────────────────
  static String? password(String? value) {
    if (value == null || value.isEmpty) {
      return 'Password tidak boleh kosong';
    }
    if (value.length < 6) {
      return 'Password minimal 6 karakter';
    }
    return null;
  }

  // ─────────────────────────────────────────
  // Username
  // ─────────────────────────────────────────
  static const int usernameMinLength = 6;
  static const int usernameMaxLength = 30;
  static const int _usernameLookupMinLength = 3;

  /// Karakter & struktur yang diizinkan untuk pembuatan username baru:
  /// 6–30 karakter huruf kecil (`a-z`) dan angka (`0-9`), wajib diawali dan
  /// diakhiri huruf/angka, dengan maksimal satu titik (`.`) atau tanda hubung
  /// (`-`) di tengah.
  static final RegExp usernameRegex = RegExp(r'^[a-z0-9]+([.-][a-z0-9]+)?$');

  /// Karakter yang diizinkan saat mencari/login akun yang mungkin dibuat
  /// sebelum aturan baru (masih menerima garis bawah legacy `_`, huruf besar,
  /// pemisah berulang, dan panjang mulai 3 karakter).
  static final RegExp _usernameLookupRegex = RegExp(r'^[a-z0-9._-]+$');

  static final RegExp _whitespaceRegex = RegExp(r'\s');
  static final RegExp _uppercaseRegex = RegExp(r'[A-Z]');

  static const String usernameFormatError =
      'Username 6–30 karakter huruf kecil dan angka, maksimal satu titik atau tanda hubung di tengah.';

  /// Normalisasi input pencarian/login username: hapus spasi pinggir,
  /// kupas prefiks `@` di awal (jika bukan email), dan ubah ke huruf kecil.
  static String normalizeUsernameQuery(String value) {
    var clean = value.trim();
    if (clean.startsWith('@') && !clean.substring(1).contains('@')) {
      clean = clean.substring(1).trim();
    }
    return clean.toLowerCase();
  }

  /// Validasi ketat saat mendaftar / mengatur username baru.
  /// Hanya menerima 6–30 karakter huruf kecil (`a-z`) dan angka (`0-9`),
  /// diawali & diakhiri huruf/angka, dengan maksimal satu titik (`.`) atau
  /// tanda hubung (`-`) di tengah, tanpa spasi.
  static String? username(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Username tidak boleh kosong';
    }
    if (_whitespaceRegex.hasMatch(value)) {
      return 'Username tidak boleh mengandung spasi';
    }
    if (value.length < usernameMinLength) {
      return 'Username minimal $usernameMinLength karakter';
    }
    if (value.length > usernameMaxLength) {
      return 'Username maksimal $usernameMaxLength karakter';
    }
    if (_uppercaseRegex.hasMatch(value)) {
      return 'Username harus menggunakan huruf kecil (a-z)';
    }
    if (!usernameRegex.hasMatch(value)) {
      return usernameFormatError;
    }
    return null;
  }

  /// Validasi input pencarian username (Tambah Guardian / Kontak / Login).
  /// Menormalisasi prefiks `@` dan huruf besar/kecil agar ramah pencarian,
  /// menolak spasi & tanda baca liar, serta tetap kompatibel dengan akun lama
  /// yang mungkin masih memiliki `_`, huruf besar, pemisah ganda, atau < 6 karakter.
  static String? usernameLookup(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Username tidak boleh kosong';
    }
    final normalized = normalizeUsernameQuery(value);
    if (normalized.isEmpty) {
      return 'Username tidak boleh kosong';
    }
    if (_whitespaceRegex.hasMatch(normalized)) {
      return 'Username tidak boleh mengandung spasi';
    }
    if (normalized.length < _usernameLookupMinLength) {
      return 'Username minimal $_usernameLookupMinLength karakter';
    }
    if (normalized.length > usernameMaxLength) {
      return 'Username maksimal $usernameMaxLength karakter';
    }
    if (!_usernameLookupRegex.hasMatch(normalized)) {
      return usernameFormatError;
    }
    return null;
  }

  // ─────────────────────────────────────────
  // Email atau Username (untuk add guardian / new chat)
  // ─────────────────────────────────────────
  static String? emailOrUsername(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Input tidak boleh kosong';
    }
    final clean = value.trim();
    // Jika mengandung @ bukan hanya di awal, validasi sebagai email
    if (clean.contains('@') &&
        !(clean.startsWith('@') && !clean.substring(1).contains('@'))) {
      return email(clean);
    }
    // Jika tidak ada @ (atau hanya prefiks @handle), validasi sebagai username
    return usernameLookup(clean);
  }

  // ─────────────────────────────────────────
  // PIN
  // ─────────────────────────────────────────
  static String? pin(String? value) {
    if (value == null || value.isEmpty) {
      return 'PIN tidak boleh kosong';
    }
    if (value.length != 6) {
      return 'PIN harus tepat 6 digit';
    }
    if (!RegExp(r'^\d{6}$').hasMatch(value)) {
      return 'PIN hanya boleh berisi angka';
    }
    return null;
  }

  // ─────────────────────────────────────────
  // UUID
  // ─────────────────────────────────────────
  static bool isValidUuid(String? value) {
    if (value == null || value.trim().isEmpty || value == 'undefined' || value == 'null') {
      return false;
    }
    final uuidRegex = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
    return uuidRegex.hasMatch(value.trim());
  }

  // ─────────────────────────────────────────
  // Required (generik)
  // ─────────────────────────────────────────
  static String? required(String? value, {String fieldName = 'Field ini'}) {
    if (value == null || value.trim().isEmpty) {
      return '$fieldName tidak boleh kosong';
    }
    return null;
  }
}
