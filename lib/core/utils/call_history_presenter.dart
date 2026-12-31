import 'package:flutter/material.dart';

import '../../data/models/call_model.dart';
import '../constants/colors.dart';
import '../constants/icons.dart';

/// Arah / status akhir riwayat panggilan dari sudut pandang pengguna aktif.
enum CallHistoryDirection {
  incoming,
  outgoing,
  missed,
  declined,
}

/// Representasi terpusat (SSOT) untuk label, ikon Solar, dan warna semantik
/// riwayat panggilan di kartu bubble chat, daftar/pencarian riwayat, dan notifikasi.
class CallHistoryPresentation {
  final CallHistoryDirection direction;
  final String typeLabel;
  final String directionLabel;
  final String statusLabel;
  final String compactStatusLabel;
  final IconData typeIcon;
  final IconData directionIcon;
  final bool isConnected;

  const CallHistoryPresentation({
    required this.direction,
    required this.typeLabel,
    required this.directionLabel,
    required this.statusLabel,
    required this.compactStatusLabel,
    required this.typeIcon,
    required this.directionIcon,
    required this.isConnected,
  });

  /// Path aset SVG resmi Solar Bold untuk arah panggilan ini.
  String get directionSvgAsset =>
      CallHistoryPresenter.directionSvgAssetFor(direction);

  /// Warna semantik jujur yang membedakan masuk, keluar, tak terjawab, dan ditolak.
  Color semanticColor(BuildContext context) {
    switch (direction) {
      case CallHistoryDirection.incoming:
        return MekaarColors.successTextOf(context);
      case CallHistoryDirection.outgoing:
        return MekaarColors.blue;
      case CallHistoryDirection.missed:
      case CallHistoryDirection.declined:
        return MekaarColors.sosCoral;
    }
  }

  static Color _pickSemanticInk(Color semantic, Color surfaceBg) {
    if (MekaarColors.contrastRatio(semantic, surfaceBg) >= 4.5) {
      return semantic;
    }
    for (final t in const [0.22, 0.38, 0.55]) {
      final darkened = Color.lerp(semantic, MekaarColors.nearBlackInk, t)!;
      if (MekaarColors.contrastRatio(darkened, surfaceBg) >= 4.5) {
        return darkened;
      }
    }
    return MekaarColors.pickContrastingInk(
      surfaceBg,
      null,
      Colors.white,
      MekaarColors.nearBlackInk,
    );
  }

  /// Warna label arah & ikon kecil di dalam kartu, dijamin kontras >= 4.5:1
  /// terhadap [cardSurfaceBg] yang sudah terkompositkan (mencegah biru-di-atas-biru).
  Color resolveLabelColor({
    required Color cardSurfaceBg,
    required BuildContext context,
  }) {
    final candidate = switch (direction) {
      CallHistoryDirection.incoming => MekaarColors.successTextOf(context),
      CallHistoryDirection.outgoing => MekaarColors.blue,
      CallHistoryDirection.missed ||
      CallHistoryDirection.declined => MekaarColors.sosRed,
    };
    if (MekaarColors.contrastRatio(candidate, cardSurfaceBg) >= 4.5) {
      return candidate;
    }
    if (cardSurfaceBg.computeLuminance() >= 0.45) {
      return _pickSemanticInk(candidate, cardSurfaceBg);
    }
    if (direction == CallHistoryDirection.missed ||
        direction == CallHistoryDirection.declined) {
      const lightRedInk = Color(0xFFFFD6D6);
      if (MekaarColors.contrastRatio(lightRedInk, cardSurfaceBg) >= 4.5) {
        return lightRedInk;
      }
    }
    return MekaarColors.pickContrastingInk(
      cardSurfaceBg,
      null,
      Colors.white,
      MekaarColors.nearBlackInk,
    );
  }

  /// Warna latar badge lingkaran & ikon arah Solar di dalamnya, menjaga pembedaan
  /// arah secara jujur sekaligus kontras >= 4.5:1 pada sisi pengirim maupun penerima.
  ({Color badgeBg, Color iconColor}) resolveBadgeColors({
    required Color cardSurfaceBg,
    required BuildContext context,
  }) {
    if (cardSurfaceBg.computeLuminance() < 0.45) {
      final badgeBg = Colors.white.withValues(alpha: 0.92);
      final compositedBadge = Color.alphaBlend(badgeBg, cardSurfaceBg);
      final candidate = switch (direction) {
        CallHistoryDirection.incoming => MekaarColors.successInk,
        CallHistoryDirection.outgoing => MekaarColors.blue,
        CallHistoryDirection.missed ||
        CallHistoryDirection.declined => MekaarColors.sosRed,
      };
      return (
        badgeBg: badgeBg,
        iconColor: _pickSemanticInk(candidate, compositedBadge),
      );
    }

    final baseSemantic = switch (direction) {
      CallHistoryDirection.incoming => MekaarColors.successTextOf(context),
      CallHistoryDirection.outgoing => MekaarColors.blue,
      CallHistoryDirection.missed ||
      CallHistoryDirection.declined => MekaarColors.sosRed,
    };
    final badgeBg = baseSemantic.withValues(alpha: 0.14);
    final compositedBadge = Color.alphaBlend(badgeBg, cardSurfaceBg);
    return (
      badgeBg: badgeBg,
      iconColor: _pickSemanticInk(baseSemantic, compositedBadge),
    );
  }
}

class CallHistoryPresenter {
  CallHistoryPresenter._();

  static const String missedCallChannelName = 'Panggilan tak terjawab';

  static String typeLabelFor({required bool isVideo}) =>
      isVideo ? 'Panggilan video' : 'Panggilan suara';

  /// Format durasi ringkas bergaya WhatsApp untuk bubble panggilan (Opsi A):
  /// `27 dtk`, `48 dtk`, `1 mnt`, `1 mnt 12 dtk`, `1 jam 5 mnt`.
  static String formatCompactDuration(int seconds) {
    if (seconds < 60) return '$seconds dtk';
    final minutes = seconds ~/ 60;
    final remSec = seconds % 60;
    if (minutes < 60) {
      return remSec == 0 ? '$minutes mnt' : '$minutes mnt $remSec dtk';
    }
    final hours = minutes ~/ 60;
    final remMin = minutes % 60;
    return remMin == 0 ? '$hours jam' : '$hours jam $remMin mnt';
  }

  static String missedCallNotificationTitle({required bool isVideo}) => isVideo
      ? 'Panggilan video tak terjawab'
      : 'Panggilan suara tak terjawab';

  static String missedCallNotificationBody({
    required String callerName,
    required bool isVideo,
    bool isMasked = false,
  }) {
    final clean = callerName.trim();
    if (isMasked ||
        clean.isEmpty ||
        clean == 'Mekaar' ||
        clean == 'Panggilan Masuk') {
      return 'Mekaar';
    }
    return '$clean (${typeLabelFor(isVideo: isVideo)})';
  }

  static CallHistoryPresentation resolve(
    CallModel call, {
    required bool isOutgoing,
  }) {
    final isVideo = call.isVideo;
    final typeLabel = typeLabelFor(isVideo: isVideo);
    final typeIcon = isVideo ? MekaarIcons.videocam : MekaarIcons.phone;
    final isConnected = call.isConnected;

    if (isOutgoing) {
      final String statusLabel;
      final String compactStatusLabel;
      if (isConnected) {
        statusLabel = call.durationSeconds > 0
            ? 'Keluar • ${call.formattedDuration}'
            : 'Keluar';
        compactStatusLabel = call.durationSeconds > 0
            ? formatCompactDuration(call.durationSeconds)
            : 'Terjawab';
      } else {
        switch (call.status) {
          case 'declined':
            return CallHistoryPresentation(
              direction: CallHistoryDirection.declined,
              typeLabel: typeLabel,
              directionLabel: 'Ditolak',
              statusLabel: 'Ditolak',
              compactStatusLabel: 'Ditolak',
              typeIcon: typeIcon,
              directionIcon: MekaarIcons.callDeclined,
              isConnected: false,
            );
          case 'busy':
            statusLabel = 'Keluar • Sibuk';
            compactStatusLabel = 'Sibuk';
          case 'failed':
            statusLabel = 'Keluar • Gagal';
            compactStatusLabel = 'Gagal';
          case 'calling':
            statusLabel = 'Keluar • Memanggil...';
            compactStatusLabel = 'Memanggil...';
          case 'ringing':
            statusLabel = 'Keluar • Berdering...';
            compactStatusLabel = 'Berdering...';
          case 'missed':
          case 'ended':
          default:
            statusLabel = 'Keluar • Tidak dijawab';
            compactStatusLabel = 'Tidak dijawab';
        }
      }

      return CallHistoryPresentation(
        direction: CallHistoryDirection.outgoing,
        typeLabel: typeLabel,
        directionLabel: 'Keluar',
        statusLabel: statusLabel,
        compactStatusLabel: compactStatusLabel,
        typeIcon: typeIcon,
        directionIcon: MekaarIcons.callOutgoing,
        isConnected: isConnected,
      );
    }

    if (isConnected) {
      return CallHistoryPresentation(
        direction: CallHistoryDirection.incoming,
        typeLabel: typeLabel,
        directionLabel: 'Masuk',
        statusLabel: call.durationSeconds > 0
            ? 'Masuk • ${call.formattedDuration}'
            : 'Masuk',
        compactStatusLabel: call.durationSeconds > 0
            ? formatCompactDuration(call.durationSeconds)
            : 'Terjawab',
        typeIcon: typeIcon,
        directionIcon: MekaarIcons.callIncoming,
        isConnected: true,
      );
    }

    switch (call.status) {
      case 'declined':
        return CallHistoryPresentation(
          direction: CallHistoryDirection.declined,
          typeLabel: typeLabel,
          directionLabel: 'Ditolak',
          statusLabel: 'Ditolak',
          compactStatusLabel: 'Ditolak',
          typeIcon: typeIcon,
          directionIcon: MekaarIcons.callDeclined,
          isConnected: false,
        );
      case 'calling':
      case 'ringing':
        return CallHistoryPresentation(
          direction: CallHistoryDirection.incoming,
          typeLabel: typeLabel,
          directionLabel: 'Masuk',
          statusLabel: 'Masuk',
          compactStatusLabel: 'Masuk',
          typeIcon: typeIcon,
          directionIcon: MekaarIcons.callIncoming,
          isConnected: false,
        );
      case 'busy':
      case 'failed':
      case 'missed':
      case 'ended':
      default:
        return CallHistoryPresentation(
          direction: CallHistoryDirection.missed,
          typeLabel: typeLabel,
          directionLabel: 'Tak terjawab',
          statusLabel: 'Tak terjawab',
          compactStatusLabel: 'Tak terjawab',
          typeIcon: typeIcon,
          directionIcon: MekaarIcons.callMissed,
          isConnected: false,
        );
    }
  }

  /// Ikon arah panggilan Solar kanonik untuk preview daftar obrolan.
  static IconData directionIconFor(CallHistoryDirection direction) {
    switch (direction) {
      case CallHistoryDirection.incoming:
        return MekaarIcons.callIncoming;
      case CallHistoryDirection.outgoing:
        return MekaarIcons.callOutgoing;
      case CallHistoryDirection.missed:
        return MekaarIcons.callMissed;
      case CallHistoryDirection.declined:
        return MekaarIcons.callDeclined;
    }
  }

  /// Path aset SVG resmi Solar Bold untuk arah panggilan (bubble & daftar obrolan).
  static String directionSvgAssetFor(CallHistoryDirection direction) {
    switch (direction) {
      case CallHistoryDirection.incoming:
        return MekaarIcons.callIncomingSvgAsset;
      case CallHistoryDirection.outgoing:
        return MekaarIcons.callOutgoingSvgAsset;
      case CallHistoryDirection.missed:
        return MekaarIcons.callMissedSvgAsset;
      case CallHistoryDirection.declined:
        return MekaarIcons.callDeclinedSvgAsset;
    }
  }

  /// Format teks ringkas riwayat panggilan untuk preview daftar obrolan (Chat List).
  static String formatChatListPreview(
    CallModel call, {
    required bool isOutgoing,
  }) {
    final p = resolve(call, isOutgoing: isOutgoing);
    if (p.isConnected) {
      return call.durationSeconds > 0
          ? '${p.typeLabel} • ${call.formattedDuration}'
          : p.typeLabel;
    }
    switch (p.direction) {
      case CallHistoryDirection.missed:
        return call.isVideo
            ? 'Panggilan video tak terjawab'
            : 'Panggilan suara tak terjawab';
      case CallHistoryDirection.declined:
        return '${p.typeLabel} • Ditolak';
      case CallHistoryDirection.incoming:
        return '${p.typeLabel} masuk';
      case CallHistoryDirection.outgoing:
        switch (call.status) {
          case 'busy':
            return '${p.typeLabel} • Sibuk';
          case 'failed':
            return '${p.typeLabel} • Gagal';
          case 'calling':
            return '${p.typeLabel} • Memanggil...';
          case 'ringing':
            return '${p.typeLabel} • Berdering...';
          default:
            return '${p.typeLabel} • Tidak dijawab';
        }
    }
  }
}
