import '../../data/repositories/auth_repository.dart';

/// Kontrak & layanan validasi kebijakan PIN serta verifikasi PIN terpisah dari UI.
///
/// D-15: Antarmuka [PinVerifierPort] dirancang sekali agar implementasi verifikasi,
/// lockout, deteksi kolisi, dan reset sesi dapat dipindahkan ke Rust (protokol v2)
/// tanpa mengubah perilaku yang terlihat oleh pengguna.
class PinPolicyValidator {
  PinPolicyValidator._();

  static const String genericRejectedMessage = 'PIN ini tidak dapat digunakan';
  static const int pinLength = 6;
  static const int maxFailedAttempts = 5;
  static const Duration lockoutDuration = Duration(minutes: 30);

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
  final int attempts;
  final DateTime? lockedUntil;

  const PinVerificationResult.accepted({
    this.attempts = 0,
    this.lockedUntil,
  })  : accepted = true,
        errorMessage = null,
        rejectionReason = null;

  const PinVerificationResult.rejected({
    required this.errorMessage,
    this.rejectionReason,
    this.attempts = 0,
    this.lockedUntil,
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

/// Implementasi Dart lokal untuk [PinVerifierPort].
/// Seluruh penolakan kebijakan (lemah, sama dengan lama, kolisi lintas sesi)
/// mengembalikan satu pesan generik [PinPolicyValidator.genericRejectedMessage]
/// dan masuk ke penghitung lockout bersama gagal buka kunci.
class LocalPinVerifierService implements PinVerifierPort {
  final AuthRepository _authRepository;

  LocalPinVerifierService(this._authRepository);

  Future<({int attempts, DateTime? lockedUntil})> _recordSharedRejection() async {
    final current = await _authRepository.getPinLockout();
    final prevAttempts = (current['attempts'] as int?) ?? 0;
    final newAttempts = prevAttempts + 1;
    DateTime? lockedUntil;
    if (newAttempts >= PinPolicyValidator.maxFailedAttempts) {
      final serverTime = await _authRepository.getServerTime();
      lockedUntil = serverTime.add(PinPolicyValidator.lockoutDuration);
    }
    await _authRepository.savePinLockout(newAttempts, lockedUntil);
    return (attempts: newAttempts, lockedUntil: lockedUntil);
  }

  @override
  Future<PinVerificationResult> validateNewPinForActiveSession({
    required String newPin,
    required bool isGuestSession,
  }) async {
    final lockout = await _authRepository.getPinLockout();
    final lockedUntil = lockout['lockedUntil'] as DateTime?;
    final currentAttempts = (lockout['attempts'] as int?) ?? 0;
    final nowUtc = DateTime.now().toUtc();
    if (lockedUntil != null && lockedUntil.toUtc().isAfter(nowUtc)) {
      final mins = lockedUntil.toUtc().difference(nowUtc).inMinutes.clamp(1, 30);
      return PinVerificationResult.rejected(
        errorMessage:
            'Terlalu banyak percobaan salah. Terkunci $mins menit.',
        rejectionReason: PinChangeRejectionReason.lockedOut,
        attempts: currentAttempts,
        lockedUntil: lockedUntil,
      );
    }

    if (PinPolicyValidator.isWeakPin(newPin)) {
      final recorded = await _recordSharedRejection();
      return PinVerificationResult.rejected(
        errorMessage: PinPolicyValidator.genericRejectedMessage,
        rejectionReason: PinChangeRejectionReason.weakPin,
        attempts: recorded.attempts,
        lockedUntil: recorded.lockedUntil,
      );
    }

    final sameAsOld = isGuestSession
        ? await _authRepository.validateDecoyPIN(newPin)
        : await _authRepository.validatePIN(newPin);
    if (sameAsOld) {
      final recorded = await _recordSharedRejection();
      return PinVerificationResult.rejected(
        errorMessage: PinPolicyValidator.genericRejectedMessage,
        rejectionReason: PinChangeRejectionReason.sameAsOldPin,
        attempts: recorded.attempts,
        lockedUntil: recorded.lockedUntil,
      );
    }

    final collidesOther = isGuestSession
        ? await _authRepository.validatePIN(newPin)
        : await _authRepository.validateDecoyPIN(newPin);
    if (collidesOther) {
      final recorded = await _recordSharedRejection();
      return PinVerificationResult.rejected(
        errorMessage: PinPolicyValidator.genericRejectedMessage,
        rejectionReason: PinChangeRejectionReason.collidesWithOtherSession,
        attempts: recorded.attempts,
        lockedUntil: recorded.lockedUntil,
      );
    }

    return const PinVerificationResult.accepted();
  }

  @override
  Future<bool> updateActiveSessionPin({
    required String newPin,
    required bool isGuestSession,
  }) async {
    final check = await validateNewPinForActiveSession(
      newPin: newPin,
      isGuestSession: isGuestSession,
    );
    if (!check.accepted) return false;

    if (isGuestSession) {
      await _authRepository.setDecoyPIN(newPin);
    } else {
      await _authRepository.setPIN(newPin);
    }
    await _authRepository.clearPinLockout();
    return true;
  }
}
