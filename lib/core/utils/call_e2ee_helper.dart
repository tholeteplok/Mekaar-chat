import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';

/// Pihak pada perhitungan SAS panggilan terotentikasi v2 (`mekaar-v2-call-sas-v2`).
class CallSasParty {
  final String userId;
  final List<int> x25519;
  final List<int> ed25519;
  final List<String> fingerprintsHex64;

  const CallSasParty({
    required this.userId,
    required this.x25519,
    required this.ed25519,
    required this.fingerprintsHex64,
  });
}

/// Helper untuk menghasilkan sidik jari E2EE (End-to-End Encryption) visual
/// berbasis **8 emoji** dari daftar 128 simbol (56 bit, tanpa bias modulo via `& 0x7f`)
/// serta ekstraksi fingerprint DTLS kanonis dan validasi Base64 strict.
class CallE2eeHelper {
  CallE2eeHelper._();

  static const int maxSdpUtf8Bytes = 256 * 1024;
  static const int maxCanonicalFingerprints = 16;
  static const String sasV2Domain = 'mekaar-v2-call-sas-v2';
  static const String sasLegacyDomain = 'mekaar-v2-call-sas-legacy-v1';

  /// 128 emoji universal terpilih yang mudah dibedakan dan didukung luas di seluruh OS.
  static const List<String> emojiList = [
    // Buah & Makanan (16)
    '🍎', '🍌', '🍇', '🍓', '🍒', '🍍', '🍑', '🍉',
    '🍋', '🥑', '🥕', '🌽', '🍕', '🍔', '🍩', '🍦',
    // Hewan (16)
    '🐶', '🐱', '🐭', '🦊', '🐻', '🐼', '🦁', '🐯',
    '🐨', '🐵', '🐸', '🐙', '🦋', '🐝', '🐬', '🦉',
    // Alam & Cuaca (16)
    '☀️', '🌙', '⭐', '⚡', '🌈', '❄️', '🔥', '🌊',
    '🌸', '🍀', '🌲', '🌴', '🍁', '🍄', '🌍', '🪐',
    // Transportasi & Teknologi (16)
    '🚀', '🚗', '✈️', '🚲', '⛵', '🛸', '🔑', '🔔',
    '💎', '💡', '⏰', '🛡️', '🧭', '🎯', '🎨', '🎸',
    // Permainan & Rekreasi (16)
    '⚽', '🏀', '🎾', '🎲', '🏆', '🥇', '🎪', '🎭',
    '🧩', '🪁', '🏹', '🛹', '🛷', '🎳', '🥊', '🥋',
    // Simbol & Ikon Unik (16)
    '❤️', '💙', '💚', '💛', '💜', '🧡', '🤍', '💖',
    '🌟', '✨', '⚓', '🪄', '🪶', '🪔', '🧿', '👑',
    // Objek Sehari-hari (16)
    '☕', '🍰', '🍪', '🍫', '🍿', '🧁', '🎁', '🎈',
    '📷', '🔭', '🎧', '📻', '🔋', '🕯️', '📦', '🏷️',
    // Bunga & Tanaman Tambahan (16)
    '🌻', '🌺', '🌷', '💐', '🌾', '🌿', '🌱', '🌵',
    '🪴', '🎋', '🎍', '🍂', '🍃', '🪻', '🪷', '🪸',
  ];

  static final RegExp _anyFingerprintLineRegex = RegExp(
    r'^a=fingerprint:.*$',
    multiLine: true,
    caseSensitive: false,
  );

  static final RegExp _fingerprintPartsRegex = RegExp(
    r'^a=fingerprint:\s*(\S+)\s+(\S+)(.*)$',
    caseSensitive: false,
  );

  static final RegExp _sha256ColonHex32Regex = RegExp(
    r'^[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){31}$',
  );

  static final RegExp _hex64LowerRegex = RegExp(r'^[0-9a-f]{64}$');

  static final RegExp _canonicalBase64Regex = RegExp(
    r'^[A-Za-z0-9+/]*={0,2}$',
  );

  /// Decode Base64 standar kanonis dengan padding wajib, tanpa whitespace,
  /// tanpa alfabet URL-safe (`-`/`_`), dan dengan panjang byte eksak.
  static List<int>? decodeCanonicalBase64(
    String input, {
    required int expectedLength,
  }) {
    if (input.isEmpty || (input.length % 4) != 0) return null;
    if (!_canonicalBase64Regex.hasMatch(input)) return null;
    try {
      final decoded = base64Decode(input);
      if (decoded.length != expectedLength) return null;
      if (base64Encode(decoded) != input) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  /// Mengubah hex 64 karakter huruf kecil menjadi 32 byte mentah.
  static List<int>? hex64ToBytes(String hex64) {
    if (!_hex64LowerRegex.hasMatch(hex64)) return null;
    final out = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      out[i] = int.parse(hex64.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// Menghitung SHA-256 atas byte UTF-8 persis [exactSdp] tanpa normalisasi newline/spasi.
  static List<int> computeSdpSha256Bytes(String exactSdp) =>
      sha256.convert(utf8.encode(exactSdp)).bytes;

  /// Mengekstrak himpunan unik & terurut naik seluruh fingerprint `a=fingerprint:sha-256`
  /// kanonis dari SDP. Menolak:
  /// - SDP kosong atau > 256 KiB UTF-8 byte;
  /// - baris `a=fingerprint:` dengan algoritme selain `sha-256`;
  /// - panjang bukan 32 byte atau pasangan hex rusak;
  /// - trailing token tak dikenal di baris fingerprint;
  /// - himpunan kosong atau > 16 fingerprint unik.
  ///
  /// Mengembalikan daftar string 64 hex huruf kecil tanpa titik dua, atau `null`.
  static List<String>? extractCanonicalSha256FingerprintsFromSdp(String? sdp) {
    if (sdp == null || sdp.isEmpty) return null;
    if (utf8.encode(sdp).length > maxSdpUtf8Bytes) return null;

    final matches = _anyFingerprintLineRegex.allMatches(sdp).toList();
    if (matches.isEmpty) return null;

    final uniqueHex64 = <String>{};
    for (final lineMatch in matches) {
      final line = (lineMatch.group(0) ?? '').replaceAll('\r', '').trim();
      final m = _fingerprintPartsRegex.firstMatch(line);
      if (m == null) return null;
      final alg = m.group(1)?.toLowerCase() ?? '';
      final rawValue = m.group(2) ?? '';
      final trailing = m.group(3)?.trim() ?? '';
      if (alg != 'sha-256') return null;
      if (trailing.isNotEmpty) return null;
      if (!_sha256ColonHex32Regex.hasMatch(rawValue)) return null;
      final normalized = rawValue.replaceAll(':', '').toLowerCase();
      uniqueHex64.add(normalized);
      if (uniqueHex64.length > maxCanonicalFingerprints) return null;
    }

    if (uniqueHex64.isEmpty) return null;
    final sorted = uniqueHex64.toList(growable: false)..sort();
    return sorted;
  }

  /// Mengekstrak sidik jari sertifikat DTLS pertama dalam format `sha-256:<HEX>`
  /// untuk keperluan tampilan/legacy saja (TIDAK dipakai untuk otentikasi v2).
  static String? extractDtlsFingerprintFromSdp(String? sdp) {
    final fps = extractCanonicalSha256FingerprintsFromSdp(sdp);
    if (fps == null || fps.isEmpty) return null;
    final first = fps.first.toUpperCase();
    final colonHex = StringBuffer();
    for (int i = 0; i < first.length; i += 2) {
      if (i > 0) colonHex.write(':');
      colonHex.write(first.substring(i, i + 2));
    }
    return 'sha-256:${colonHex.toString()}';
  }

  /// Menggabungkan fingerprint DTLS lokal & remote secara simetris (urut leksikografis).
  /// Mengembalikan `null` jika salah satu pihak belum menyelesaikan negosiasi SDP.
  static String? combineDtlsFingerprints(
    String? localFingerprint,
    String? remoteFingerprint,
  ) {
    final localTrimmed = localFingerprint?.trim();
    final remoteTrimmed = remoteFingerprint?.trim();
    if (localTrimmed == null ||
        localTrimmed.isEmpty ||
        remoteTrimmed == null ||
        remoteTrimmed.isEmpty) {
      return null;
    }
    final sorted = [localTrimmed, remoteTrimmed]..sort();
    return '${sorted[0]}|${sorted[1]}';
  }

  static void _pushU32Be(BytesBuilder out, int value) {
    final bd = ByteData(4)..setUint32(0, value, Endian.big);
    out.add(bd.buffer.asUint8List());
  }

  static void _pushLenPrefixed(BytesBuilder out, List<int> bytes) {
    _pushU32Be(out, bytes.length);
    out.add(bytes);
  }

  static List<int>? _encodeSortedFingerprintsBlob(List<String> fpsHex64) {
    if (fpsHex64.isEmpty || fpsHex64.length > maxCanonicalFingerprints) {
      return null;
    }
    final unique = fpsHex64.map((e) => e.toLowerCase()).toSet().toList()..sort();
    final blob = BytesBuilder(copy: false);
    final countBd = ByteData(2)..setUint16(0, unique.length, Endian.big);
    blob.add(countBd.buffer.asUint8List());
    for (final hex in unique) {
      final raw = hex64ToBytes(hex);
      if (raw == null) return null;
      blob.add(raw);
    }
    return blob.toBytes();
  }

  static List<String> _digestTo8Emojis(List<int> digestBytes) {
    return List<String>.generate(
      8,
      (i) => emojiList[digestBytes[i] & 0x7f],
      growable: false,
    );
  }

  /// Menghitung **8 emoji** SAS terotentikasi v2 (`mekaar-v2-call-sas-v2`).
  /// Mengikat: versi 2, call ID, serta `(userId, x25519, ed25519, fingerprints[])`
  /// kedua pihak dalam urutan `userId` naik.
  static List<String>? computeAuthenticatedCallSasEmojis({
    required String callId,
    required CallSasParty partyA,
    required CallSasParty partyB,
  }) {
    final cleanCallId = callId.trim();
    if (cleanCallId.isEmpty) return null;
    final parties = [partyA, partyB]
      ..sort((a, b) => a.userId.compareTo(b.userId));

    final out = BytesBuilder(copy: false);
    out.add(ascii.encode(sasV2Domain));
    _pushLenPrefixed(out, const <int>[2]);
    _pushLenPrefixed(out, utf8.encode(cleanCallId));
    for (final p in parties) {
      final uid = p.userId.trim();
      if (uid.isEmpty || p.x25519.length != 32 || p.ed25519.length != 32) {
        return null;
      }
      final fpBlob = _encodeSortedFingerprintsBlob(p.fingerprintsHex64);
      if (fpBlob == null) return null;
      _pushLenPrefixed(out, utf8.encode(uid));
      _pushLenPrefixed(out, p.x25519);
      _pushLenPrefixed(out, p.ed25519);
      _pushLenPrefixed(out, fpBlob);
    }
    final digest = sha256.convert(out.toBytes());
    return _digestTo8Emojis(digest.bytes);
  }

  /// Menghitung **8 emoji** SAS legacy (`mekaar-v2-call-sas-legacy-v1`).
  /// Tidak mengikat identitas; hanya membandingkan `callId`, `userId` terurut,
  /// dan himpunan fingerprint DTLS kedua pihak.
  static List<String> computeLegacyCallSasEmojis({
    required String callId,
    required String userId1,
    required List<String> fingerprints1Hex64,
    required String userId2,
    required List<String> fingerprints2Hex64,
  }) {
    final parties = [
      (uid: userId1.trim(), fps: fingerprints1Hex64),
      (uid: userId2.trim(), fps: fingerprints2Hex64),
    ]..sort((a, b) => a.uid.compareTo(b.uid));

    final out = BytesBuilder(copy: false);
    out.add(ascii.encode(sasLegacyDomain));
    _pushLenPrefixed(out, utf8.encode(callId.trim()));
    for (final p in parties) {
      _pushLenPrefixed(out, utf8.encode(p.uid));
      final fpBlob = _encodeSortedFingerprintsBlob(p.fps);
      if (fpBlob != null) {
        _pushLenPrefixed(out, fpBlob);
      } else {
        _pushLenPrefixed(out, utf8.encode(p.fps.join('|')));
      }
    }
    final digest = sha256.convert(out.toBytes());
    return _digestTo8Emojis(digest.bytes);
  }

  /// Helper legacy kompatibel yang kini selalu menghasilkan **8 emoji**
  /// menggunakan domain `mekaar-v2-call-sas-legacy-v1` (tanpa bias modulo).
  static List<String> getCallEmojis({
    required String callId,
    required String userId1,
    required String userId2,
    String? sdpFingerprint,
  }) {
    final sortedUsers = [userId1.trim(), userId2.trim()]..sort();
    final out = BytesBuilder(copy: false);
    out.add(ascii.encode(sasLegacyDomain));
    _pushLenPrefixed(out, utf8.encode(callId.trim()));
    _pushLenPrefixed(out, utf8.encode(sortedUsers[0]));
    _pushLenPrefixed(out, utf8.encode(sortedUsers[1]));
    if (sdpFingerprint != null && sdpFingerprint.trim().isNotEmpty) {
      _pushLenPrefixed(out, utf8.encode(sdpFingerprint.trim()));
    }
    final digest = sha256.convert(out.toBytes());
    return _digestTo8Emojis(digest.bytes);
  }
}
