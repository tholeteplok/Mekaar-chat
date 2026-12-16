import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/mekaar_banner.dart';
import '../../../data/services/alarm_service.dart';
import '../../sos/providers/sos_provider.dart';

/// Provider sesi darurat aktif dari orang yang kita jaga
final activeGuardedSessionsProvider =
    FutureProvider.autoDispose<List<Map<String, dynamic>>>((ref) async {
  final repo = ref.watch(sosRepositoryProvider);
  return repo.getActiveSessionsForMe();
});

/// GuardianSOSAlertBanner — Banner darurat yang muncul di layar obrolan Guardian
/// saat orang yang mereka jaga sedang dalam Mode SOS aktif.
class GuardianSOSAlertBanner extends ConsumerWidget {
  final EdgeInsetsGeometry padding;

  const GuardianSOSAlertBanner({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeSessionsAsync = ref.watch(activeGuardedSessionsProvider);
    final gate = ref.watch(sessionVisibilityGateProvider);

    return activeSessionsAsync.when(
      data: (sessions) {
        final visibleSessions = gate.filterSosSessions(sessions);
        if (visibleSessions.isEmpty) return const SizedBox.shrink();

        final first = visibleSessions.first;
        final sessionId = first['id'] as String? ?? '';
        final victimName = first['user_name'] as String? ?? 'Seseorang';
        final victimId = first['user_id'] as String? ?? '';
        final victimMessage = first['message'] as String?;

        final hasTacticalMessage =
            victimMessage != null && victimMessage.trim().isNotEmpty;

        void navigateToTracker() {
          HapticService.trigger(MekaarHapticIntent.destructive);
          AlarmService.stopSOSAlarm();
          Navigator.pushNamed(
            context,
            AppRoutes.sosViewer,
            arguments: {
              'sessionId': sessionId,
              'userId': victimId,
              'userName': victimName,
              'message': victimMessage,
            },
          );
        }

        return Padding(
          padding: padding,
          child: MekaarBanner(
            color: MekaarColors.sosDeep,
            isSolid: true,
            margin: EdgeInsets.zero,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            icon: SolarIconsBold.danger,
            onTap: navigateToTracker,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '🚨 DARURAT: $victimName butuh bantuan!',
                  style: MekaarTypography.labelLG.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  hasTacticalMessage
                      ? '💬 "$victimMessage"'
                      : 'Sesi SOS sedang aktif • Ketuk untuk lacak',
                  style: MekaarTypography.bodySM.copyWith(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: hasTacticalMessage
                        ? FontWeight.w700
                        : FontWeight.normal,
                  ),
                ),
              ],
            ),
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(
                  button: true,
                  excludeSemantics: true,
                  label: 'Bisukan alarm darurat',
                  onTap: () {
                    HapticService.trigger(MekaarHapticIntent.selection);
                    AlarmService.stopSOSAlarm();
                  },
                  child: Tooltip(
                    message: 'Bisukan alarm',
                    excludeFromSemantics: true,
                    child: InkWell(
                      onTap: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        AlarmService.stopSOSAlarm();
                      },
                      borderRadius: BorderRadius.circular(MekaarRadius.sm),
                      child: Container(
                        constraints: const BoxConstraints(
                          minHeight: 48,
                          minWidth: 48,
                        ),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(MekaarRadius.sm),
                        ),
                        child: const Icon(
                          SolarIconsOutline.volumeCross,
                          color: Colors.white,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Semantics(
                  button: true,
                  excludeSemantics: true,
                  label: 'Lacak lokasi darurat $victimName',
                  onTap: navigateToTracker,
                  child: Tooltip(
                    message: 'Lacak lokasi darurat',
                    excludeFromSemantics: true,
                    child: InkWell(
                      onTap: navigateToTracker,
                      borderRadius: BorderRadius.circular(MekaarRadius.sm),
                      child: Container(
                        constraints: const BoxConstraints(
                          minHeight: 48,
                          minWidth: 48,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(MekaarRadius.sm),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.2),
                              blurRadius: 4,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              SolarIconsBold.routing,
                              color: MekaarColors.sosDeep,
                              size: 16,
                            ),
                            SizedBox(width: 4),
                            Text(
                              'Lacak',
                              style: TextStyle(
                                color: MekaarColors.sosDeep,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
      loading: () => const SizedBox.shrink(),
      error: (err, stack) => const SizedBox.shrink(),
    );
  }
}
