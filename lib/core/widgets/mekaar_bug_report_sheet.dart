import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/strings.dart';
import '../constants/typography.dart';
import '../utils/bug_report_builder.dart';
import '../utils/public_url_launcher.dart';
import 'custom_card.dart';
import 'mekaar_bottom_sheet.dart';
import 'mekaar_card_divider.dart';
import 'mekaar_snackbar.dart';

enum _BugReportChannel { github, email, copy }

/// Sheet pilihan saluran "Laporkan Bug" yang seragam di semua sesi PIN.
/// Tidak pernah mengirim data otomatis dan tidak membedakan mode sesi.
class MekaarBugReportSheet extends StatefulWidget {
  final Future<BugReportEnvironment> Function()? environmentLoader;
  final Future<void> Function(String text)? clipboardWriter;

  const MekaarBugReportSheet({
    super.key,
    this.environmentLoader,
    this.clipboardWriter,
  });

  static Future<void> show(
    BuildContext context, {
    Future<BugReportEnvironment> Function()? environmentLoader,
    Future<void> Function(String text)? clipboardWriter,
  }) {
    return MekaarBottomSheet.show<void>(
      context: context,
      title: MekaarCopy.bugReportSheetTitle,
      subtitle: MekaarCopy.bugReportSheetSubtitle,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => MekaarBugReportSheet(
        environmentLoader: environmentLoader,
        clipboardWriter: clipboardWriter,
      ),
    );
  }

  @override
  State<MekaarBugReportSheet> createState() => _MekaarBugReportSheetState();
}

class _MekaarBugReportSheetState extends State<MekaarBugReportSheet> {
  Future<BugReportEnvironment>? _envFuture;
  bool _isHandlingAction = false;
  String? _launchFailureMessage;

  @override
  void initState() {
    super.initState();
    _envFuture =
        (widget.environmentLoader ?? BugReportBuilder.loadCurrentEnvironment)();
  }

  Future<BugReportChannels> _resolveChannels() async {
    BugReportEnvironment env;
    try {
      env = await (_envFuture ?? BugReportBuilder.loadCurrentEnvironment());
    } catch (_) {
      env = BugReportEnvironment.unknown;
    }
    return BugReportBuilder.buildChannels(
      appVersion: env.appVersion,
      platform: env.platform,
      osBucket: env.osBucket,
      ramBucket: env.ramBucket,
    );
  }

  Future<void> _handleChannel(_BugReportChannel channel) async {
    if (_isHandlingAction) return;
    setState(() => _isHandlingAction = true);

    try {
      final channels = await _resolveChannels();
      if (!mounted) return;

      if (channel == _BugReportChannel.copy) {
        final writer = widget.clipboardWriter ??
            (String text) => Clipboard.setData(ClipboardData(text: text));
        await writer(channels.clipboardText);
        if (!mounted) return;
        final messengerContext = Navigator.of(context).context;
        Navigator.pop(context);
        if (messengerContext.mounted) {
          MekaarSnackbar.success(
            messengerContext,
            MekaarCopy.bugReportCopiedSuccess,
          );
        }
        return;
      }

      final targetUri = channel == _BugReportChannel.github
          ? channels.githubIssueUri
          : channels.supportEmailUri;
      final launched = await MekaarPublicUrlLauncher.open(
        context,
        targetUri,
        showErrorSnackbar: false,
      );
      if (!mounted) return;
      if (launched) {
        Navigator.pop(context);
      } else {
        setState(() {
          _launchFailureMessage = MekaarCopy.bugReportLaunchFailedNotice;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isHandlingAction = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);
    final warnColor = MekaarColors.warnTextOf(context);

    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            MekaarCopy.bugReportScopeNotice,
            style: MekaarTypography.bodySM.copyWith(
              color: textSecondary,
              height: 1.4,
            ),
          ),
          if (_launchFailureMessage != null) ...[
            const SizedBox(height: MekaarSpacing.md),
            CustomCard(
              color: MekaarColors.errorTextOf(context).withValues(alpha: 0.10),
              border: Border.all(
                color: MekaarColors.errorTextOf(context).withValues(alpha: 0.35),
                width: 1,
              ),
              padding: const EdgeInsets.all(MekaarSpacing.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _launchFailureMessage!,
                    style: MekaarTypography.bodySM.copyWith(
                      color: textPrimary,
                      fontWeight: FontWeight.w600,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: MekaarSpacing.xs),
                  TextButton.icon(
                    key: const ValueKey('bug_report_fallback_copy_btn'),
                    onPressed: _isHandlingAction
                        ? null
                        : () => _handleChannel(_BugReportChannel.copy),
                    icon: const Icon(MekaarIcons.copy, size: 16),
                    label: const Text(MekaarCopy.bugReportCopyTitle),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: MekaarSpacing.md),
          CustomCard(
            padding: EdgeInsets.zero,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ChannelTile(
                  key: const ValueKey('bug_report_channel_github'),
                  icon: SolarIconsOutline.code2,
                  iconColor: MekaarColors.primaryOf(context),
                  title: MekaarCopy.bugReportGithubTitle,
                  subtitle: MekaarCopy.bugReportGithubSubtitle,
                  enabled: !_isHandlingAction,
                  onTap: () => _handleChannel(_BugReportChannel.github),
                ),
                const MekaarCardDivider(fullWidth: true),
                _ChannelTile(
                  key: const ValueKey('bug_report_channel_email'),
                  icon: SolarIconsOutline.letter,
                  iconColor: MekaarColors.accentTextOf(context),
                  title: MekaarCopy.bugReportEmailTitle,
                  subtitle: MekaarCopy.bugReportEmailSubtitle,
                  enabled: !_isHandlingAction,
                  onTap: () => _handleChannel(_BugReportChannel.email),
                ),
                const MekaarCardDivider(fullWidth: true),
                _ChannelTile(
                  key: const ValueKey('bug_report_channel_copy'),
                  icon: MekaarIcons.copy,
                  iconColor: MekaarColors.safeTextOf(context),
                  title: MekaarCopy.bugReportCopyTitle,
                  subtitle: MekaarCopy.bugReportCopySubtitle,
                  enabled: !_isHandlingAction,
                  onTap: () => _handleChannel(_BugReportChannel.copy),
                ),
              ],
            ),
          ),
          const SizedBox(height: MekaarSpacing.md),
          CustomCard(
            color: AppColors.warnAmber.withValues(alpha: 0.10),
            border: Border.all(
              color: AppColors.warnAmber.withValues(alpha: 0.35),
              width: 1,
            ),
            padding: const EdgeInsets.all(MekaarSpacing.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(MekaarIcons.warning, color: warnColor, size: 18),
                const SizedBox(width: MekaarSpacing.sm),
                Expanded(
                  child: Text(
                    MekaarCopy.bugReportPrivacyWarning,
                    style: MekaarTypography.bodySM.copyWith(
                      color: textPrimary,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: MekaarSpacing.sm),
        ],
      ),
    );
  }
}

class _ChannelTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final bool enabled;
  final VoidCallback onTap;

  const _ChannelTile({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      enabled: enabled,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.md,
        vertical: MekaarSpacing.xxs,
      ),
      leading: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: iconColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(MekaarRadius.sm),
        ),
        child: Icon(icon, color: iconColor, size: 20),
      ),
      title: Text(
        title,
        style: MekaarTypography.bodyMD.copyWith(
          fontWeight: FontWeight.w600,
          color: MekaarColors.textPrimaryOf(context),
        ),
      ),
      subtitle: Text(
        subtitle,
        style: MekaarTypography.bodySM.copyWith(
          color: MekaarColors.textSecondaryOf(context),
        ),
      ),
      trailing: Icon(
        SolarIconsOutline.altArrowRight,
        size: 16,
        color: MekaarColors.textMutedOf(context),
      ),
      onTap: enabled ? onTap : null,
    );
  }
}
