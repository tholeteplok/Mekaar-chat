import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/pseudo_pending_request_store.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/chat_request_model.dart';
import '../../../data/models/group_invitation_model.dart';
import '../../../data/repositories/chat_request_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/chat_provider.dart';

export '../../../data/repositories/chat_request_repository.dart'
    show pendingGroupInvitationsProvider;

/// Data gabungan bagian Masuk dan Terkirim pada layar Permintaan Chat.
class ChatRequestsOverview {
  final List<ChatRequest> incoming;
  final List<ChatRequest> outgoing;
  final List<GroupInvitation> groupInvitations;

  const ChatRequestsOverview({
    required this.incoming,
    required this.outgoing,
    this.groupInvitations = const <GroupInvitation>[],
  });

  static const ChatRequestsOverview empty = ChatRequestsOverview(
    incoming: <ChatRequest>[],
    outgoing: <ChatRequest>[],
    groupInvitations: <GroupInvitation>[],
  );
}

final incomingRequestsProvider =
    FutureProvider.autoDispose<List<ChatRequest>>((ref) async {
      final repo = ref.watch(chatRequestRepositoryProvider);
      ref.watch(authProvider.select((s) => s.user?.id));
      return repo.fetchIncomingRequests();
    });

final outgoingRealRequestsProvider =
    FutureProvider.autoDispose<List<ChatRequest>>((ref) async {
      final repo = ref.watch(chatRequestRepositoryProvider);
      ref.watch(authProvider.select((s) => s.user?.id));
      return repo.fetchOutgoingRequests();
    });

final chatRequestsOverviewProvider =
    FutureProvider.autoDispose<ChatRequestsOverview>((ref) async {
      final gate = ref.watch(sessionVisibilityGateProvider);
      if (gate.isDuress) {
        return ChatRequestsOverview.empty;
      }

      final pseudoStore = ref.watch(pseudoPendingRequestStoreProvider);
      final authUserId = ref.watch(authProvider.select((s) => s.user?.id));
      final supabaseUserId = ref.watch(supabaseServiceProvider).currentUserId;
      final currentUserId = authUserId ?? supabaseUserId;

      if (!gate.isGuest) {
        await ref
            .read(chatRequestCoordinationServiceProvider)
            .promoteEligiblePseudoRequests();
      }

      final rawIncoming = await ref.watch(incomingRequestsProvider.future);
      final rawOutgoingReal = await ref.watch(
        outgoingRealRequestsProvider.future,
      );
      final rawGroupInvitations = await ref.watch(
        pendingGroupInvitationsProvider.future,
      );
      final pseudoOutgoing =
          (currentUserId == null || currentUserId.isEmpty)
              ? const <ChatRequest>[]
              : await pseudoStore.listActive(senderId: currentUserId);

      final incoming = gate.filterChatRequests(rawIncoming);
      final realOutgoing = gate.filterChatRequests(rawOutgoingReal);
      final groupInvitations = gate.filterGroupInvitations(rawGroupInvitations);
      final outgoing = <ChatRequest>[...realOutgoing, ...pseudoOutgoing]
        ..sort((a, b) => b.createdAt.toUtc().compareTo(a.createdAt.toUtc()));

      return ChatRequestsOverview(
        incoming: incoming,
        outgoing: outgoing,
        groupInvitations: groupInvitations,
      );
    });

void _refreshChatRequests(WidgetRef ref) {
  ref.invalidate(incomingRequestsProvider);
  ref.invalidate(outgoingRealRequestsProvider);
  ref.invalidate(pendingGroupInvitationsProvider);
  ref.invalidate(chatRequestsOverviewProvider);
  ref.invalidate(pendingRequestsCountStreamProvider);
}

/// Layar Daftar Permintaan Chat (Masuk & Terkirim)
class ChatRequestsScreen extends ConsumerWidget {
  const ChatRequestsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final overviewAsync = ref.watch(chatRequestsOverviewProvider);

    return MekaarScaffold(
      appBar: const MekaarTopBar(title: 'Permintaan Chat'),
      body: RefreshIndicator(
        onRefresh: () async {
          _refreshChatRequests(ref);
          await ref.read(chatRequestsOverviewProvider.future);
        },
        child: overviewAsync.when(
          data: (overview) {
            final incoming = overview.incoming;
            final outgoing = overview.outgoing;
            final groupInvitations = overview.groupInvitations;

            if (incoming.isEmpty &&
                outgoing.isEmpty &&
                groupInvitations.isEmpty) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: const [
                  SizedBox(height: 80),
                  MekaarStateView(
                    pose: MikaPose.sleep,
                    title: 'Tidak Ada Permintaan',
                    message: 'Semua pesan masuk dari pengirim terverifikasi.',
                    illustrationSize: 100,
                    semanticLabel: 'Daftar permintaan chat kosong',
                  ),
                ],
              );
            }

            final items = <Widget>[];
            if (groupInvitations.isNotEmpty) {
              items.add(const _SectionHeader(title: 'Undangan Grup'));
              for (var i = 0; i < groupInvitations.length; i++) {
                items.add(_GroupInvitationCard(invitation: groupInvitations[i]));
                if (i < groupInvitations.length - 1 ||
                    incoming.isNotEmpty ||
                    outgoing.isNotEmpty) {
                  items.add(const _RequestDivider());
                }
              }
            }
            if (incoming.isNotEmpty) {
              items.add(const _SectionHeader(title: 'Masuk'));
              for (var i = 0; i < incoming.length; i++) {
                items.add(_RequestCard(request: incoming[i]));
                if (i < incoming.length - 1 || outgoing.isNotEmpty) {
                  items.add(const _RequestDivider());
                }
              }
            }

            if (outgoing.isNotEmpty) {
              items.add(const _SectionHeader(title: 'Terkirim'));
              for (var i = 0; i < outgoing.length; i++) {
                items.add(_OutgoingRequestCard(request: outgoing[i]));
                if (i < outgoing.length - 1) {
                  items.add(const _RequestDivider());
                }
              }
            }

            return ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.only(top: 8, bottom: 24),
              children: items,
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (err, _) => ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              const SizedBox(height: 80),
              MekaarStateView(
                pose: ErrorResolver.resolvePose(err),
                title: 'Gagal Memuat Permintaan',
                message: ErrorResolver.resolve(err),
                actionLabel: 'Coba Lagi',
                onAction: () => _refreshChatRequests(ref),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupInvitationCard extends ConsumerStatefulWidget {
  final GroupInvitation invitation;

  const _GroupInvitationCard({required this.invitation});

  @override
  ConsumerState<_GroupInvitationCard> createState() =>
      _GroupInvitationCardState();
}

class _GroupInvitationCardState extends ConsumerState<_GroupInvitationCard> {
  bool _isProcessing = false;

  Future<void> _accept() async {
    if (_isProcessing) return;
    setState(() => _isProcessing = true);
    try {
      await ref
          .read(chatRequestRepositoryProvider)
          .acceptGroupInvitation(widget.invitation.id);
      _refreshChatRequests(ref);
      ref.invalidate(chatRoomsProvider);
      if (mounted) {
        MekaarSnackbar.success(
          context,
          'Berhasil bergabung ke ${widget.invitation.groupName}',
        );
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, ErrorResolver.resolve(e));
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _reject() async {
    if (_isProcessing) return;
    setState(() => _isProcessing = true);
    try {
      await ref
          .read(chatRequestRepositoryProvider)
          .rejectGroupInvitation(widget.invitation.id);
      _refreshChatRequests(ref);
      if (mounted) {
        MekaarSnackbar.info(context, 'Undangan grup ditolak.');
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, ErrorResolver.resolve(e));
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final inv = widget.invitation;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.md,
        vertical: MekaarSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Avatar(
            size: MekaarSizes.avatarMd,
            imageUrl: inv.groupAvatarUrl,
            initial: inv.groupName.isNotEmpty
                ? inv.groupName[0].toUpperCase()
                : 'G',
          ),
          const SizedBox(width: MekaarSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  inv.groupName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: MekaarColors.textPrimaryOf(context),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Undangan grup dari ${inv.inviterName}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
                const SizedBox(height: MekaarSpacing.xs),
                Row(
                  children: [
                    ElevatedButton(
                      onPressed: _isProcessing ? null : _accept,
                      child: const Text('Terima'),
                    ),
                    const SizedBox(width: MekaarSpacing.xs),
                    TextButton(
                      onPressed: _isProcessing ? null : _reject,
                      child: const Text('Tolak'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.bold,
          letterSpacing: 0.4,
          color: MekaarColors.textSecondaryOf(context),
        ),
      ),
    );
  }
}

class _RequestDivider extends StatelessWidget {
  const _RequestDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: 0.8,
      indent: 72,
      endIndent: 0,
      color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
    );
  }
}

class _RequestCard extends ConsumerStatefulWidget {
  final ChatRequest request;

  const _RequestCard({required this.request});

  @override
  ConsumerState<_RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends ConsumerState<_RequestCard> {
  bool _isProcessing = false;

  @override
  Widget build(BuildContext context) {
    final req = widget.request;
    final username =
        (req.senderUsername != null && req.senderUsername!.trim().isNotEmpty)
            ? req.senderUsername!
            : 'Pengguna Mekaar';
    final note = req.invitationNote.trim().isNotEmpty
        ? req.invitationNote.trim()
        : 'Ingin terhubung dan memulai obrolan dengan Anda.';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Pengirim
          Row(
            children: [
              Avatar(
                imageUrl: req.senderAvatarUrl,
                initial: username.isNotEmpty ? username[0].toUpperCase() : '?',
                size: 40,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      username,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: MekaarColors.textPrimaryOf(context),
                      ),
                    ),
                    Text(
                      'Ingin terhubung via Username',
                      style: TextStyle(
                        fontSize: 11,
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Keterangan Undangan Wajib
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context).withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'KETERANGAN UNDANGAN:',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: MekaarColors.accentOf(context),
                    letterSpacing: 0.8,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  note,
                  style: TextStyle(
                    fontSize: 13,
                    color: MekaarColors.textPrimaryOf(context),
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // 3 Opsi Aksi Terpisah
          _isProcessing
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  children: [
                    // 1. Tombol TERIMA (Hijau/Teal)
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ElevatedButton.icon(
                        onPressed: _handleAccept,
                        icon: const Icon(
                          SolarIconsOutline.checkCircle,
                          size: 18,
                        ),
                        label: const Text('Terima Undangan'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: MekaarColors.accentOf(context),
                          foregroundColor: MekaarColors.textOnBlue,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        // 2. Tombol TOLAK (Saat Ragu)
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _handleReject,
                            icon: const Icon(
                              SolarIconsOutline.closeCircle,
                              size: 16,
                            ),
                            label: const Text('Tolak'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: MekaarColors.textSecondaryOf(
                                context,
                              ),
                              side: BorderSide(
                                color: Theme.of(context).dividerColor,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(
                                  MekaarRadius.sm,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        // 3. Tombol TOLAK & BLOKIR (Saat Yakin)
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _handleRejectAndBlock,
                            icon: const Icon(
                              SolarIconsOutline.forbiddenCircle,
                              size: 16,
                              color: MekaarColors.sosRed,
                            ),
                            label: const Text(
                              'Tolak & Blokir',
                              style: TextStyle(
                                color: MekaarColors.sosRed,
                                fontSize: 12,
                              ),
                            ),
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: MekaarColors.sosRed),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(
                                  MekaarRadius.sm,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
        ],
      ),
    );
  }

  Future<void> _handleAccept() async {
    setState(() => _isProcessing = true);
    try {
      await ref
          .read(chatRequestRepositoryProvider)
          .acceptRequest(widget.request.id);
      _refreshChatRequests(ref);
      unawaited(
        ref.read(userContactsProvider.notifier).refreshContacts(
              forceLoading: false,
            ),
      );
      unawaited(
        ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
      );
      if (!mounted) return;
      MekaarSnackbar.success(context, 'Undangan chat disetujui!');
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal menyetujui: ${ErrorResolver.resolve(e)}',
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _handleReject() async {
    setState(() => _isProcessing = true);
    try {
      await ref
          .read(chatRequestRepositoryProvider)
          .rejectRequest(widget.request.id);
      _refreshChatRequests(ref);
      if (!mounted) return;
      MekaarSnackbar.info(context, 'Undangan chat ditolak.');
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal menolak: ${ErrorResolver.resolve(e)}',
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _handleRejectAndBlock() async {
    setState(() => _isProcessing = true);
    try {
      await ref.read(chatRequestRepositoryProvider).rejectAndBlockRequest(
        widget.request.id,
        widget.request.senderId,
      );
      _refreshChatRequests(ref);
      if (!mounted) return;
      MekaarSnackbar.warning(
        context,
        'Undangan ditolak dan pengundang telah diblokir.',
      );
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal memproses: ${ErrorResolver.resolve(e)}',
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }
}

class _OutgoingRequestCard extends ConsumerStatefulWidget {
  final ChatRequest request;

  const _OutgoingRequestCard({required this.request});

  @override
  ConsumerState<_OutgoingRequestCard> createState() =>
      _OutgoingRequestCardState();
}

class _OutgoingRequestCardState extends ConsumerState<_OutgoingRequestCard> {
  bool _isProcessing = false;

  String get _cleanUsername {
    final raw = widget.request.receiverUsername?.trim() ?? '';
    if (raw.isEmpty) return 'Pengguna Mekaar';
    return raw.startsWith('@') ? raw.substring(1) : raw;
  }

  @override
  Widget build(BuildContext context) {
    final req = widget.request;
    final username = _cleanUsername;
    final note = req.invitationNote.trim().isNotEmpty
        ? req.invitationNote.trim()
        : 'Ingin terhubung dan memulai obrolan dengan Anda.';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Avatar(
                imageUrl: req.receiverAvatarUrl,
                initial: username.isNotEmpty ? username[0].toUpperCase() : '?',
                size: 40,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '@$username',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: MekaarColors.textPrimaryOf(context),
                      ),
                    ),
                    Text(
                      'Menunggu persetujuan',
                      style: TextStyle(
                        fontSize: 11,
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context).withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'KETERANGAN UNDANGAN:',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: MekaarColors.accentOf(context),
                    letterSpacing: 0.8,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  note,
                  style: TextStyle(
                    fontSize: 13,
                    color: MekaarColors.textPrimaryOf(context),
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _isProcessing
              ? const Center(child: CircularProgressIndicator())
              : SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed: _handleCancel,
                    icon: const Icon(SolarIconsOutline.closeCircle, size: 16),
                    label: const Text('Batal'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: MekaarColors.textSecondaryOf(context),
                      side: BorderSide(color: Theme.of(context).dividerColor),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(MekaarRadius.sm),
                      ),
                    ),
                  ),
                ),
        ],
      ),
    );
  }

  Future<void> _handleCancel() async {
    final username = _cleanUsername;
    final confirmed = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Batalkan permintaan?',
      message: 'Permintaan ke @$username akan dibatalkan.',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(
            'Ya, Batalkan',
            style: TextStyle(
              color: MekaarColors.errorTextOf(context),
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ],
    );

    if (confirmed != true || !mounted) return;

    setState(() => _isProcessing = true);
    try {
      final req = widget.request;
      if (req.isPseudo) {
        final authUserId = ref.read(authProvider).user?.id;
        final supabaseUserId = ref.read(supabaseServiceProvider).currentUserId;
        final currentUserId = authUserId ?? supabaseUserId;
        await ref
            .read(pseudoPendingRequestStoreProvider)
            .cancelPseudoPending(req.id, senderId: currentUserId);
      } else {
        await ref.read(chatRequestRepositoryProvider).cancelOutgoingRequest(
          req.id,
        );
      }
      _refreshChatRequests(ref);
      if (!mounted) return;
      MekaarSnackbar.success(context, 'Permintaan chat dibatalkan.');
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(
        context,
        'Gagal membatalkan permintaan: ${ErrorResolver.resolve(e)}',
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }
}
