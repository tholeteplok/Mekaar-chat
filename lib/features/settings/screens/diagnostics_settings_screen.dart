import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/public_urls.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/utils/public_url_launcher.dart';
import '../../../core/widgets/mekaar_bug_report_sheet.dart';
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
      appBar: const SettingsTopBar(title: MekaarCopy.diagnosticsScreenTitle),
      body: ListView(
        padding: const EdgeInsets.only(bottom: MekaarSpacing.xxxl),
        children: [
          const SettingsSectionHeader(
            title: MekaarCopy.diagnosticsSectionTitle,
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
                title: MekaarCopy.diagnosticsToggleTitle,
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
              MekaarCopy.diagnosticOptInDisclosure,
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
                title: MekaarCopy.diagnosticsSampleTitle,
                subtitle:
                    'Tinjau persis metadata panggilan & chat sebelum aktif',
                onTap: () => MekaarDiagnosticSampleSheet.show(context),
              ),
              SettingsNavTile(
                key: const ValueKey('settings_diagnostics_policy_link'),
                icon: SolarIconsOutline.shieldCheck,
                title: 'Kebijakan Log Diagnostik',
                subtitle:
                    'Baca rincian lengkap retensi 30 hari & pengecualian',
                onTap: () => MekaarPublicUrlLauncher.open(
                  context,
                  MekaarPublicUrls.diagnosticsPolicy(),
                ),
              ),
              SettingsNavTile(
                key: const ValueKey('settings_diagnostics_report_bug_tile'),
                icon: MekaarIcons.warningCircle,
                title: MekaarCopy.diagnosticsReportBugTitle,
                subtitle: MekaarCopy.diagnosticsReportBugSubtitle,
                onTap: () => MekaarBugReportSheet.show(context),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
