import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/utils/call_codec_policy.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';

RTCRtpCodecCapability _c(String mime, {String? fmtp}) =>
    RTCRtpCodecCapability(clockRate: 90000, mimeType: mime, sdpFmtpLine: fmtp);

List<String> _mimes(List<RTCRtpCodecCapability> l) =>
    l.map((e) => e.mimeType).toList();

void main() {
  audioCapTests();
  final caps = [
    _c('video/VP8'),
    _c('video/rtx'),
    _c('video/H264', fmtp: 'profile-level-id=42e01f'),
    _c('video/H264', fmtp: 'profile-level-id=640c1f'),
    _c('video/VP9'),
    _c('video/red'),
  ];

  group('Tahap 3a — CallVideoCodecPolicy', () {
    test('parse_nilai_dart_define_dan_default_auto', () {
      expect(
        CallVideoCodecPreference.parse('vp8_first'),
        CallVideoCodecPreference.vp8First,
      );
      expect(
        CallVideoCodecPreference.parse('H264-First'),
        CallVideoCodecPreference.h264First,
      );
      expect(CallVideoCodecPreference.parse(''), CallVideoCodecPreference.auto);
      expect(
        CallVideoCodecPreference.parse('av1_first'),
        CallVideoCodecPreference.auto,
      );
    });

    test('auto_tidak_mengubah_urutan', () {
      expect(
        CallVideoCodecPolicy.reorder(caps, CallVideoCodecPreference.auto),
        isNull,
      );
    });

    test('h264_first_menaikkan_semua_profil_h264_tanpa_membuang_codec', () {
      final r = CallVideoCodecPolicy.reorder(
        caps,
        CallVideoCodecPreference.h264First,
      )!;
      expect(_mimes(r), [
        'video/H264',
        'video/H264',
        'video/VP8',
        'video/rtx',
        'video/VP9',
        'video/red',
      ]);
      expect(r.length, caps.length);
      expect(r.first.sdpFmtpLine, 'profile-level-id=42e01f');
    });

    test('vp8_first_mempertahankan_urutan_relatif_sisanya', () {
      final r = CallVideoCodecPolicy.reorder(
        caps,
        CallVideoCodecPreference.vp8First,
      )!;
      expect(_mimes(r).first, 'video/VP8');
      expect(r.length, caps.length);
      expect(_mimes(r).sublist(1), [
        'video/rtx',
        'video/H264',
        'video/H264',
        'video/VP9',
        'video/red',
      ]);
    });

    test('codec_pilihan_tidak_tersedia_tidak_menggagalkan', () async {
      var setCalled = false;
      final outcome = await CallVideoCodecPolicy.apply(
        preference: CallVideoCodecPreference.h264First,
        getCapabilities: () async => [_c('video/VP8'), _c('video/VP9')],
        setCodecPreferences: (_) async => setCalled = true,
      );
      expect(outcome, CallCodecPreferenceOutcome.preferredUnavailable);
      expect(setCalled, isFalse);
    });

    test('matriks_apply_applied_notRequested_api_hilang_dan_gagal', () async {
      List<RTCRtpCodecCapability>? applied;
      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.vp8First,
          getCapabilities: () async => caps,
          setCodecPreferences: (c) async => applied = c,
        ),
        CallCodecPreferenceOutcome.applied,
      );
      expect(applied!.first.mimeType, 'video/VP8');

      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.auto,
          getCapabilities: () async => fail('tidak boleh dipanggil'),
          setCodecPreferences: (_) async => fail('tidak boleh dipanggil'),
        ),
        CallCodecPreferenceOutcome.notRequested,
      );

      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.vp8First,
          getCapabilities: () async => null,
          setCodecPreferences: (_) async {},
        ),
        CallCodecPreferenceOutcome.apiUnavailable,
      );
      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.vp8First,
          getCapabilities: () async => throw UnimplementedError(),
          setCodecPreferences: (_) async {},
        ),
        CallCodecPreferenceOutcome.apiUnavailable,
      );
      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.vp8First,
          getCapabilities: () async => throw Exception('native'),
          setCodecPreferences: (_) async {},
        ),
        CallCodecPreferenceOutcome.failed,
      );
      expect(
        await CallVideoCodecPolicy.apply(
          preference: CallVideoCodecPreference.vp8First,
          getCapabilities: () async => caps,
          setCodecPreferences: (_) async => throw Exception('native'),
        ),
        CallCodecPreferenceOutcome.failed,
      );
    });

    test('diagnostik_memuat_preferensi_codec_tanpa_data_sensitif', () {
      final collector = CallDiagnosticsCollector(
        clock: () => DateTime.utc(2026, 12, 25, 16, 0, 0),
      );
      expect(collector.toSanitizedReportText(), contains('codecPreference=-'));
      collector.setCodecPreference('vp8_first:applied');
      final report = collector.toSanitizedReportText();
      expect(report, contains('codecPreference=vp8_first:applied'));
      collector.reset();
      expect(collector.toSanitizedReportText(), contains('codecPreference=-'));
    });

    test(
      'guardrail_sumber_preferensi_hanya_untuk_video_dan_tanpa_edit_sdp',
      () {
        final src = File(
          'lib/data/services/webrtc_signaling_service.dart',
        ).readAsStringSync();
        expect(src, contains("if (track.kind == 'video')"));
        expect(src, contains('CALL_VIDEO_CODEC_PREFERENCE'));
        expect(src, contains("defaultValue: 'h264_first'"));
        expect(src.contains('sdp.replaceAll'), isFalse);
        expect(RegExp(r'\.getStats\(').allMatches(src).length, 1);
      },
    );
  });
}

void audioCapTests() {
  group('Tahap 3b — plafon audio Opus', () {
    test('audio_encoding_prioritas_tinggi_dengan_plafon_32kbps', () {
      final enc = RTCRtpEncoding(maxBitrate: 510000);
      WebRtcSignalingService.configureAudioEncoding(enc);
      expect(WebRtcSignalingService.audioMaxBitrateBps, 32000);
      expect(enc.maxBitrate, 32000);
      expect(enc.priority, RTCPriorityType.high);
      expect(enc.networkPriority, RTCPriorityType.high);
      // Serialisasi nyata ke native.
      expect(enc.toMap()['maxBitrate'], 32000);
    });

    test('plafon_audio_tidak_melebihi_tangga_video_dan_tanpa_edit_sdp', () {
      expect(WebRtcSignalingService.audioMaxBitrateBps, lessThan(80000));
      final src = File(
        'lib/data/services/webrtc_signaling_service.dart',
      ).readAsStringSync();
      expect(src, contains('configureAudioEncoding(enc)'));
      expect(src.contains('useinbandfec='), isFalse);
      expect(src.contains('usedtx='), isFalse);
    });
  });
}
