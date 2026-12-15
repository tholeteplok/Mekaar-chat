/// Kontrak & layanan validasi kebijakan PIN serta verifikasi PIN terpisah dari UI.
///
/// D-15: Antarmuka [PinVerifierPort] dirancang sekali agar implementasi verifikasi,
/// lockout, deteksi kolisi, dan reset sesi dapat dipindahkan ke Rust (protokol v2)
/// tanpa mengubah perilaku yang terlihat oleh pengguna.
class PinPolicyValidator {
  PinPolicyValidator._();

  static const String genericRejectedMessage = 'PIN ini tidak dapat digunakan';
  static const int pinLength = 6;

  /// Mengembalikan `true` jika [pin] tergolong lemah dan harus ditolak:
  /// - bukan 6 digit angka
  /// - semua digit sama (`111111`)
  /// - urutan naik/turun (`123456`, `654321`, dll.)
  /// - pola berulang (`121212`, `123123`, `112233`, `111222`)
  static bool isWeakPin(String pin) {
    if (pin.length != pinLength || !RegExp(r'^\d{6}$').hasMatch(pin)) {
      return true;
    }

    // 1. Semua digit sama (AAAAAA)
    if (pin.split('').every((c) => c == pin[0])) {
      return true;
    }

    // 2. Urutan naik atau turun berurutan (123456, 654321, 012345, dll.)
    final digits = pin.codeUnits.map((c) => c - 48).toList(growable: false);
    var isAscending = true;
    var isDescending = true;
    for (var i = 0; i < digits.length - 1; i++) {
      final diff = digits[i + 1] - digits[i];
      if (diff != 1) isAscending = false;
      if (diff != -1) isDescending = false;
    }
    if (isAscending || isDescending) {
      return true;
    }

    // 3. Pola berulang:
    //    - ABABAB (period 2)
    //    - ABCABC (period 3)
    //    - AABBCC (pasangan berurutan)
    //    - AAABBB (dua blok tiga digit)
    final isAbabab =
        pin[0] == pin[2] && pin[2] == pin[4] && pin[1] == pin[3] && pin[3] == pin[5];
    final isAbcabc = pin.substring(0, 3) == pin.substring(3, 6);
    final isAabbcc =
        pin[0] == pin[1] && pin[2] == pin[3] && pin[4] == pin[5];
    final isAaabbb =
        pin[0] == pin[1] && pin[1] == pin[2] && pin[3] == pin[4] && pin[4] == pin[5];

    if (isAbabab || isAbcabc || isAabbcc || isAaabbb) {
      return true;
    }

    return false;
  }

  /// Memvalidasi PIN baru untuk registrasi awal (Master & Guest).
  /// Mengembalikan `null` jika valid, atau [genericRejectedMessage] jika ditolak.
  static String? validateForRegistration(
    String pin, {
    String? otherSessionPin,
  }) {
    if (isWeakPin(pin)) {
      return genericRejectedMessage;
    }
    if (otherSessionPin != null && pin == otherSessionPin) {
      return genericRejectedMessage;
    }
    return null;
  }
}

enum PinChangeRejectionReason {
  weakPin,
  sameAsOldPin,
  collidesWithOtherSession,
  lockedOut,
  invalidCurrentState,
}

class PinVerificationResult {
  final bool accepted;
  final String? errorMessage;
  final PinChangeRejectionReason? rejectionReason;

  const PinVerificationResult.accepted()
      : accepted = true,
        errorMessage = null,
        rejectionReason = null;

  const PinVerificationResult.rejected({
    required this.errorMessage,
    this.rejectionReason,
  }) : accepted = false;
}

/// Kontrak port verifikasi & kebijakan PIN (Rust-ready interface untuk D-15).
abstract class PinVerifierPort {
  Future<PinVerificationResult> validateNewPinForActiveSession({
    required String newPin,
    required bool isGuestSession,
  });

  Future<bool> updateActiveSessionPin({
    required String newPin,
    required bool isGuestSession,
  });
}
