import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Preferensi urutan codec video untuk uji A/B (Tahap 3a).
///
/// Default [auto] tidak mengubah apa pun: urutan codec diserahkan ke libwebrtc.
enum CallVideoCodecPreference {
  auto('auto', null),
  vp8First('vp8_first', 'video/vp8'),
  h264First('h264_first', 'video/h264');

  final String wireName;
  final String? preferredMimeType;

  const CallVideoCodecPreference(this.wireName, this.preferredMimeType);

  /// Memetakan nilai `--dart-define` ke enum. Nilai tak dikenal -> [auto].
  static CallVideoCodecPreference parse(String raw) {
    final normalized = raw.trim().toLowerCase().replaceAll('-', '_');
    for (final value in CallVideoCodecPreference.values) {
      if (value.wireName == normalized) return value;
    }
    return CallVideoCodecPreference.auto;
  }
}

/// Hasil penerapan preferensi codec (bertipe, tanpa pencocokan string pesan).
enum CallCodecPreferenceOutcome {
  /// Preferensi `auto`: tidak ada perubahan.
  notRequested('not_requested'),

  /// Urutan codec berhasil diterapkan.
  applied('applied'),

  /// Codec pilihan tidak ada di kapabilitas perangkat; urutan bawaan dipakai.
  preferredUnavailable('preferred_unavailable'),

  /// API kapabilitas/preferensi tidak tersedia di platform ini.
  apiUnavailable('api_unavailable'),

  /// API ada tetapi gagal; panggilan tetap berjalan dengan urutan bawaan.
  failed('failed');

  final String wireName;
  const CallCodecPreferenceOutcome(this.wireName);
}

class CallVideoCodecPolicy {
  const CallVideoCodecPolicy._();

  /// Menyusun ulang [codecs]: codec yang cocok dengan [preference] naik ke
  /// depan (urutan relatif dipertahankan), sisanya mengikuti urutan asli.
  /// Tidak pernah membuang codec, sehingga negosiasi tidak bisa gagal karena
  /// lawan bicara tidak mempunyai codec pilihan. Mengembalikan `null` bila
  /// tidak ada perubahan yang perlu dilakukan.
  static List<RTCRtpCodecCapability>? reorder(
    List<RTCRtpCodecCapability> codecs,
    CallVideoCodecPreference preference,
  ) {
    final preferred = preference.preferredMimeType;
    if (preferred == null) return null;
    final head = <RTCRtpCodecCapability>[];
    final tail = <RTCRtpCodecCapability>[];
    for (final codec in codecs) {
      if (codec.mimeType.toLowerCase() == preferred) {
        head.add(codec);
      } else {
        tail.add(codec);
      }
    }
    if (head.isEmpty) return null;
    return [...head, ...tail];
  }

  /// Menerapkan preferensi lewat fungsi yang disuntikkan (mudah diuji).
  /// Tidak pernah melempar: kegagalan dikembalikan sebagai outcome.
  static Future<CallCodecPreferenceOutcome> apply({
    required CallVideoCodecPreference preference,
    required Future<List<RTCRtpCodecCapability>?> Function() getCapabilities,
    required Future<void> Function(List<RTCRtpCodecCapability>)
    setCodecPreferences,
  }) async {
    if (preference == CallVideoCodecPreference.auto) {
      return CallCodecPreferenceOutcome.notRequested;
    }
    final List<RTCRtpCodecCapability>? codecs;
    try {
      codecs = await getCapabilities();
    } on UnimplementedError {
      return CallCodecPreferenceOutcome.apiUnavailable;
    } catch (_) {
      return CallCodecPreferenceOutcome.failed;
    }
    if (codecs == null || codecs.isEmpty) {
      return CallCodecPreferenceOutcome.apiUnavailable;
    }
    final reordered = reorder(codecs, preference);
    if (reordered == null) {
      return CallCodecPreferenceOutcome.preferredUnavailable;
    }
    try {
      await setCodecPreferences(reordered);
    } on UnimplementedError {
      return CallCodecPreferenceOutcome.apiUnavailable;
    } catch (_) {
      return CallCodecPreferenceOutcome.failed;
    }
    return CallCodecPreferenceOutcome.applied;
  }
}
