import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../constants/colors.dart';
import '../widgets/mika_illustration.dart';
import '../../data/repositories/chat_repository.dart';
import '../../data/repositories/chat_request_repository.dart';
import '../../data/services/protocol_v2_service.dart';

/// ErrorResolver — Resolusi pesan error teknis menjadi bahasa manusia yang ramah,
/// dengan tetap menyertakan kode alias error ringkas (misal: `[ERR_TIMEOUT]`)
/// untuk mempermudah developer melakukan penelusuran masalah (debugging).
class ErrorResolver {
  /// Memeriksa apakah error disebabkan oleh koneksi jaringan/offline
  static bool isNetworkError(dynamic error) {
    if (error == null) return false;
    final errStr = error.toString().toLowerCase();
    return error is SocketException ||
        error is TimeoutException ||
        errStr.contains('timedout') ||
        errStr.contains('timeout') ||
        errStr.contains('socketexception') ||
        errStr.contains('failed host lookup') ||
        errStr.contains('network is unreachable') ||
        errStr.contains('connection refused') ||
        errStr.contains('connection reset') ||
        errStr.contains('clientexception') ||
        errStr.contains('realtimesubscribeexception') ||
        errStr.contains('network');
  }

  /// Memeriksa apakah error berasal khusus dari channel Realtime / WebSocket
  /// (di mana koneksi internet & HTTP REST mungkin tetap normal).
  static bool isRealtimeError(dynamic error) {
    if (error == null) return false;
    final errStr = error.toString().toLowerCase();
    return errStr.contains('realtimesubscribeexception') ||
        errStr.contains('channel error') ||
        errStr.contains('realtime');
  }

  /// Mengubah objek error teknis menjadi pesan yang mudah dipahami pengguna awam.
  ///
  /// Contoh:
  /// - `RealtimeSubscribeException(timedOut)` -> "Koneksi internet lambat atau terputus. Mohon periksa jaringan Anda lalu coba lagi. [ERR_TIMEOUT]"
  /// - `SocketException` -> "Tidak dapat terhubung ke internet. Pastikan perangkat Anda terhubung ke jaringan. [ERR_NETWORK]"
  /// - `PostgrestException` -> "Gagal memproses data di server. Silakan coba beberapa saat lagi. [ERR_SERVER_DATA]"
  static String resolve(
    dynamic error, {
    String defaultAction = 'Coba lagi.',
  }) {
    if (error == null) {
      debugPrint('[ErrorResolver] code=ERR_UNKNOWN err=null');
      return 'Terjadi kendala. $defaultAction';
    }

    final errStr = error.toString().toLowerCase();

    // 0. Penolakan spesifik operasi sensitif (hapus akun / legal hold / SOS)
    if (errStr.contains('legal_hold_blocked')) {
      return 'Penghapusan diblokir penahanan hukum.';
    }
    if (errStr.contains('invalid_password')) {
      return 'Kata sandi tidak sesuai.';
    }
    if (errStr.contains('account_suspended')) {
      return 'Akun ditangguhkan tidak bisa dihapus. Hubungi dukungan.';
    }
    if (errStr.contains('active_sos_blocked')) {
      return 'Akhiri SOS aktif sebelum menghapus akun.';
    }
    if (errStr.contains('sudah mengirim permintaan chat sebelumnya')) {
      return 'Permintaan chat sudah dikirim. Tunggu persetujuan.';
    }
    if (error is AlreadyContactException ||
        errStr.contains('sudah menjadi kontak')) {
      return 'Sudah menjadi kontak';
    }
    if (errStr.contains('tanpa persetujuan penerima')) {
      return 'Penerima harus menyetujui undangan dulu.';
    }
    if (error is GroupSenderKeyDistributionException) {
      return error.toUserMessage();
    }
    if (error is ProtocolV2DowngradeBlockedException) {
      switch (error.reason) {
        case ProtocolV2SendBlockReason.flagDisabled:
          return 'Ruang ini memakai Protokol v2 yang belum aktif di build ini.';
        case ProtocolV2SendBlockReason.groupV2Unsupported:
          return 'Grup ini berstatus Protokol v2 yang belum didukung. Pengiriman ditahan.';
        case ProtocolV2SendBlockReason.bootstrapFailed:
        case ProtocolV2SendBlockReason.engineNotReady:
          return 'Enkripsi Protokol v2 belum siap. Coba lagi.';
        case ProtocolV2SendBlockReason.timeout:
          return 'Inisialisasi Protokol v2 melebihi batas waktu. Coba lagi.';
        case ProtocolV2SendBlockReason.peerNotFound:
          return 'Identitas penerima belum ditemukan. Coba lagi.';
        case ProtocolV2SendBlockReason.encryptFailed:
          return 'Gagal mengenkripsi pesan Protokol v2. Coba lagi.';
      }
    }
    if (error is ProtocolV2PendingApprovalException ||
        ProtocolV2Service.isPendingApprovalBundleError(error)) {
      return 'Menunggu persetujuan penerima.';
    }

    // 1. Timeout / Realtime subscribe timeout
    if (errStr.contains('timedout') ||
        errStr.contains('timeout') ||
        error is TimeoutException) {
      debugPrint('[ErrorResolver] code=ERR_TIMEOUT err=$error');
      return 'Koneksi terputus. Periksa jaringan, lalu coba lagi.';
    }

    // 2. Network / Socket / Host lookup failure
    if (error is SocketException ||
        errStr.contains('socketexception') ||
        errStr.contains('failed host lookup') ||
        errStr.contains('network is unreachable') ||
        errStr.contains('connection refused') ||
        errStr.contains('connection reset') ||
        errStr.contains('clientexception')) {
      debugPrint('[ErrorResolver] code=ERR_NETWORK err=$error');
      return 'Koneksi terputus. Periksa jaringan, lalu coba lagi.';
    }

    // 3. Supabase Realtime errors
    if (errStr.contains('realtimesubscribeexception') ||
        errStr.contains('channel error') ||
        errStr.contains('realtime')) {
      debugPrint('[ErrorResolver] code=ERR_REALTIME err=$error');
      return 'Koneksi terputus. Periksa jaringan, lalu coba lagi.';
    }

    // 4. Supabase Postgrest (Database) errors
    if (error is PostgrestException || errStr.contains('postgrestexception')) {
      debugPrint('[ErrorResolver] code=ERR_SERVER_DATA err=$error');
      return 'Server bermasalah. Coba lagi nanti.';
    }

    // 5. Supabase Auth errors
    if (error is AuthException || errStr.contains('authexception')) {
      debugPrint('[ErrorResolver] code=ERR_AUTH err=$error');
      final msg = (error is AuthException) ? error.message : '';
      if (msg.isNotEmpty && !msg.toLowerCase().contains('exception')) {
        return msg;
      }
      return 'Sesi berakhir. Masuk kembali.';
    }

    // 6. E2EE Crypto errors
    if (errStr.contains('e2ee') ||
        errStr.contains('crypto') ||
        errStr.contains('dekripsi') ||
        errStr.contains('enkripsi')) {
      debugPrint('[ErrorResolver] code=ERR_SECURITY_E2EE err=$error');
      return 'Kendala enkripsi obrolan. Coba lagi.';
    }

    // 7. Fallback untuk error lain tanpa menampilkan stack trace mentah
    debugPrint('[ErrorResolver] code=ERR_LOAD_FAILED err=$error');
    return 'Gagal memuat data. Coba lagi.';
  }

  /// Memetakan error ke MikaPose secara presisi per konteks sesuai standar MEKAAR:
  /// - Network / Timeout / Generic -> huft (24) "lelah, coba lagi"
  /// - Server / Database -> shocked (6) "wah, server bermasalah"
  /// - Auth -> awkward (21) "sesi bermasalah, canggung"
  /// - Permission Denied / Call failed -> sad (10) "sedih, tidak boleh akses / panggilan gagal"
  /// - Media / File kegedean -> pout (13) "ngambek, file kegedean"
  /// - E2EE / Security -> surprised (4) "kaget, keamanan bermasalah"
  /// - Retry berulang -> angry (5) "kesal, terus gagal"
  static MikaPose resolvePose(dynamic error) {
    if (error == null) return MikaPose.huft;
    if (error is ProtocolV2PendingApprovalException ||
        ProtocolV2Service.isPendingApprovalBundleError(error)) {
      return MikaPose.ask;
    }
    final errStr = error.toString().toLowerCase();

    if (errStr.contains('permission') ||
        errStr.contains('izin') ||
        errStr.contains('denied') ||
        errStr.contains('403') ||
        errStr.contains('forbidden') ||
        errStr.contains('call failed') ||
        errStr.contains('panggilan gagal')) {
      return MikaPose.sad; // 10
    }
    if (errStr.contains('authexception') ||
        errStr.contains('unauthorized') ||
        errStr.contains('401') ||
        errStr.contains('sesi bermasalah') ||
        errStr.contains('auth')) {
      return MikaPose.awkward; // 21
    }
    if (error is PostgrestException ||
        errStr.contains('postgrestexception') ||
        errStr.contains('500') ||
        errStr.contains('502') ||
        errStr.contains('503') ||
        errStr.contains('server bermasalah')) {
      return MikaPose.shocked; // 6
    }
    if (errStr.contains('e2ee') ||
        errStr.contains('crypto') ||
        errStr.contains('dekripsi') ||
        errStr.contains('enkripsi')) {
      return MikaPose.surprised; // 4
    }
    if (errStr.contains('too large') ||
        errStr.contains('terlalu besar') ||
        errStr.contains('kegedean') ||
        errStr.contains('413')) {
      return MikaPose.pout; // 13
    }
    if (errStr.contains('retry') ||
        errStr.contains('berulang') ||
        errStr.contains('kesal')) {
      return MikaPose.angry; // 5
    }

    return MikaPose.huft; // 24 (Default network/timeout/general error)
  }

  /// Menentukan ikon Solar terpusat berdasarkan jenis error teknis
  static IconData resolveIcon(dynamic error) {
    if (error == null) return SolarIconsOutline.dangerCircle;
    final errStr = error.toString().toLowerCase();

    if (isNetworkError(error)) {
      return SolarIconsOutline.cloudCross;
    }
    if (errStr.contains('permission') ||
        errStr.contains('izin') ||
        errStr.contains('denied') ||
        errStr.contains('403') ||
        errStr.contains('forbidden')) {
      return SolarIconsOutline.lock;
    }
    if (errStr.contains('authexception') ||
        errStr.contains('unauthorized') ||
        errStr.contains('401') ||
        errStr.contains('sesi') ||
        errStr.contains('auth')) {
      return SolarIconsOutline.userCross;
    }
    if (error is PostgrestException ||
        errStr.contains('postgrestexception') ||
        errStr.contains('500') ||
        errStr.contains('502') ||
        errStr.contains('503') ||
        errStr.contains('database') ||
        errStr.contains('server')) {
      return SolarIconsOutline.serverSquare;
    }
    if (errStr.contains('e2ee') ||
        errStr.contains('crypto') ||
        errStr.contains('dekripsi') ||
        errStr.contains('enkripsi')) {
      return SolarIconsOutline.shieldCross;
    }

    return SolarIconsOutline.dangerCircle;
  }

  /// Menentukan warna semantik untuk ikon error (sosCoral / warnAmber)
  static Color resolveIconColor(dynamic error, BuildContext context) {
    if (error == null) return MekaarColors.sosCoral;
    final errStr = error.toString().toLowerCase();

    if (isNetworkError(error)) {
      return MekaarColors.warnAmber;
    }
    if (errStr.contains('auth') ||
        errStr.contains('sesi') ||
        errStr.contains('401') ||
        errStr.contains('unauthorized')) {
      return MekaarColors.warnAmber;
    }

    return MekaarColors.sosCoral;
  }

  /// Mengembalikan ilustrasi WebP khusus jika cocok (misal: offline jaringan),
  /// atau null jika lebih tepat menggunakan badge icon Solar.
  static MikaIllustrationType? resolveIllustration(dynamic error) {
    if (isNetworkError(error)) {
      return MikaIllustrationType.emptyOffline;
    }
    return null;
  }
}

