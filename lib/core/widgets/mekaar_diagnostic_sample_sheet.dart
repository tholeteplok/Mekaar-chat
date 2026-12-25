import 'dart:convert';

import 'package:flutter/material.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/typography.dart';
import '../services/opt_in_diagnostics_service.dart';
import 'mekaar_bottom_sheet.dart';

/// Sheet contoh payload log diagnostik opt-in (satu sumber dari builder).
class MekaarDiagnosticSampleSheet {
  MekaarDiagnosticSampleSheet._();

  static void show(BuildContext context) {
    const encoder = JsonEncoder.withIndent('  ');
    final callJson =
        encoder.convert(DiagnosticsPayloadBuilder.buildSampleCallPayload());
    final chatJson =
        encoder.convert(DiagnosticsPayloadBuilder.buildSampleChatPayload());

    MekaarBottomSheet.show(
      context: context,
      title: 'Contoh Data Diagnostik',
      subtitle: 'Metadata agregat tanpa isi pesan atau identitas akun',
      showDragHandle: true,
      builder: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Fitur ini bersifat opt-in (mati secara bawaan) dan dapat dimatikan kapan saja di Pengaturan. '
              'Laporan disimpan tanpa identitas akun maupun waktu persis selama 30 hari, '
              'sehingga penghapusan per pengguna tidak memungkinkan secara teknis. '
              'Aktivitas ruang vault, sesi decoy, dan sesi tamu (Guest) tidak pernah dihitung.',
              style: MekaarTypography.bodySM.copyWith(
                color: MekaarColors.textSecondaryOf(ctx),
              ),
            ),
            const SizedBox(height: MekaarSpacing.md),
            Text(
              '1. Panggilan (Suara & Video)',
              style: MekaarTypography.bodyMD.copyWith(
                fontWeight: FontWeight.w700,
                color: MekaarColors.textPrimaryOf(ctx),
              ),
            ),
            const SizedBox(height: MekaarSpacing.xs),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(MekaarSpacing.sm),
              decoration: BoxDecoration(
                color: MekaarColors.surface2Of(ctx),
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
              ),
              child: SelectableText(
                callJson,
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textPrimaryOf(ctx),
                ),
              ),
            ),
            const SizedBox(height: MekaarSpacing.md),
            Text(
              '2. Chat (Privat & Grup — Agregat Sesi)',
              style: MekaarTypography.bodyMD.copyWith(
                fontWeight: FontWeight.w700,
                color: MekaarColors.textPrimaryOf(ctx),
              ),
            ),
            const SizedBox(height: MekaarSpacing.xs),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(MekaarSpacing.sm),
              decoration: BoxDecoration(
                color: MekaarColors.surface2Of(ctx),
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
              ),
              child: SelectableText(
                chatJson,
                style: MekaarTypography.caption.copyWith(
                  color: MekaarColors.textPrimaryOf(ctx),
                ),
              ),
            ),
            const SizedBox(height: MekaarSpacing.md),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Tutup'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
