import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/services/deep_link_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../main.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';
import '../services/master_session_bootstrap.dart';
import '../services/new_device_clean_slate_service.dart';

/// Hasil evaluasi tri-state pra-onboarding perangkat baru agar error baca
/// secure storage tidak pernah disalahartikan sebagai "identitas tidak ada".
enum NewDeviceOnboardingDecision {
  notNeeded,
  showOnboarding,
  storageErrorBlocked,
  needsManualChoice,
  decisionWriteBlocked,
  pendingCutoffBlocked,
}

bool isCleanSlateBlockedDecision(NewDeviceOnboardingDecision d) =>
    d == NewDeviceOnboardingDecision.storageErrorBlocked ||
    d == NewDeviceOnboardingDecision.decisionWriteBlocked ||
    d == NewDeviceOnboardingDecision.pendingCutoffBlocked;

/// Menulis keputusan `notNeeded` durabel terverifikasi sebelum home (C26).
/// Keputusan lama (fresh/completed) tidak ditimpa. Gagal = dialog coba lagi.
Future<bool> ensureCleanSlateDecisionDurableBeforeHome(
  BuildContext context,
  String userId,
) async {
  final slate = NewDeviceCleanSlateService.instance;
  while (true) {
    final existing = await slate.readDecision(userId);
    if (existing != null) return true;
    // Record korup ambigu tidak ditandai notNeeded diam-diam (C26);
    // shouldShowNewDeviceOnboarding mengarahkannya ke pilihan manual.
    if (await slate.hasCorruptAmbiguousState(userId)) return false;
    final ok = await slate.writeDecision(
      userId: userId,
      decision: CleanSlateDecision.notNeeded,
    );
    if (ok) return true;
    if (!context.mounted) return false;
    final retry = await showNewDeviceStorageErrorRetryDialog(context);
    if (!retry || !context.mounted) return false;
  }
}

/// Dialog terpusat fail-closed sementara saat penyimpanan kunci perangkat tidak
/// dapat dibaca ketika mengevaluasi onboarding perangkat baru.
Future<bool> showNewDeviceStorageErrorRetryDialog(BuildContext context) async {
  final retry = await MekaarDialog.showConfirmation<bool>(
    context: context,
    barrierDismissible: false,
    title: 'Penyimpanan Kunci Belum Siap',
    message:
        'Penyimpanan kunci keamanan perangkat sementara tidak dapat diakses. Riwayat obrolan Anda tidak dihapus. Coba lagi untuk melanjutkan.',
    actions: [
      ElevatedButton(
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('Coba Lagi'),
      ),
    ],
  );
  return retry == true;
}

/// Mengevaluasi apakah akun yang masuk memerlukan alur perangkat baru:
/// - `showOnboarding` bila sesi Master memiliki pending clean slate (resume)
///   ATAU akun lama (`hasUsername` / `newDeviceLogin`) terbukti tidak memiliki
///   identitas E2EE lokal (`LocalIdentityStorageState.provenAbsent`).
/// - `storageErrorBlocked` bila pembacaan kunci lokal X25519 atau Ed25519
///   gagal/korup (fail-closed tanpa arming maupun clean-slate).
Future<NewDeviceOnboardingDecision> shouldShowNewDeviceOnboarding({
  required AuthState authState,
  E2eeService? e2ee,
  GroupE2eeService? groupE2ee,
  NewDeviceCleanSlateService? cleanSlateService,
  Future<DateTime> Function()? fetchServerTimeStrict,
}) async {
  final uid = authState.user?.id;
  if (uid == null || uid.isEmpty) {
    return NewDeviceOnboardingDecision.notNeeded;
  }
  if (authState.isGuestActive) {
    return NewDeviceOnboardingDecision.notNeeded;
  }
  final slate = cleanSlateService ?? NewDeviceCleanSlateService.instance;
  final service = e2ee ?? E2eeService.instance;
  final xState = await service.checkLocalIdentityState(userId: uid);
  final edState = await (groupE2ee ?? GroupE2eeService.instance)
      .checkLocalEd25519IdentityState(userId: uid);
  if (xState == LocalIdentityStorageState.error ||
      edState == LocalIdentityStorageState.error) {
    slate.markOnboardingArmed(uid);
    return NewDeviceOnboardingDecision.storageErrorBlocked;
  }
  // C26: keputusan durabel diperiksa SEBELUM pending — pending warisan
  // tidak pernah mendahului keputusan fresh/completed/notNeeded.
  final durableDecision = await slate.readDecision(uid);
  if (durableDecision != null) {
    slate.clearOnboardingArmed(uid);
    await slate.clearRegistrationIntent();
    await slate.clearOAuthIntent();
    return NewDeviceOnboardingDecision.notNeeded;
  }
  if (await slate.hasPendingCleanSlate(uid)) {
    slate.markOnboardingArmed(uid);
    return NewDeviceOnboardingDecision.showOnboarding;
  }
  // C26: record v2 korup tanpa bukti warisan v1 = ambigu manual,
  // bukan bersih diam-diam — bahkan bila identitas lokal ada dan
  // sebelum pembuktian fresh otomatis apa pun.
  if (await slate.hasCorruptAmbiguousState(uid)) {
    slate.markOnboardingArmed(uid);
    return NewDeviceOnboardingDecision.needsManualChoice;
  }
  final identityPresent = xState == LocalIdentityStorageState.present &&
      edState == LocalIdentityStorageState.present;
  if (identityPresent) return NewDeviceOnboardingDecision.notNeeded;
  slate.markOnboardingArmed(uid);
  final profile = authState.profile;
  final proof = await slate.proveAccountFreshness(
    userId: uid,
    email: authState.user?.email,
    accountCreatedAtUtc:
        DateTime.tryParse(authState.user?.createdAt ?? '')?.toUtc(),
    hasUsername: profile?.hasUsername ?? false,
    hasServerKeys: (profile?.e2eePublicKey?.isNotEmpty ?? false) ||
        (profile?.ed25519IdentityKey?.isNotEmpty ?? false),
    newDeviceLogin: authState.newDeviceLogin,
  );
  if (proof == CleanSlateAccountProof.provenFresh) {
    final ok = await slate.writeDecision(
      userId: uid,
      decision: CleanSlateDecision.freshRegistration,
    );
    if (!ok) return NewDeviceOnboardingDecision.decisionWriteBlocked;
    await slate.clearRegistrationIntent();
    await slate.clearOAuthIntent();
    return NewDeviceOnboardingDecision.notNeeded;
  }
  if (fetchServerTimeStrict == null) {
    return NewDeviceOnboardingDecision.pendingCutoffBlocked;
  }
  final cutoff = await slate.ensurePendingCutoff(
    userId: uid,
    fetchServerTimeStrict: fetchServerTimeStrict,
  );
  if (cutoff == null) {
    return NewDeviceOnboardingDecision.pendingCutoffBlocked;
  }
  if (proof == CleanSlateAccountProof.ambiguous) {
    return NewDeviceOnboardingDecision.needsManualChoice;
  }
  return NewDeviceOnboardingDecision.showOnboarding;
}

/// Layar informasi & panduan alur perangkat baru (clean slate privat & grup).
class NewDeviceOnboardingScreen extends ConsumerStatefulWidget {
  final Future<CleanSlateResult> Function(WidgetRef ref)?
      executeCleanSlateOverride;
  final bool manualChoice;

  const NewDeviceOnboardingScreen({
    super.key,
    this.executeCleanSlateOverride,
    this.manualChoice = false,
  });

  @override
  ConsumerState<NewDeviceOnboardingScreen> createState() =>
      _NewDeviceOnboardingScreenState();
}

class _NewDeviceOnboardingScreenState
    extends ConsumerState<NewDeviceOnboardingScreen> {
  bool _isPreparing = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    final authState = ref.read(authProvider);
    final uid = authState.user?.id;
    if (uid != null && uid.isNotEmpty && !authState.isGuestActive) {
      NewDeviceCleanSlateService.instance.markOnboardingArmed(uid);
    }
  }

  Future<void> _chooseFreshAccountAndContinue() async {
    if (_isPreparing) return;
    setState(() {
      _isPreparing = true;
      _errorMessage = null;
    });
    final authState = ref.read(authProvider);
    final uid = authState.user?.id;
    if (uid == null || uid.isEmpty) return;
    final slate = NewDeviceCleanSlateService.instance;
    final ok = await slate.writeDecision(
      userId: uid,
      decision: CleanSlateDecision.freshRegistration,
    );
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _isPreparing = false;
        _errorMessage =
            'Status akun baru belum tersimpan di perangkat. Coba lagi.';
      });
      return;
    }
    // writeDecision di atas menghapus pending dalam tulis atomik yang
    // sama (C26) — tidak ada clearPending terpisah yang hasilnya bisa
    // diabaikan / jendela kill antar-tulis.
    await slate.clearRegistrationIntent();
    await slate.clearOAuthIntent();
    slate.clearOnboardingArmed(uid);
    await _prepareAndGoHome(heldRoomCount: 0);
  }

  Future<void> _prepareAndGoHome({required int heldRoomCount}) async {
    final authState = ref.read(authProvider);
    final uid = authState.user?.id;
    final sessionTeardownConfirmed =
        await MasterSessionBootstrap.prepareSession(
      ref,
      // Ikut sesi aktif: pintu ini tidak boleh menyiapkan sesi
      // master (slot vault terbuka) untuk sesi guest (C6).
      isDecoy: authState.isGuestActive,
      isDuress: false,
      reloadLocalRooms: true,
      triggerPurge: false,
    );
    if (!mounted) return;
    if (!sessionTeardownConfirmed) {
      setState(() {
        _isPreparing = false;
        _errorMessage = 'Sesi belum dapat dibuka. Coba lagi.';
      });
      return;
    }
    final autoLock = ref.read(autoLockControllerProvider);
    autoLock.markAppUnlocked(ref: ref);
    if (!authState.isGuestActive && uid != null && uid.isNotEmpty) {
      unawaited(
        MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
          userId: uid,
          isGuestMode: false,
          hiddenRoomIds: ref.read(hiddenRoomIdsProvider),
          chatRepository: ref.read(chatRepositoryProvider),
          isStillUnlocked: () => !autoLock.isLockScreenActive,
        ),
      );
    }
    try {
      unawaited(
        ref
            .read(chatRoomsProvider.notifier)
            .reloadFromLocalCache(syncRemoteInBackground: true),
      );
    } catch (_) {}
    if (heldRoomCount > 0) {
      MekaarSnackbar.info(
        context,
        'Sebagian riwayat tetap dipertahankan karena penahanan hukum aktif.',
      );
    }
    if (authState.needsUsername) {
      Navigator.pushReplacementNamed(context, AppRoutes.setUsername);
    } else if (DeepLinkService.consumePendingPasswordRecovery()) {
      Navigator.pushReplacementNamed(context, AppRoutes.newPassword);
    } else {
      final pendingRoutes = autoLock.consumePendingRoutes();
      Navigator.pushReplacementNamed(context, AppRoutes.home);
      if (pendingRoutes.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          for (final route in pendingRoutes) {
            handleNotificationRoute(route, bypassLockCheck: true);
          }
        });
      }
    }
  }

  Future<void> _acknowledgeAndContinue() async {
    if (_isPreparing) return;
    setState(() {
      _isPreparing = true;
      _errorMessage = null;
    });
    final result =
        await (widget.executeCleanSlateOverride?.call(ref) ??
            NewDeviceCleanSlateService.instance.executeForActiveMaster(ref));
    if (!mounted) return;
    if (!result.completed) {
      setState(() {
        _isPreparing = false;
        _errorMessage =
            result.errorMessage ??
            'Gagal menyiapkan perangkat baru. Periksa koneksi Anda lalu coba lagi.';
      });
      return;
    }
    await _prepareAndGoHome(heldRoomCount: result.heldRoomCount);
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);

    return PopScope(
      canPop: false,
      child: MekaarScaffold(
        flat: true,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(MekaarSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: MekaarSpacing.md),
                Center(
                  child: Container(
                    width: 68,
                    height: 68,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: MekaarColors.primaryOf(
                        context,
                      ).withValues(alpha: 0.12),
                    ),
                    child: Icon(
                      SolarIconsBold.shieldKeyhole,
                      size: 34,
                      color: MekaarColors.primaryOf(context),
                    ),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.md),
                Text(
                  widget.manualChoice
                      ? 'Akun Baru atau Perangkat Baru?'
                      : 'Perangkat Baru Terdeteksi',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.headingLG.copyWith(
                    color: textPrimary,
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  widget.manualChoice
                      ? 'Kami belum dapat membuktikan otomatis apakah ini akun yang baru dibuat atau akun lama di perangkat baru. Riwayat Anda belum dihapus dan belum dilewatkan — pilih yang benar.'
                      : 'Demi keamanan, kunci identitas enkripsi dan tanda ruang tersembunyi hanya tersimpan di masing-masing perangkat.',
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(color: textSecondary),
                ),
                const SizedBox(height: MekaarSpacing.lg),
                Expanded(
                  child: ListView(
                    children: [
                      _GuideCard(
                        icon: SolarIconsBold.keyMinimalisticSquare,
                        iconColor: MekaarColors.primaryOf(context),
                        title: 'Riwayat Lama Dibersihkan di Perangkat Ini',
                        description:
                            'Perangkat ini membuat kunci identitas baru secara lokal. Riwayat obrolan privat dan grup sebelum ini dibersihkan dari tampilan perangkat ini agar tidak tampil rusak.',
                      ),
                      const SizedBox(height: MekaarSpacing.sm),
                      _GuideCard(
                        icon: SolarIconsBold.eyeClosed,
                        iconColor: MekaarColors.warnAmber,
                        title: 'Tandai Ulang Kontak Tersembunyi',
                        description:
                            'Penandaan ruang tersembunyi dari perangkat lama tidak terbawa ke perangkat ini. Buka daftar kontak dan tandai ulang kontak sensitif sebelum membagikan PIN kedua kepada orang lain.',
                      ),
                      const SizedBox(height: MekaarSpacing.sm),
                      _GuideCard(
                        icon: SolarIconsBold.bellBing,
                        iconColor: MekaarColors.guardianTeal,
                        title: 'Pemberitahuan Perubahan Kunci',
                        description:
                            'Kontak Anda akan melihat banner bahwa kunci keamanan Anda telah berubah dan status kepercayaan perlu diverifikasi ulang.',
                      ),
                    ],
                  ),
                ),
                if (_errorMessage != null) ...[
                  const SizedBox(height: MekaarSpacing.sm),
                  CustomCard(
                    key: const ValueKey('new_device_clean_slate_error'),
                    color: MekaarColors.errorTextOf(
                      context,
                    ).withValues(alpha: 0.10),
                    border: Border.all(
                      color: MekaarColors.errorTextOf(
                        context,
                      ).withValues(alpha: 0.35),
                      width: 1,
                    ),
                    padding: const EdgeInsets.all(MekaarSpacing.sm),
                    child: Text(
                      _errorMessage!,
                      style: MekaarTypography.bodySM.copyWith(
                        color: textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
                const SizedBox(height: MekaarSpacing.md),
                if (widget.manualChoice) ...[
                  OutlinedButton(
                    key: const ValueKey('manual_fresh_account_button'),
                    onPressed: _isPreparing
                        ? null
                        : _chooseFreshAccountAndContinue,
                    child: const Text('Ini Akun Baru, Lanjutkan'),
                  ),
                  const SizedBox(height: MekaarSpacing.sm),
                ],
                ElevatedButton(
                  key: const ValueKey('new_device_continue_button'),
                  onPressed: _isPreparing ? null : _acknowledgeAndContinue,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: MekaarColors.primaryOf(context),
                    foregroundColor: MekaarColors.textOnBlue,
                    padding: const EdgeInsets.symmetric(
                      vertical: MekaarSpacing.md,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.md),
                    ),
                  ),
                  child: _isPreparing
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text(
                          _errorMessage != null
                              ? 'Coba Lagi'
                              : widget.manualChoice
                              ? 'Perangkat Baru Akun Lama, Bersihkan Riwayat Lama'
                              : 'Saya Mengerti, Lanjutkan',
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GuideCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String description;

  const _GuideCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.description,
  });

  @override
  Widget build(BuildContext context) {
    return CustomCard(
      padding: const EdgeInsets.all(MekaarSpacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(MekaarSpacing.sm),
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: iconColor, size: 22),
          ),
          const SizedBox(width: MekaarSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: MekaarTypography.bodyMD.copyWith(
                    fontWeight: FontWeight.bold,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Text(
                  description,
                  style: MekaarTypography.bodySM.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
