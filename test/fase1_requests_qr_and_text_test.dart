import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/pseudo_pending_request_store.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_invitation_listener.dart';
import 'package:mekaar_chat/features/chat/screens/contact_qr_scan_screen.dart';
import 'package:mekaar_chat/features/chat/screens/new_chat_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/send_chat_invite_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

class _MemoryKvAdapter implements PendingRequestKeyValueAdapter {
  final Map<String, String> _data = {};

  @override
  Future<void> delete(String key) async => _data.remove(key);

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async => _data[key] = value;
}

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
      : super(AuthRepository(SupabaseService())) {
    state = initial;
  }
}

class _StubContactsNotifier extends ContactsNotifier {
  final List<ContactItem> _initial;
  _StubContactsNotifier(this._initial, Ref ref)
      : super(ContactRepository(SupabaseService()), ref) {
    state = AsyncValue.data(_initial);
  }

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}
}

void main() {
  final now = DateTime.parse('2026-12-15T10:00:00Z');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Tugas 7 — Pencarian Sesi Aktif & Pending Semu', () {
    testWidgets('pencarian_guest_tidak_menampilkan_kontak_vault', (
      tester,
    ) async {
      final contacts = [
        ContactItem(
          id: 'c1',
          contactUserId: 'u-normal',
          username: 'andi_terlihat',
          displayName: 'Andi Terlihat',
          isVaulted: false,
          createdAt: now,
        ),
        ContactItem(
          id: 'c2',
          contactUserId: 'u-vault',
          username: 'rahasia_vault',
          displayName: 'Kontak Rahasia Vault',
          isVaulted: true,
          createdAt: now,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _StubAuthNotifier(
                AuthState(unlockMode: AuthUnlockMode.decoy, isPinSet: true),
              ),
            ),
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: true,
                isDuress: false,
                vaultedUserIds: {'u-vault'},
                vaultedRoomIds: {},
              ),
            ),
            userContactsProvider.overrideWith(
              (ref) => _StubContactsNotifier(contacts, ref),
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const NewChatScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Andi Terlihat'), findsOneWidget);
      expect(find.text('Kontak Rahasia Vault'), findsNothing);
    });

    test(
      'pending semu persisten, tolak duplikasi dengan pesan sama, dapat dibatalkan, & menjadi masuk sungguhan saat promosi',
      () async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final created = await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Halo, ini undangan obrolan pertama saya.',
          receiverUsername: 'rahasia_vault',
          now: now,
        );
        expect(created.isPending, isTrue);
        expect(await store.hasActivePendingFor('u-vault', now: now), isTrue);

        // Duplikasi ke penerima sama ditolak dengan pesan identik
        await expectLater(
          () => store.createPseudoPending(
            senderId: 'me',
            receiverId: 'u-vault',
            invitationNote: 'Permintaan kedua ke penerima yang sama.',
            now: now.add(const Duration(hours: 1)),
          ),
          throwsA(
            predicate<Object>(
              (e) => e.toString().contains(
                PseudoPendingRequestStore.duplicatePendingError,
              ),
            ),
          ),
        );

        // Dapat dibatalkan
        await store.cancelPseudoPending(created.id);
        expect(await store.hasActivePendingFor('u-vault', now: now), isFalse);

        // Dibuat ulang lalu dipromosikan menjadi permintaan sungguhan
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Undangan ulang sebelum 7 hari.',
          now: now,
        );
        var promotedCount = 0;
        final promoted = await store.promoteToReal(
          senderId: 'me',
          receiverId: 'u-vault',
          now: now.add(const Duration(days: 2)),
          onPromote: (pseudo) async {
            promotedCount++;
            return ChatRequest(
              id: 'real-1',
              senderId: pseudo.senderId,
              receiverId: pseudo.receiverId,
              invitationNote: pseudo.invitationNote,
              status: 'pending',
              createdAt: pseudo.createdAt,
              updatedAt: now.add(const Duration(days: 2)),
            );
          },
        );
        expect(promotedCount, 1);
        expect(promoted?.id, 'real-1');
        expect(
          await store.hasActivePendingFor(
            'u-vault',
            now: now.add(const Duration(days: 2)),
          ),
          isFalse,
        );
      },
    );

    testWidgets(
      'SendChatInviteDialog di guest membuat pending semu dengan teks sukses & duplikasi identik',
      (tester) async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: User(
                      id: 'me',
                      appMetadata: const {},
                      userMetadata: const {},
                      aud: 'authenticated',
                      createdAt: now.toIso8601String(),
                    ),
                  ),
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: false,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () => SendChatInviteDialog.show(
                      context,
                      receiverId: 'u-vault',
                      receiverUsername: 'rahasia_vault',
                    ),
                    child: const Text('Undang'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Undang'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byType(TextField),
          'Halo, mohon terima undangan obrolan ini.',
        );
        await tester.tap(find.text('Kirim Undangan'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.textContaining('Permintaan chat terkirim ke @rahasia_vault'),
          findsOneWidget,
        );
        expect(
          await store.hasActivePendingFor('u-vault', senderId: 'me'),
          isTrue,
        );
      },
    );
  });

  group('Tugas 8 — Kedaluwarsa 7 Hari Sungguhan & Semu', () {
    test(
      'pending_semu_kedaluwarsa_7_hari_sama_dengan_sungguhan',
      () async {
        final createdAt = DateTime.parse('2026-12-01T10:00:00Z');
        final beforeExpiry = DateTime.parse('2026-12-08T09:59:00Z');
        final atExpiry = DateTime.parse('2026-12-08T10:00:00Z');

        final realReq = ChatRequest(
          id: 'real-1',
          senderId: 'me',
          receiverId: 'u-visible',
          invitationNote: 'Undangan sungguhan.',
          status: 'pending',
          createdAt: createdAt,
          updatedAt: createdAt,
        );
        expect(realReq.isExpiredAt(now: beforeExpiry), isFalse);
        expect(realReq.isExpiredAt(now: atExpiry), isTrue);

        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Undangan semu untuk diuji.',
          now: createdAt,
        );

        expect(
          await store.hasActivePendingFor('u-vault', now: beforeExpiry),
          isTrue,
        );
        expect(
          await store.hasActivePendingFor('u-vault', now: atExpiry),
          isFalse,
        );
        expect(await store.listActive(now: atExpiry), isEmpty);
      },
    );
  });

  group('Tugas 9 — QR Kontak Vault di Guest', () {
    testWidgets(
      'qr_vault_pending_semu_bukan_dialog_atau_accepted',
      (tester) async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        var popCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: User(
                      id: 'me',
                      appMetadata: const {},
                      userMetadata: const {},
                      aud: 'authenticated',
                      createdAt: now.toIso8601String(),
                    ),
                  ),
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: false,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            body: Consumer(
                              builder: (context, ref, _) => Column(
                                children: [
                                  ElevatedButton(
                                    onPressed: () async {
                                      await ContactQrScanScreen
                                          .handleResolvedTargetScan(
                                        context,
                                        ref,
                                        targetUserId: 'u-vault',
                                        targetUsername: 'rahasia_vault',
                                      );
                                      popCount++;
                                    },
                                    child: const Text('Scan1'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('BukaScanner'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('BukaScanner'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Scan1'));
        await tester.pumpAndSettle();

        expect(popCount, 1);
        expect(find.text('Buka Kontak Tersembunyi'), findsNothing);
        expect(
          find.textContaining('Permintaan chat terkirim ke @rahasia_vault'),
          findsOneWidget,
        );
        final active = await store.listActive(senderId: 'me');
        expect(active, hasLength(1));
        expect(active.first.status, 'pending');
        expect(active.first.isAccepted, isFalse);
      },
    );
  });

  group('Tugas 10 — Missed-Call Vault di Guest', () {
    test('missed_call_vault_tanpa_banner_di_guest', () {
      const guestGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'r-vault'},
      );
      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'r-vault'},
      );
      const duressGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: true,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'r-vault'},
      );

      // Guest + kontak/room vault -> dibungkam tanpa banner
      expect(
        CallInvitationListener.shouldSuppressMissedCallNotification(
          gate: guestGate,
          roomId: 'r-vault',
          callerId: 'u-vault',
        ),
        isTrue,
      );
      // Guest + kontak terlihat -> tidak dibungkam
      expect(
        CallInvitationListener.shouldSuppressMissedCallNotification(
          gate: guestGate,
          roomId: 'r-visible',
          callerId: 'u-visible',
        ),
        isFalse,
      );
      // Master + kontak vault -> tetap mengikuti kebijakan penyamaran Master
      expect(
        CallInvitationListener.shouldSuppressMissedCallNotification(
          gate: masterGate,
          roomId: 'r-vault',
          callerId: 'u-vault',
        ),
        isFalse,
      );
      // Duress -> selalu dibungkam
      expect(
        CallInvitationListener.shouldSuppressMissedCallNotification(
          gate: duressGate,
          roomId: 'r-visible',
          callerId: 'u-visible',
        ),
        isTrue,
      );
    });
  });

  group('Tugas 12 — Teks Netral UI', () {
    test('new_chat, create_group, strings, dan settings bebas dari Mode Tamu & dialog tidak menyebut PIN lain', () {
      final files = [
        'lib/features/chat/screens/new_chat_screen.dart',
        'lib/features/chat/screens/create_group_select_members_screen.dart',
        'lib/core/constants/strings.dart',
        'lib/features/settings/screens/settings_screen.dart',
      ];
      for (final path in files) {
        final content = File(path).readAsStringSync();
        expect(content.contains('Mode Tamu'), isFalse, reason: 'Masih ada Mode Tamu di $path');
        expect(content.contains('PIN Tamu'), isFalse, reason: 'Masih ada PIN Tamu di $path');
        expect(content.contains('PIN Darurat'), isFalse, reason: 'Masih ada PIN Darurat di $path');
      }
      expect(MekaarCopy.pinManagementSubtitle.toLowerCase(), isNot(contains('tamu')));
      expect(MekaarCopy.autoLockDisableDialogMessage.toLowerCase(), isNot(contains('tamu')));
      expect(MekaarCopy.autoLockDisableDialogMessage.toLowerCase(), isNot(contains('darurat')));
    });
  });
}
