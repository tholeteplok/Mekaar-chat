/// Status tri-state keberadaan kunci identitas E2EE lokal di secure storage.
/// Membedakan secara tegas antara kunci yang **benar-benar tidak ada**
/// (`provenAbsent`) dari kegagalan baca / data korup (`error`) agar
/// onboarding/rotasi tidak pernah menimpa atau menghapus riwayat akibat error
/// penyimpanan sementara.
enum LocalIdentityStorageState {
  present,
  provenAbsent,
  error,
}

/// Dilempar saat operasi E2EE gagal sementara (jaringan, server, penyimpanan,
/// dsb.) — pemanggil WAJIB bersifat fail-closed (tidak mengirim plaintext atau
/// menganggap kunci tidak ada).
class E2eeUnavailableException implements Exception {
  final String message;
  final Object? cause;
  E2eeUnavailableException(this.message, [this.cause]);

  @override
  String toString() => 'E2eeUnavailableException: $message'
      '${cause != null ? ' (cause: $cause)' : ''}';
}

/// Dilempar saat pembacaan atau penulisan identitas E2EE lokal dari/ke secure
/// storage gagal (Keystore exception atau data korup). Bersifat fail-closed
/// sementara dan DILARANG memicu pembuatan identitas baru atau rotasi.
class E2eeStorageReadException extends E2eeUnavailableException {
  E2eeStorageReadException(super.message, [super.cause]);

  @override
  String toString() => 'E2eeStorageReadException: $message'
      '${cause != null ? ' (cause: $cause)' : ''}';
}
