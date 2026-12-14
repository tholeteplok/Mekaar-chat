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
  final IconData typeIcon;
  final IconData directionIcon;
  final bool isConnected;

  const CallHistoryPresentation({
    required this.direction,
    required this.typeLabel,
    required this.directionLabel,
    required this.statusLabel,
    required this.typeIcon,
    required this.directionIcon,
    required this.isConnected,
  });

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
}

class CallHistoryPresenter {
  CallHistoryPresenter._();

  static const String missedCallChannelName = 'Panggilan tak terjawab';

  static String typeLabelFor({required bool isVideo}) =>
      isVideo ? 'Panggilan video' : 'Panggilan suara';

  static String missedCallNotificationTitle({required bool isVideo}) => isVideo
      ? 'Panggilan video tak terjawab'
      : 'Panggilan suara tak terjawab';

  static String missedCallNotificationBody({
    required String callerName,
    required bool isVideo,
  }) => '$callerName (${typeLabelFor(isVideo: isVideo)})';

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
      if (isConnected) {
        statusLabel = call.durationSeconds > 0
            ? 'Keluar • ${call.formattedDuration}'
            : 'Keluar';
      } else {
        switch (call.status) {
          case 'declined':
            return CallHistoryPresentation(
              direction: CallHistoryDirection.declined,
              typeLabel: typeLabel,
              directionLabel: 'Ditolak',
              statusLabel: 'Ditolak',
              typeIcon: typeIcon,
              directionIcon: MekaarIcons.callDeclined,
              isConnected: false,
            );
          case 'busy':
            statusLabel = 'Keluar • Sibuk';
          case 'failed':
            statusLabel = 'Keluar • Gagal';
          case 'calling':
            statusLabel = 'Keluar • Memanggil...';
          case 'ringing':
            statusLabel = 'Keluar • Berdering...';
          case 'missed':
          case 'ended':
          default:
            statusLabel = 'Keluar • Tidak dijawab';
        }
      }

      return CallHistoryPresentation(
        direction: CallHistoryDirection.outgoing,
        typeLabel: typeLabel,
        directionLabel: 'Keluar',
        statusLabel: statusLabel,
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
          typeIcon: typeIcon,
          directionIcon: MekaarIcons.callMissed,
          isConnected: false,
        );
    }
  }
}
