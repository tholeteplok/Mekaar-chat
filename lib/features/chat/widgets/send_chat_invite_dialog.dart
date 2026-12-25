import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../data/repositories/chat_request_repository.dart';

class SendChatInviteDialog extends ConsumerStatefulWidget {
  final String receiverId;
  final String receiverUsername;
  final String? receiverAvatarUrl;

  const SendChatInviteDialog({
    super.key,
    required this.receiverId,
    required this.receiverUsername,
    this.receiverAvatarUrl,
  });

  static Future<bool?> show(
    BuildContext context, {
    required String receiverId,
    required String receiverUsername,
    String? receiverAvatarUrl,
  }) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (_) => SendChatInviteDialog(
        receiverId: receiverId,
        receiverUsername: receiverUsername,
        receiverAvatarUrl: receiverAvatarUrl,
      ),
    );
  }

  @override
  ConsumerState<SendChatInviteDialog> createState() =>
      _SendChatInviteDialogState();
}

class _SendChatInviteDialogState extends ConsumerState<SendChatInviteDialog> {
  final _noteController = TextEditingController();
  bool _isSending = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAlreadyAcceptedRelation();
    });
  }

  Future<void> _checkAlreadyAcceptedRelation() async {
    if (!mounted) return;
    final gate = ref.read(sessionVisibilityGateProvider);
    if (gate.isUserHiddenInSession(widget.receiverId)) return;
    final bool alreadyContact;
    try {
      alreadyContact = await ref
          .read(chatRequestRepositoryProvider)
          .hasAcceptedRelation(widget.receiverId);
    } catch (_) {
      return;
    }
    if (alreadyContact && mounted) {
      MekaarSnackbar.info(context, 'Sudah menjadi kontak');
      Navigator.pop(context, false);
    }
  }

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MekaarDialog(
      icon: Icon(SolarIconsOutline.shieldUser, color: MekaarColors.accentOf(context), size: 28),
      title: 'Kirim Permintaan Chat',
      message:
          'Pengguna @${widget.receiverUsername} mengaktifkan proteksi undangan. Harap isi keterangan perkenalan agar pengundang mengenali Anda.',
      actions: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _noteController,
              maxLines: 3,
              maxLength: 150,
              decoration: InputDecoration(
                hintText: 'Contoh: Halo, saya Budi kawan sekelas SMA...',
                errorText: _errorText,
              ),
              onChanged: (val) {
                if (val.trim().length >= 10 && _errorText != null) {
                  setState(() => _errorText = null);
                }
              },
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Batal'),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: _isSending ? null : _handleSend,
                  style: ElevatedButton.styleFrom(backgroundColor: MekaarColors.accentOf(context)),
                  child: Text(_isSending ? 'Kirim...' : 'Kirim Undangan'),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _handleSend() async {
    final note = _noteController.text.trim();
    if (note.length < 10) {
      setState(() {
        _errorText = 'Keterangan undangan wajib minimal 10 karakter';
      });
      return;
    }

    setState(() {
      _isSending = true;
      _errorText = null;
    });

    try {
      await ref
          .read(chatRequestCoordinationServiceProvider)
          .sendOrCreatePendingRequest(
            receiverId: widget.receiverId,
            invitationNote: note,
            receiverUsername: widget.receiverUsername,
            receiverAvatarUrl: widget.receiverAvatarUrl,
          );

      if (!mounted) return;
      Navigator.pop(context, true);
      MekaarSnackbar.success(
        context,
        'Permintaan chat terkirim ke @${widget.receiverUsername}. Menunggu persetujuan.',
      );
    } on AlreadyContactException {
      if (!mounted) return;
      MekaarSnackbar.info(context, 'Sudah menjadi kontak');
      Navigator.pop(context, false);
    } catch (e) {
      if (!mounted) return;
      if (ChatRequestCoordinationService.isAlreadyContactError(e)) {
        MekaarSnackbar.info(context, 'Sudah menjadi kontak');
        Navigator.pop(context, false);
        return;
      }
      MekaarSnackbar.error(
        context,
        'Gagal mengirim undangan: ${ErrorResolver.resolve(e)}',
      );
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }
}
