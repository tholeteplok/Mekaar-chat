import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../services/group_key_recovery_coordinator.dart';

/// Bottom sheet terpusat untuk verifikasi satu ketuk kunci anggota grup v1
/// dan pemulihan sender state karantina.
class GroupKeyRecoverySheet extends ConsumerStatefulWidget {
  final String groupId;
  final String ownerUserId;
  final String memberUserId;
  final String memberDisplayName;
  final String x25519Fingerprint;
  final String ed25519Fingerprint;
  final ChatRepository chatRepository;
  final GroupKeyRecoveryCoordinator? coordinator;
  final int? preferredKeyId;

  const GroupKeyRecoverySheet({
    super.key,
    required this.groupId,
    required this.ownerUserId,
    required this.memberUserId,
    required this.memberDisplayName,
    required this.x25519Fingerprint,
    required this.ed25519Fingerprint,
    required this.chatRepository,
    this.coordinator,
    this.preferredKeyId,
  });

  /// Menampilkan sheet verifikasi & pemulihan satu ketuk menggunakan
  /// [MekaarBottomSheet.show] (tanpa pembungkus ganda).
  static Future<GroupKeyRecoveryResult?> show(
    BuildContext context, {
    required String groupId,
    required String ownerUserId,
    required String memberUserId,
    required String memberDisplayName,
    required String x25519Fingerprint,
    required String ed25519Fingerprint,
    required ChatRepository chatRepository,
    GroupKeyRecoveryCoordinator? coordinator,
    int? preferredKeyId,
  }) {
    return MekaarBottomSheet.show<GroupKeyRecoveryResult>(
      context: context,
      title: 'Verifikasi Kunci Anggota',
      builder: (_) => GroupKeyRecoverySheet(
        groupId: groupId,
        ownerUserId: ownerUserId,
        memberUserId: memberUserId,
        memberDisplayName: memberDisplayName,
        x25519Fingerprint: x25519Fingerprint,
        ed25519Fingerprint: ed25519Fingerprint,
        chatRepository: chatRepository,
        coordinator: coordinator,
        preferredKeyId: preferredKeyId,
      ),
    );
  }

  @override
  ConsumerState<GroupKeyRecoverySheet> createState() =>
      _GroupKeyRecoverySheetState();
}

class _GroupKeyRecoverySheetState extends ConsumerState<GroupKeyRecoverySheet> {
  late String _xFp;
  late String _edFp;
  bool _isSubmitting = false;
  String? _inlineNotice;

  @override
  void initState() {
    super.initState();
    _xFp = widget.x25519Fingerprint;
    _edFp = widget.ed25519Fingerprint;
  }

  Future<void> _copyFingerprint(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) {
      MekaarSnackbar.info(context, 'Sidik jari $label disalin.');
    }
  }

  Future<void> _onConfirmVerifyAndRecover() async {
    if (_isSubmitting) return;
    setState(() {
      _isSubmitting = true;
      _inlineNotice = null;
    });

    final coord = widget.coordinator ?? GroupKeyRecoveryCoordinator.instance;
    final GroupKeyRecoveryResult result;
    try {
      result = await coord.verifyAndRecoverGroupMember(
        groupId: widget.groupId,
        ownerUserId: widget.ownerUserId,
        memberUserId: widget.memberUserId,
        displayedX25519Fingerprint: _xFp,
        displayedEd25519Fingerprint: _edFp,
        chatRepository: widget.chatRepository,
        preferredKeyId: widget.preferredKeyId,
        // C19: sheet di sesi kedua (guest) memulihkan grup terlihat ini
        // tanpa menandai trust global (vault tidak terlihat di sesi ini).
        suppressTrustMark: ref.read(authProvider).isGuestActive,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineNotice =
            'Gagal memverifikasi kunci ${widget.memberDisplayName}. '
            'Periksa koneksi atau penyimpanan lalu coba lagi.';
      });
      return;
    }

    if (!mounted) return;
    if (result.status == GroupKeyRecoveryStatus.fingerprintChangedMidFlight) {
      setState(() {
        _isSubmitting = false;
        _xFp = result.refreshedX25519Fingerprint ?? _xFp;
        _edFp = result.refreshedEd25519Fingerprint ?? _edFp;
        _inlineNotice =
            'Sidik jari ${widget.memberDisplayName} berubah lagi saat halaman ini terbuka. '
            'Sidik jari di bawah sudah diperbarui — silakan cocokkan ulang.';
      });
      return;
    }

    if (result.status == GroupKeyRecoveryStatus.failed) {
      setState(() {
        _isSubmitting = false;
        _inlineNotice = result.errorMessage ??
            'Gagal memverifikasi kunci ${widget.memberDisplayName}. Silakan coba lagi.';
      });
      return;
    }

    Navigator.of(context).pop(result);
  }

  Widget _buildFingerprintBlock({
    required BuildContext context,
    required String label,
    required String value,
  }) {
    final displayValue = value.isEmpty ? 'Tidak tersedia' : value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: MekaarTypography.caption.copyWith(
                  fontWeight: FontWeight.w700,
                  color: MekaarColors.textSecondaryOf(context),
                ),
              ),
            ),
            if (value.isNotEmpty)
              IconButton(
                icon: Icon(
                  SolarIconsOutline.copy,
                  size: 18,
                  color: MekaarColors.textMutedOf(context),
                ),
                tooltip: 'Salin $label',
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                onPressed: () => _copyFingerprint(label, value),
              ),
          ],
        ),
        Text(
          displayValue,
          style: MekaarTypography.bodySM.copyWith(
            fontFamily: 'monospace',
            letterSpacing: 0.6,
            color: MekaarColors.textPrimaryOf(context),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Kunci keamanan ${widget.memberDisplayName} berubah. Pesan barunya belum dapat '
          'dibaca sampai Anda mencocokkan sidik jari di bawah ini.',
          style: MekaarTypography.bodySM.copyWith(
            color: MekaarColors.textSecondaryOf(context),
          ),
        ),
        if (ref.watch(authProvider).isGuestActive) ...[
          const SizedBox(height: MekaarSpacing.sm),
          Text(
            'Pemulihan berlaku untuk grup ini. Verifikasi kunci penuh '
            'dilakukan di sesi utama.',
            style: MekaarTypography.caption.copyWith(
              fontWeight: FontWeight.w600,
              color: MekaarColors.textSecondaryOf(context),
            ),
          ),
        ],
        if (_inlineNotice != null) ...[
          const SizedBox(height: MekaarSpacing.sm),
          CustomCard(
            color: MekaarColors.warnAmber.withValues(alpha: 0.14),
            padding: const EdgeInsets.all(MekaarSpacing.sm),
            child: Text(
              _inlineNotice!,
              style: MekaarTypography.caption.copyWith(
                fontWeight: FontWeight.w600,
                color: MekaarColors.textPrimaryOf(context),
              ),
            ),
          ),
        ],
        const SizedBox(height: MekaarSpacing.md),
        CustomCard(
          padding: const EdgeInsets.all(MekaarSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildFingerprintBlock(
                context: context,
                label: 'Sidik Jari X25519',
                value: _xFp,
              ),
              const SizedBox(height: MekaarSpacing.sm),
              _buildFingerprintBlock(
                context: context,
                label: 'Sidik Jari Ed25519 (Grup)',
                value: _edFp,
              ),
            ],
          ),
        ),
        const SizedBox(height: MekaarSpacing.md),
        SizedBox(
          height: 48,
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: MekaarColors.guardianTeal,
              foregroundColor: Colors.white,
            ),
            onPressed: _isSubmitting ? null : _onConfirmVerifyAndRecover,
            child: _isSubmitting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('Sudah cocok — verifikasi & pulihkan'),
          ),
        ),
        const SizedBox(height: MekaarSpacing.xs),
        SizedBox(
          height: 48,
          child: TextButton(
            onPressed:
                _isSubmitting ? null : () => Navigator.of(context).pop(null),
            child: Text(
              'Nanti',
              style: TextStyle(color: MekaarColors.textMutedOf(context)),
            ),
          ),
        ),
      ],
    );
  }
}
