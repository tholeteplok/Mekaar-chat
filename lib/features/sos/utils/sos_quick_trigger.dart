import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../data/models/guardian_model.dart';
import '../../auth/providers/auth_provider.dart';
import '../../guardian/providers/guardian_provider.dart';
import '../providers/sos_provider.dart';

/// Gerbang tunggal tampilan FAB SOS:
/// Tampil di kedua sesi (Master dan Guest) maupun layar PIN selama fitur
/// Darurat SOS aktif, bukan mode Duress, dan daftar guardian relevan memiliki
/// minimal satu Guardian berstatus aktif yang belum kedaluwarsa.
bool shouldShowSosFab({
  required bool isSosEnabled,
  required Iterable<Guardian> guardians,
  bool isDecoy = false,
  required bool isDuress,
  DateTime? now,
}) {
  if (!isSosEnabled || isDuress) return false;
  return activeGuardiansOf(guardians, now: now).isNotEmpty;
}

bool _isCheckingQuickSosTrigger = false;

/// Jalur pemicuan bersama tombol cepat SOS untuk layar Guardian dan layar PIN.
///
/// Menjamin perilaku seragam di Master & Guest:
/// - Pada layar PIN (`isPinScreen: true`), memakai seluruh guardian generik
///   tanpa bergantung pada sesi terakhir.
/// - Pada sesi aktif (`isPinScreen: false`), menyaring guardian via
///   [SessionVisibilityGate] (Guest hanya guardian terlihat, Master semua).
Future<void> triggerSosFromQuickButton({
  required BuildContext context,
  required WidgetRef ref,
  required bool Function() isMounted,
  bool isPinScreen = false,
}) async {
  if (_isCheckingQuickSosTrigger) return;
  _isCheckingQuickSosTrigger = true;
  try {
    final initialAuth = ref.read(authProvider);
    if (!ref.read(sosFeatureEnabledProvider) || initialAuth.isDuressActive) {
      return;
    }

    final loadStatus = ref.read(guardianLoadStatusProvider);
    if (loadStatus != GuardianLoadStatus.data) {
      await ref.read(guardianProvider.notifier).refreshGuardians();
    }
    if (!isMounted() || !context.mounted) return;

    final currentAuth = ref.read(authProvider);
    if (!ref.read(sosFeatureEnabledProvider) || currentAuth.isDuressActive) {
      return;
    }

    final allGuardians = ref.read(guardianProvider);
    final relevantGuardians = isPinScreen
        ? allGuardians
        : ref.read(sessionVisibilityGateProvider).filterGuardians(allGuardians);
    if (activeGuardiansOf(relevantGuardians).isEmpty) {
      final shouldProceed = await MekaarDialog.showNoActiveGuardianWarning(
        context: context,
      );
      if (!isMounted() || !shouldProceed) return;
    }

    if (!context.mounted) return;
    Navigator.pushNamed(context, AppRoutes.sosActive);
  } finally {
    _isCheckingQuickSosTrigger = false;
  }
}
