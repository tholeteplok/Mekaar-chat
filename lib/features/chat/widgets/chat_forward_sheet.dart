import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/models/message_model.dart';
import '../../../data/repositories/forwarding_protection_repository.dart';
import '../providers/chat_provider.dart';
import '../providers/forwarding_protection_provider.dart';

/// Bottom sheet tersentralisasi untuk meneruskan satu atau beberapa pesan ke
/// satu atau banyak ruang obrolan lain (multi-select tujuan dengan footer tetap).
class ChatForwardSheet {
  const ChatForwardSheet._();

  /// Menampilkan bottom sheet pemilihan obrolan tujuan untuk meneruskan pesan.
  static Future<void> show(
    BuildContext context, {
    required WidgetRef ref,
    required String currentRoomId,
    required List<Message> messages,
    VoidCallback? onForwardCompleted,
  }) async {
    final actions = ref.read(chatActionsProvider);
    final forwardableMsgs = messages
        .where((m) => actions.canForward(m, forwardingProtectionActive: false))
        .toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    if (forwardableMsgs.isEmpty) {
      if (context.mounted) {
        MekaarSnackbar.warning(
          context,
          'Pesan yang dipilih tidak dapat diteruskan.',
        );
      }
      return;
    }

    final rooms = ref.read(chatRoomsProvider).valueOrNull ?? [];
    final visibleRooms = ref.read(sessionVisibilityGateProvider).filterRooms(rooms);
    final targets = visibleRooms.where((r) => r['id'] != currentRoomId).toList();

    if (targets.isEmpty) {
      await MekaarBottomSheet.show(
        context: context,
        title: 'Teruskan ke',
        builder: (_) => const Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Tidak ada chat lain untuk meneruskan pesan.',
            textAlign: TextAlign.center,
          ),
        ),
      );
      return;
    }

    final dismissLocked = ValueNotifier<bool>(false);
    try {
      await MekaarBottomSheet.show<void>(
        context: context,
        title: 'Teruskan ke',
        scrollableBody: false,
        dismissLockedListenable: dismissLocked,
        builder: (_) => _ChatForwardMultiSelectBody(
          hostContext: context,
          ref: ref,
          actions: actions,
          currentRoomId: currentRoomId,
          targets: targets,
          forwardableMsgs: forwardableMsgs,
          dismissLocked: dismissLocked,
          onForwardCompleted: onForwardCompleted,
        ),
      );
    } finally {
      dismissLocked.dispose();
    }
  }
}

class _ChatForwardMultiSelectBody extends StatefulWidget {
  final BuildContext hostContext;
  final WidgetRef ref;
  final dynamic actions;
  final String currentRoomId;
  final List<Map<String, dynamic>> targets;
  final List<Message> forwardableMsgs;
  final ValueNotifier<bool> dismissLocked;
  final VoidCallback? onForwardCompleted;

  const _ChatForwardMultiSelectBody({
    required this.hostContext,
    required this.ref,
    required this.actions,
    required this.currentRoomId,
    required this.targets,
    required this.forwardableMsgs,
    required this.dismissLocked,
    this.onForwardCompleted,
  });

  @override
  State<_ChatForwardMultiSelectBody> createState() =>
      _ChatForwardMultiSelectBodyState();
}

class _ChatForwardMultiSelectBodyState
    extends State<_ChatForwardMultiSelectBody> {
  final Set<String> _selectedRoomIds = <String>{};
  bool _isSending = false;

  void _toggleRoom(String roomId) {
    if (_isSending || roomId.isEmpty) return;
    setState(() {
      if (_selectedRoomIds.contains(roomId)) {
        _selectedRoomIds.remove(roomId);
      } else {
        _selectedRoomIds.add(roomId);
      }
    });
  }

  Future<void> _submitForward() async {
    if (_isSending || _selectedRoomIds.isEmpty) return;

    setState(() => _isSending = true);
    widget.dismissLocked.value = true;

    try {
      // Verifikasi ulang filter proteksi penerusan secara segar sebelum loop kirim.
      RoomForwardingProtection? currentForwarding = widget.ref
          .read(roomForwardingProtectionProvider(widget.currentRoomId))
          .valueOrNull;
      if (currentForwarding == null) {
        try {
          currentForwarding = await widget.ref
              .read(
                roomForwardingProtectionProvider(widget.currentRoomId).future,
              )
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }

      if (currentForwarding?.effective ?? false) {
        widget.dismissLocked.value = false;
        if (mounted) {
          setState(() => _isSending = false);
          Navigator.of(context).pop();
        }
        if (widget.hostContext.mounted) {
          MekaarSnackbar.warning(
            widget.hostContext,
            'Penerusan pesan dibatasi di obrolan ini.',
          );
        }
        return;
      }

      // Snapshot urutan tujuan mengikuti urutan daftar tampil.
      final orderedSelected = widget.targets
          .where((r) => _selectedRoomIds.contains(r['id'] as String? ?? ''))
          .toList(growable: false);

      int succeededTargets = 0;
      int failedTargets = 0;
      int sentMessagesForSingleTarget = 0;
      String lastSucceededName = 'obrolan';

      for (final target in orderedSelected) {
        final targetId = target['id'] as String? ?? '';
        final targetName = target['name'] as String? ?? 'User';
        int sentToTarget = 0;

        for (final msg in widget.forwardableMsgs) {
          if (!widget.actions.canForward(
            msg,
            forwardingProtectionActive: false,
          )) {
            continue;
          }
          try {
            await widget.actions.forwardMessage(msg, targetId);
            sentToTarget++;
          } catch (_) {}
        }

        if (sentToTarget > 0) {
          succeededTargets++;
          sentMessagesForSingleTarget = sentToTarget;
          lastSucceededName = targetName;
        } else {
          failedTargets++;
        }
      }

      widget.dismissLocked.value = false;
      if (mounted) {
        setState(() => _isSending = false);
        Navigator.of(context).pop();
      }

      if (widget.hostContext.mounted) {
        if (succeededTargets > 0 &&
            failedTargets == 0 &&
            succeededTargets == 1) {
          MekaarSnackbar.success(
            widget.hostContext,
            widget.forwardableMsgs.length == 1
                ? 'Pesan diteruskan ke $lastSucceededName'
                : '$sentMessagesForSingleTarget pesan berhasil diteruskan ke $lastSucceededName',
          );
        } else if (succeededTargets > 1 && failedTargets == 0) {
          MekaarSnackbar.success(
            widget.hostContext,
            widget.forwardableMsgs.length == 1
                ? 'Pesan diteruskan ke $succeededTargets obrolan'
                : '${widget.forwardableMsgs.length} pesan diteruskan ke $succeededTargets obrolan',
          );
        } else if (succeededTargets > 0 && failedTargets > 0) {
          MekaarSnackbar.warning(
            widget.hostContext,
            'Teruskan ke $succeededTargets obrolan berhasil, $failedTargets gagal',
          );
        } else {
          MekaarSnackbar.error(
            widget.hostContext,
            'Gagal meneruskan pesan.',
          );
        }
      }

      if (succeededTargets > 0) {
        widget.onForwardCompleted?.call();
      }
    } finally {
      widget.dismissLocked.value = false;
      if (mounted && _isSending) {
        setState(() => _isSending = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedCount = _selectedRoomIds.length;
    final primaryColor = MekaarColors.primaryOf(context);
    final mutedColor = MekaarColors.textMutedOf(context);

    return PopScope(
      canPop: !_isSending,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: AbsorbPointer(
              absorbing: _isSending,
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: widget.targets.length,
                itemBuilder: (ctx, index) {
                  final room = widget.targets[index];
                  final roomId = room['id'] as String? ?? '';
                  final name = room['name'] as String? ?? 'User';
                  final avatar = room['avatar'] as String? ?? '';
                  final isSelected = _selectedRoomIds.contains(roomId);

                  return Semantics(
                    selected: isSelected,
                    button: true,
                    enabled: !_isSending,
                    label: name,
                    child: ListTile(
                      key: ValueKey('forward_target_$roomId'),
                      minTileHeight: 56,
                      enabled: !_isSending,
                      leading: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CircleAvatar(
                            backgroundColor: isSelected
                                ? primaryColor.withValues(alpha: 0.16)
                                : Theme.of(ctx)
                                    .colorScheme
                                    .surfaceContainerHighest,
                            child: Text(
                              avatar.isNotEmpty
                                  ? avatar
                                  : (name.isNotEmpty ? name[0] : 'U'),
                              style: TextStyle(
                                color: isSelected
                                    ? primaryColor
                                    : MekaarColors.textPrimaryOf(ctx),
                                fontWeight: isSelected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          if (isSelected)
                            Positioned(
                              right: -2,
                              bottom: -2,
                              child: Icon(
                                MekaarIcons.checkBold,
                                size: 18,
                                color: primaryColor,
                              ),
                            ),
                        ],
                      ),
                      title: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.bodyMD.copyWith(
                          color: MekaarColors.textPrimaryOf(ctx),
                          fontWeight:
                              isSelected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                      trailing: Icon(
                        isSelected
                            ? MekaarIcons.checkBold
                            : SolarIconsOutline.record,
                        color: isSelected ? primaryColor : mutedColor,
                        size: 22,
                      ),
                      onTap: () => _toggleRoom(roomId),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: MekaarSpacing.sm),
          Divider(
            height: 1,
            thickness: 1,
            color: MekaarColors.dividerOf(context).withValues(alpha: 0.5),
          ),
          const SizedBox(height: MekaarSpacing.sm),
          SizedBox(
            height: 48,
            child: FilledButton(
              key: const ValueKey('forward_submit_button'),
              style: FilledButton.styleFrom(
                backgroundColor: primaryColor,
                foregroundColor: Colors.white,
                disabledBackgroundColor:
                    MekaarColors.surface2Of(context),
                disabledForegroundColor: mutedColor,
              ),
              onPressed:
                  (_isSending || selectedCount == 0) ? null : _submitForward,
              child: _isSending
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: MekaarSpacing.sm),
                        Text('Meneruskan ke $selectedCount obrolan...'),
                      ],
                    )
                  : Text('Teruskan ke $selectedCount obrolan'),
            ),
          ),
        ],
      ),
    );
  }
}
