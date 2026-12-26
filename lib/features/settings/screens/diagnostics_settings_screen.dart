import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/mekaar_diagnostic_sample_sheet.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../providers/privacy_provider.dart';
import '../widgets/settings_tiles.dart';

/// Layar sub-pengaturan Log Diagnostik (permukaan identik Master & Guest).
class DiagnosticsSettingsScreen extends ConsumerWidget {
  const DiagnosticsSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final optInEnabled = ref.watch(diagnosticsOptInProvider);

    return MekaarScaffold(
      flat: true,
      appBar: const SettingsTopBar(title: 'Log Diagnostik'),
      body: ListView(
        padding: const EdgeInsets.only(bottom: MekaarSpacing.xxxl),
        children: [
          const SettingsSectionHeader(
            title: 'Pengumpulan Data',
            padding: EdgeInsets.fromLTRB(
              20,
              MekaarSpacing.lg,
              20,
              MekaarSpacing.sm,
            ),
          ),
          SettingsGroupCard(
            children: [
              SettingsSwitchTile(
                key: const ValueKey('settings_diagnostics_switch'),
                icon: SolarIconsOutline.graphNew,
                title: 'Kirim Log Diagnostik',
                subtitle:
                    'Metadata agregat panggilan & chat (tanpa isi/identitas)',
                value: optInEnabled,
                onChanged: (v) =>
                    ref.read(diagnosticsOptInProvider.notifier).setEnabled(v),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              MekaarSpacing.xl + MekaarSpacing.xs,
              MekaarSpacing.md,
              MekaarSpacing.xl + MekaarSpacing.xs,
              MekaarSpacing.lg,
            ),
            child: Text(
              'Fitur ini bersifat opt-in (mati secara bawaan) dan dapat dimatikan kapan saja di Pengaturan. '
              'Laporan disimpan tanpa identitas akun maupun waktu persis selama 30 hari, '
              'sehingga penghapusan per pengguna tidak memungkinkan secara teknis. '
              'Aktivitas ruang vault, sesi decoy, dan sesi tamu (Guest) tidak pernah dihitung.',
              style: MekaarTypography.bodySM.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
            ),
          ),
          SettingsGroupCard(
            children: [
              SettingsNavTile(
                key: const ValueKey('settings_diagnostics_sample_button'),
                icon: SolarIconsOutline.documentText,
                title: 'Lihat contoh data',
                subtitle:
                    'Tinjau persis metadata panggilan & chat sebelum aktif',
                onTap: () => MekaarDiagnosticSampleSheet.show(context),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
