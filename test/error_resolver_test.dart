import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:mekaar_chat/core/utils/error_resolver.dart';
import 'package:mekaar_chat/core/widgets/mika_illustration.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('ErrorResolver Tests', () {
    test('Timeout errors return concise Indonesian message without ERR code', () {
      final msg1 = ErrorResolver.resolve(TimeoutException('Timed out'));
      expect(msg1, 'Koneksi terputus. Periksa jaringan, lalu coba lagi.');
      expect(msg1, isNot(contains('[ERR_')));

      final msg2 = ErrorResolver.resolve('RealtimeSubscribeException(status: timedOut, details: null)');
      expect(msg2, 'Koneksi terputus. Periksa jaringan, lalu coba lagi.');
      expect(msg2, isNot(contains('[ERR_')));
    });

    test('Network/Socket errors return concise Indonesian message without ERR code', () {
      final msg1 = ErrorResolver.resolve(const SocketException('Failed host lookup'));
      expect(msg1, 'Koneksi terputus. Periksa jaringan, lalu coba lagi.');
      expect(msg1, isNot(contains('[ERR_')));

      final msg2 = ErrorResolver.resolve('ClientException: XMLHttpRequest error');
      expect(msg2, 'Koneksi terputus. Periksa jaringan, lalu coba lagi.');
      expect(msg2, isNot(contains('[ERR_')));
    });

    test('Supabase Realtime channel errors return concise message without ERR code', () {
      final msg = ErrorResolver.resolve('Channel error occurred in realtime subscription');
      expect(msg, 'Koneksi terputus. Periksa jaringan, lalu coba lagi.');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('Postgrest (Database) errors return concise message without ERR code', () {
      final msg = ErrorResolver.resolve(
        const PostgrestException(message: 'relation does not exist', code: '42P01'),
      );
      expect(msg, 'Server bermasalah. Coba lagi nanti.');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('Auth errors return message without ERR code', () {
      final msg = ErrorResolver.resolve(
        const AuthException('Invalid login credentials'),
      );
      expect(msg, 'Invalid login credentials');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('E2EE Crypto errors return concise message without ERR code', () {
      final msg = ErrorResolver.resolve('Gagal dekripsi pesan E2EE');
      expect(msg, 'Kendala enkripsi obrolan. Coba lagi.');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('Generic fallback returns concise message without ERR code', () {
      final msg = ErrorResolver.resolve(Exception('Unexpected error'));
      expect(msg, 'Gagal memuat data. Coba lagi.');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('Null error returns concise message without ERR code', () {
      final msg = ErrorResolver.resolve(null);
      expect(msg, 'Terjadi kendala. Coba lagi.');
      expect(msg, isNot(contains('[ERR_')));
    });

    test('ErrorResolver.resolvePose maps errors to accurate MikaPose', () {
      // 1. Network / Timeout -> huft (24)
      expect(ErrorResolver.resolvePose(TimeoutException('Timed out')), equals(MikaPose.huft));
      expect(ErrorResolver.resolvePose(const SocketException('Failed')), equals(MikaPose.huft));

      // 2. Server / Postgrest -> shocked (6)
      expect(
        ErrorResolver.resolvePose(const PostgrestException(message: 'Internal Error', code: '500')),
        equals(MikaPose.shocked),
      );

      // 3. Auth -> awkward (21)
      expect(
        ErrorResolver.resolvePose(const AuthException('Invalid login credentials')),
        equals(MikaPose.awkward),
      );

      // 4. Permission / Call failed -> sad (10)
      expect(ErrorResolver.resolvePose('Permission denied for resource'), equals(MikaPose.sad));
      expect(ErrorResolver.resolvePose('Panggilan gagal terhubung'), equals(MikaPose.sad));

      // 5. Media too large -> pout (13)
      expect(ErrorResolver.resolvePose('File terlalu besar atau kegedean'), equals(MikaPose.pout));

      // 6. E2EE -> surprised (4)
      expect(ErrorResolver.resolvePose('Gagal dekripsi pesan E2EE'), equals(MikaPose.surprised));

      // 7. Retry berulang -> angry (5)
      expect(ErrorResolver.resolvePose('Gagal setelah retry berulang'), equals(MikaPose.angry));
    });

    test('ErrorResolver.resolveIcon returns clean semantic Solar icons', () {
      expect(ErrorResolver.resolveIcon(TimeoutException('Timed out')), equals(SolarIconsOutline.cloudCross));
      expect(ErrorResolver.resolveIcon(const SocketException('No route to host')), equals(SolarIconsOutline.cloudCross));
      expect(ErrorResolver.resolveIcon(const AuthException('Unauthorized')), equals(SolarIconsOutline.userCross));
      expect(ErrorResolver.resolveIcon(const PostgrestException(message: 'error')), equals(SolarIconsOutline.serverSquare));
      expect(ErrorResolver.resolveIcon('Gagal dekripsi pesan E2EE'), equals(SolarIconsOutline.shieldCross));
      expect(ErrorResolver.resolveIcon('Permission denied'), equals(SolarIconsOutline.lock));
      expect(ErrorResolver.resolveIcon(Exception('Unknown issue')), equals(SolarIconsOutline.dangerCircle));
    });

    test('ErrorResolver.resolveIllustration returns emptyOffline for network errors, null otherwise', () {
      expect(ErrorResolver.resolveIllustration(TimeoutException('Timed out')), equals(MikaIllustrationType.emptyOffline));
      expect(ErrorResolver.resolveIllustration(const SocketException('error')), equals(MikaIllustrationType.emptyOffline));
      expect(ErrorResolver.resolveIllustration(const AuthException('401')), isNull);
      expect(ErrorResolver.resolveIllustration(Exception('Other')), isNull);
    });
  });
}

