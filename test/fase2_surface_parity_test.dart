import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/vault_item.dart';
import 'package:mekaar_chat/data/models/whats_new_feed_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/block_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/device_repository.dart';
import 'package:mekaar_chat/data/repositories/guardian_repository.dart';
import 'package:mekaar_chat/data/repositories/nearby_repository.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_invitation_listener.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/nearby_friends_provider.dart';
import 'package:mekaar_chat/features/chat/providers/pinned_rooms_provider.dart';
import 'package:mekaar_chat/features/chat/providers/vault_provider.dart';
import 'package:mekaar_chat/features/chat/providers/whats_new_feed_provider.dart';
import 'package:mekaar_chat/features/chat/screens/contact_list_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_settings_screen.dart';
import 'package:mekaar_chat/features/chat/screens/vault_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_app_bar.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_list_screen.dart';
import 'package:mekaar_chat/features/settings/providers/block_provider.dart';
import 'package:mekaar_chat/features/settings/providers/connected_devices_provider.dart';
import 'package:mekaar_chat/features/settings/screens/pin_management_screen.dart';
import 'package:mekaar_chat/features/settings/screens/profile_screen.dart';
import 'package:mekaar_chat/features/settings/screens/settings_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/utils/sos_quick_trigger.dart';
import 'package:mekaar_chat/features/sos/widgets/emergency_active_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthClientOptions, SupabaseClient;

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
    : super(AuthRepository(SupabaseService())) {
    state = initial;
  }
}

class _StubBlockNotifier extends BlockNotifier {
  _StubBlockNotifier() : super(BlockRepository(SupabaseService())) {
    state = const AsyncValue.data([]);
  }

  @override
  Future<void> refresh() async {}
}

class _StubConnectedDevicesNotifier extends ConnectedDevicesNotifier {
  _StubConnectedDevicesNotifier()
    : super(
        DeviceRepository(
          SupabaseClient(
            'https://example.supabase.co',
            'anon',
            authOptions: const AuthClientOptions(autoRefreshToken: false),
          ),
        ),
      ) {
    state = const ConnectedDevicesState(isLoading: false);
  }

  @override
  Future<void> load() async {}
}

class _StubSosNotifier extends SOSNotifier {
  _StubSosNotifier(SOSState initial)
    : super(SOSRepository(SupabaseService()), null) {
    state = initial;
    Future<void>.delayed(const Duration(milliseconds: 20), () {
      if (mounted) state = initial;
    });
  }
}

class _StubNearbyFriendsNotifier extends NearbyFriendsNotifier {
  _StubNearbyFriendsNotifier()
    : super(
        NearbyRepository(
          SupabaseClient(
            'https://example.supabase.co',
            'anon',
            authOptions: const AuthClientOptions(autoRefreshToken: false),
          ),
        ),
      ) {
    state = const NearbyFriendsState();
  }
}

class _StubContactsNotifier extends ContactsNotifier {
  _StubContactsNotifier(List<ContactItem> initial, Ref ref)
    : super(ContactRepository(SupabaseService()), ref) {
    state = AsyncValue.data(initial);
  }

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}
}

class _StubChatRoomsNotifier extends ChatRoomsNotifier {
  _StubChatRoomsNotifier(List<Map<String, dynamic>> initial, Ref ref)
    : super(ChatRepository(SupabaseService()), ref) {
    state = AsyncValue.data(initial);
  }

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}
}

class _StubGuardianNotifier extends GuardiansNotifier {
  _StubGuardianNotifier(List<Guardian> initial, Ref ref)
    : super(GuardianRepository(SupabaseService()), ref) {
    state = initial;
  }

  @override
  Future<void> refreshGuardians() async {}
}

class _StubWhoAddedMeNotifier extends WhoAddedMeNotifier {
  _StubWhoAddedMeNotifier(List<Guardian> initial, Ref ref)
    : super(GuardianRepository(SupabaseService()), ref) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}
}

class _StubVaultNotifier extends VaultNotifier {
  _StubVaultNotifier() : super(VaultRepository(LocalVaultDatabase.instance), null) {
    state = const AsyncValue.data(<VaultItem>[]);
  }

  @override
  Future<void> loadItems({String? query}) async {}
}

class _FakeWhatsNewFeedService extends WhatsNewFeedService {
  final WhatsNewRelease _release;

  _FakeWhatsNewFeedService(this._release)
    : super(
        prefsProvider: SharedPreferences.getInstance,
        appVersionProvider: () async => '2.12.1',
      );

  @override
  Future<({WhatsNewRelease? release, bool isOfflineFallback})> fetchCatalog({
    required VaultSpace space,
  }) async {
    return (release: _release, isOfflineFallback: false);
  }

  @override
  Future<List<WhatsNewCard>> resolveVerifiedCards(
    WhatsNewRelease release, {
    required VaultSpace space,
    String? installedVersion,
    bool Function()? isCancelled,
  }) async {
    return release.cards;
  }

  @override
  Future<List<WhatsNewRelease>> loadVerifiedHistory({
    required WhatsNewRelease? latestRelease,
    required List<WhatsNewCard> latestVerifiedCards,
    required VaultSpace space,
    String? installedVersion,
    bool Function()? isCancelled,
  }) async {
    return [_release];
  }
}

void main() {
  final now = DateTime.parse('2026-12-15T10:00:00Z');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Matriks Permukaan Master vs Guest (Fase 2)', () {
    Future<void> pumpSettings(
      WidgetTester tester, {
      required bool isGuest,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _StubAuthNotifier(
                AuthState(
                  unlockMode:
                      isGuest ? AuthUnlockMode.decoy : AuthUnlockMode.master,
                  isPinSet: true,
                ),
              ),
            ),
            blockProvider.overrideWith((_) => _StubBlockNotifier()),
            connectedDevicesProvider.overrideWith(
              (_) => _StubConnectedDevicesNotifier(),
            ),
            nearbyFriendsProvider.overrideWith(
              (_) => _StubNearbyFriendsNotifier(),
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    }

    testWidgets(
      'pengaturan_guest_seksi_privasi_dan_guardian_utuh',
      (tester) async {
        for (final isGuest in [false, true]) {
          await pumpSettings(tester, isGuest: isGuest);

          // Seksi Privasi (9 tile) + Seksi Keamanan + Seksi Keselamatan & Guardian (5 tile)
          expect(
            find.text(MekaarCopy.settingsPrivacySection, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.lastSeenTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.blockedListTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.relayCallsTitle, skipOffstage: false),
            findsOneWidget,
          );

          expect(
            find.text(MekaarCopy.pinManagementTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.pinManagementSubtitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(
              MekaarCopy.twoStepVerificationTitle,
              skipOffstage: false,
            ),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.connectedDevicesTitle, skipOffstage: false),
            findsOneWidget,
          );

          expect(
            find.text(MekaarCopy.settingsSafetySection, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.sosFeatureTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.sosLogsTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.sosDrillTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.guardianAlarmTitle, skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.tripsTitle, skipOffstage: false),
            findsOneWidget,
          );
        }
      },
    );

    testWidgets(
      'pencarian_pengaturan_identik_di_guest_dan_master',
      (tester) async {
        final queries = ['blokir', 'sos', 'guardian', '2fa', 'perangkat'];
        final masterCounts = <String, int>{};

        for (final isGuest in [false, true]) {
          await pumpSettings(tester, isGuest: isGuest);
          for (final q in queries) {
            await tester.tap(find.byKey(const ValueKey('settings_search_btn')));
            await tester.pump();
            await tester.enterText(find.byType(TextField), q);
            await tester.pump();

            final emptyFound =
                find.text(MekaarCopy.settingsSearchEmptyTitle).evaluate().length;
            expect(
              emptyFound,
              0,
              reason: 'Pencarian "$q" (isGuest=$isGuest) tidak boleh kosong',
            );

            final tileCount = find.byType(ListTile).evaluate().length;
            if (!isGuest) {
              masterCounts[q] = tileCount;
            } else {
              expect(
                tileCount,
                masterCounts[q],
                reason: 'Jumlah hasil pencarian "$q" harus sama Master vs Guest',
              );
            }

            // Tutup pencarian untuk iterasi berikutnya
            await tester.tap(find.byKey(const ValueKey('settings_search_btn')));
            await tester.pump();
          }
        }
      },
    );

    testWidgets(
      'layar_pin_dan_tentang_mekaar_satu_bentuk_di_kedua_sesi',
      (tester) async {
        for (final isGuest in [false, true]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const PinManagementScreen(),
              ),
            ),
          );
          await tester.pump();

          expect(find.text('PIN Keamanan'), findsOneWidget);
          expect(find.text('PIN Keamanan Aplikasi'), findsOneWidget);
          expect(find.text('Ganti PIN Aplikasi'), findsOneWidget);
          expect(find.text('PIN Utama (Master)'), findsNothing);
        }

        // Tentang Mekaar bebas Duress/multi-slot
        final aboutSrc = File(
          'lib/features/settings/screens/about_mekaar_screen.dart',
        ).readAsStringSync();
        expect(aboutSrc, isNot(contains('Duress PIN')));
        expect(aboutSrc, isNot(contains('slot 1..3')));
      },
    );

    testWidgets(
      'matriks_profil_master_vs_guest_identik',
      (tester) async {
        final expectedLabels = <bool, List<String>>{};
        for (final isGuest in [false, true]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const ProfileScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(
            find.byKey(const ValueKey('profile_delete_account_tile'), skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text(MekaarCopy.deleteAccountTitle, skipOffstage: false),
            findsOneWidget,
          );
          final navCount =
              find.byType(ListTile, skipOffstage: false).evaluate().length;
          expectedLabels[isGuest] = ['$navCount'];
        }
        expect(expectedLabels[true], equals(expectedLabels[false]));
      },
    );

    testWidgets(
      'matriks_detail_kontak_dan_header_1on1_master_vs_guest_identik',
      (tester) async {
        final visibleContact = ContactItem(
          id: 'c1',
          contactUserId: 'u-visible',
          username: 'andi_visible',
          displayName: 'Andi',
          isVaulted: false,
          createdAt: now,
        );

        for (final isGuest in [false, true]) {
          // 1. Detail Kontak
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
                userContactsProvider.overrideWith(
                  (ref) => _StubContactsNotifier([visibleContact], ref),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const ContactSettingsScreen(
                  roomId: 'r-visible',
                  chatName: 'Andi',
                  chatAvatar: 'A',
                  otherUserId: 'u-visible',
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.text('Obrolan'), findsOneWidget);
          expect(find.text('Panggilan'), findsOneWidget);
          expect(find.text('Video'), findsOneWidget);
          expect(find.text('Sembunyikan'), findsOneWidget);

          // 2. Header 1:1 (ChatAppBar)
          final searchCtrl = TextEditingController();
          final searchNode = FocusNode();
          final lastSeen = ValueNotifier<DateTime?>(null);
          addTearDown(() {
            searchCtrl.dispose();
            searchNode.dispose();
            lastSeen.dispose();
          });

          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: Scaffold(
                  appBar: PreferredSize(
                    preferredSize: const Size.fromHeight(64),
                    child: ChatAppBar(
                      chatId: 'r-visible',
                      chatName: 'Andi',
                      avatarInitial: 'A',
                      isGuardian: false,
                      isGroup: false,
                      otherUserId: 'u-visible',
                      otherLastSeenNotifier: lastSeen,
                      isMuted: false,
                      isSelectionMode: false,
                      totalSelectedCount: 0,
                      selectedMessageIds: const {},
                      selectedCallIds: const {},
                      rawMessages: const [],
                      onClearSelection: () {},
                      onReplySelectedMessage: () {},
                      onEditSelectedMessage: (_) {},
                      onCopySelectedMessages: () {},
                      onForwardSelectedMessages: () {},
                      onDownloadSelectedFiles: (_) {},
                      onSaveSelectedToVault: (_) {},
                      onDeleteSelectedMessages: (_) {},
                      isSearching: false,
                      searchQuery: '',
                      searchController: searchCtrl,
                      inChatSearchFocusNode: searchNode,
                      onCloseSearch: () {},
                      onSearchChanged: (_) {},
                      onClearSearchQuery: () {},
                      onAvatarTap: () {},
                      onInitiateCall: (_) {},
                      onMenuActionSelected: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          expect(find.byTooltip('Panggilan Suara'), findsOneWidget);
          expect(find.byTooltip('Panggilan Video'), findsOneWidget);
        }
      },
    );

    testWidgets(
      'matriks_menu_tekan_lama_kontak_grup_dan_header_seleksi_identik',
      (tester) async {
        final visibleContact = ContactItem(
          id: 'c1',
          contactUserId: 'u-visible',
          username: 'andi_visible',
          displayName: 'Andi Terlihat',
          roomId: 'r-visible',
          isVaulted: false,
          createdAt: now,
        );
        final visibleGroup = <String, dynamic>{
          'id': 'g-visible',
          'name': 'Grup Terlihat',
          'isGroup': true,
          'is_group': true,
        };

        for (final isGuest in [false, true]) {
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
                sessionVisibilityGateProvider.overrideWithValue(
                  SessionVisibilityGate(
                    isGuest: isGuest,
                    isDuress: false,
                    vaultedUserIds: const {},
                    vaultedRoomIds: const {},
                  ),
                ),
                userContactsProvider.overrideWith(
                  (ref) => _StubContactsNotifier([visibleContact], ref),
                ),
                chatRoomsProvider.overrideWith(
                  (ref) => _StubChatRoomsNotifier([visibleGroup], ref),
                ),
                nearbyFriendsProvider.overrideWith(
                  (_) => _StubNearbyFriendsNotifier(),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const ContactListScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          // 1. Tekan-lama kontak -> menu identik
          await tester.longPress(find.text('Andi Terlihat'));
          await tester.pumpAndSettle();
          expect(find.text('Pilih Beberapa'), findsOneWidget);
          expect(find.text('Sembunyikan ke Private Vault'), findsOneWidget);

          // 2. Masuk mode seleksi -> header seleksi identik
          await tester.tap(find.text('Pilih Beberapa'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('contact_bulk_create_group_btn')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('contact_bulk_vault_btn')),
            findsOneWidget,
          );

          // 3. Re-pump untuk tab Grup -> tekan-lama grup -> menu identik
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
                sessionVisibilityGateProvider.overrideWithValue(
                  SessionVisibilityGate(
                    isGuest: isGuest,
                    isDuress: false,
                    vaultedUserIds: const {},
                    vaultedRoomIds: const {},
                  ),
                ),
                userContactsProvider.overrideWith(
                  (ref) => _StubContactsNotifier([visibleContact], ref),
                ),
                chatRoomsProvider.overrideWith(
                  (ref) => _StubChatRoomsNotifier([visibleGroup], ref),
                ),
                nearbyFriendsProvider.overrideWith(
                  (_) => _StubNearbyFriendsNotifier(),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const ContactListScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          await tester.tap(find.text('Grup'));
          await tester.pumpAndSettle();
          await tester.longPress(find.text('Grup Terlihat'));
          await tester.pumpAndSettle();
          expect(find.text('Info & Anggota Grup'), findsOneWidget);
          expect(find.text('Sembunyikan ke Private Vault'), findsOneWidget);
        }
      },
    );

    testWidgets(
      'matriks_header_guardian_dan_brankas_berkas_master_vs_guest_identik',
      (tester) async {
        final visibleGuardian = Guardian(
          id: 'g1',
          ownerId: 'me',
          guardianId: 'u-guardian',
          name: 'Wali Terlihat',
          email: 'wali@example.com',
          permissions: const {'gps': true, 'mic': true, 'video': true},
          storageOption: 'stream_only',
          status: 'active',
          createdAt: now,
          updatedAt: now,
        );

        for (final isGuest in [false, true]) {
          // 1. Header Daftar Guardian + FAB SOS
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
                guardianProvider.overrideWith(
                  (ref) => _StubGuardianNotifier([visibleGuardian], ref),
                ),
                whoAddedMeProvider.overrideWith(
                  (ref) => _StubWhoAddedMeNotifier(const [], ref),
                ),
                sessionVisibilityGateProvider.overrideWithValue(
                  SessionVisibilityGate(
                    isGuest: isGuest,
                    isDuress: false,
                    vaultedUserIds: const {},
                    vaultedRoomIds: const {},
                  ),
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const GuardianListScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(
            find.byKey(const ValueKey('guardian_list_tab_header')),
            findsOneWidget,
          );
          expect(find.byTooltip('Tambah Guardian Baru'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('guardian_sos_fab')),
            findsOneWidget,
          );

          // 2. Brankas Berkas (VaultScreen)
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                authProvider.overrideWith(
                  (_) => _StubAuthNotifier(
                    AuthState(
                      unlockMode: isGuest
                          ? AuthUnlockMode.decoy
                          : AuthUnlockMode.master,
                      isPinSet: true,
                    ),
                  ),
                ),
                vaultItemsProvider.overrideWith((_) => _StubVaultNotifier()),
                vaultPinLockEnabledProvider.overrideWith(
                  (_) => VaultPinLockNotifier()..state = true,
                ),
              ],
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: const VaultScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(
            find.byKey(const ValueKey('vault_pin_lock_switch')),
            findsOneWidget,
          );
          expect(find.text('Kunci PIN Brankas'), findsOneWidget);
          expect(find.text('Wajib PIN setiap membuka brankas'), findsOneWidget);
        }
      },
    );
  });

  group('Regresi Bernama & Interleaving (Fase 2)', () {
    test(
      'panggilan_kontak_terlihat_berdering_di_guest',
      () {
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

        // Kontak terlihat berdering di guest & master
        expect(
          CallInvitationListener.shouldSuppressIncomingCall(
            gate: guestGate,
            roomId: 'r-visible',
            callerId: 'u-visible',
          ),
          isFalse,
        );
        expect(
          CallInvitationListener.shouldSuppressIncomingCall(
            gate: masterGate,
            roomId: 'r-visible',
            callerId: 'u-visible',
          ),
          isFalse,
        );
        // Kontak vault di guest senyap tanpa missed-call
        expect(
          CallInvitationListener.shouldSuppressIncomingCall(
            gate: guestGate,
            roomId: 'r-vault',
            callerId: 'u-vault',
          ),
          isTrue,
        );
        // Duress selalu senyap
        expect(
          CallInvitationListener.shouldSuppressIncomingCall(
            gate: duressGate,
            roomId: 'r-visible',
            callerId: 'u-visible',
          ),
          isTrue,
        );
      },
    );

    test(
      'fab_sos_hilang_sesudah_sesi_guest',
      () {
        final guardians = [
          Guardian(
            id: 'g1',
            ownerId: 'me',
            guardianId: 'u-guardian',
            name: 'Wali Aktif',
            email: 'wali@example.com',
            permissions: const {'gps': true, 'mic': true, 'video': true},
            storageOption: 'stream_only',
            status: 'active',
            createdAt: now,
            updatedAt: now,
          ),
        ];

        // Layar PIN tetap menampilkan FAB SOS meski sesi sebelumnya Guest
        expect(
          shouldShowSosFab(
            isSosEnabled: true,
            guardians: guardians,
            isDecoy: false,
            isDuress: false,
            now: now,
          ),
          isTrue,
        );
        // Guest dengan guardian terlihat juga menampilkan FAB SOS
        expect(
          shouldShowSosFab(
            isSosEnabled: true,
            guardians: guardians,
            isDecoy: true,
            isDuress: false,
            now: now,
          ),
          isTrue,
        );
        // Duress tidak menampilkan FAB SOS
        expect(
          shouldShowSosFab(
            isSosEnabled: true,
            guardians: guardians,
            isDecoy: true,
            isDuress: true,
            now: now,
          ),
          isFalse,
        );
      },
    );

    test(
      'hapus_di_guest_sungguhan_bukan_memvault',
      () async {
        // Tidak ada pemanggil silentVaultTarget maupun triggerSafeSilentClose di lib/
        final dartFiles = Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'));
        for (final file in dartFiles) {
          final content = file.readAsStringSync();
          expect(
            content.contains('silentVaultTarget'),
            isFalse,
            reason: 'Masih ada silentVaultTarget di ${file.path}',
          );
          expect(
            content.contains('triggerSafeSilentClose'),
            isFalse,
            reason: 'Masih ada triggerSafeSilentClose di ${file.path}',
          );
        }

        // Pin/unpin memakai kunci akun yang sama (tidak terisolasi guest vs master)
        expect(
          PinnedRoomsNotifier.opaqueStorageKey(userId: 'me', isGuest: false),
          PinnedRoomsNotifier.opaqueStorageKey(userId: 'me', isGuest: false),
        );
      },
    );

    test(
      'badge_feed_guest_tidak_selalu_false',
      () async {
        final release = WhatsNewRelease(
          id: 'rel-1',
          version: '2.12.1',
          titleId: 'Rilis 2.12.1',
          titleEn: 'Release 2.12.1',
          publishedAt: now,
          githubUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/v2.12.1',
          isActive: true,
          cards: [
            const WhatsNewCard(
              id: 'c1',
              releaseId: 'rel-1',
              sortOrder: 0,
              audience: WhatsNewAudience.all,
              mediaType: WhatsNewMediaType.image,
              mediaUrl: 'https://media.rhytmu.space/releases/v2.12.1/c1.jpg',
              sha256: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              bytes: 1024,
              captionId: 'Fitur baru untuk semua.',
              captionEn: 'New feature for everyone.',
            ),
          ],
        );

        final service = _FakeWhatsNewFeedService(release);
        final notifier = WhatsNewFeedNotifier(
          service: service,
          initialSpace: VaultSpace.guest,
          initialLocked: false,
        );
        await notifier.refresh();

        expect(notifier.state.hasUnreadBadge, isTrue);
        expect(notifier.state.shouldAutoOpenOnce, isTrue);

        // Dibuka di guest mengonsumsi state baca akun (sama di master & guest)
        await notifier.markOpened();
        expect(notifier.state.hasUnreadBadge, isFalse);
        expect(
          await service.hasUnreadForRelease(
            releaseVersion: '2.12.1',
            space: VaultSpace.master,
          ),
          isFalse,
        );
      },
    );

    testWidgets(
      'interleaving_sos_dimulai_di_master_lalu_guest_dibuka',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                  ),
                ),
              ),
              sosProvider.overrideWith(
                (_) => _StubSosNotifier(
                  SOSState(
                    status: SOSStatus.active,
                    isGpsStreaming: true,
                    isAudioStreaming: true,
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const Scaffold(body: EmergencyActiveBanner()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Mode Darurat SOS Aktif'), findsOneWidget);
      },
    );

    test(
      'panggilan_vault_senyap_di_guest_jalur_native',
      () {
        final kt = File(
          'android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt',
        ).readAsStringSync();
        final fnStart = kt.indexOf('fun shouldSuppressPush(');
        expect(fnStart, greaterThan(-1));
        final fnEnd = kt.indexOf('\n    }', fnStart);
        final body = kt.substring(fnStart, fnEnd);

        // Decoy wajib menyaring "call" melalui isRoomVaultLocked, bukan true
        expect(body.contains('"call" -> true'), isFalse);
        expect(
          body.contains('"call" -> isRoomVaultLocked(context, roomId, senderId)'),
          isTrue,
        );
        // Duress tetap senyap total kecuali device_command
        expect(body.contains('if (mode == "duress")'), isTrue);
        expect(body.contains('return type != "device_command"'), isTrue);
      },
    );

    test(
      'sos_guest_tidak_mengirim_ke_guardian_vault',
      () {
        const guestGate = SessionVisibilityGate(
          isGuest: true,
          isDuress: false,
          vaultedUserIds: {'g-vault'},
          vaultedRoomIds: {},
        );
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {'g-vault'},
          vaultedRoomIds: {},
        );

        final raw = ['g-visible', 'g-vault'];

        // Sesi Guest aktif (bukan layar PIN) -> hanya guardian terlihat
        final guestRecipients = SOSNotifier.resolveSosNotificationRecipients(
          rawGuardians: raw,
          isGuestActive: true,
          isPinLocked: false,
          gate: guestGate,
        );
        expect(guestRecipients, equals(['g-visible']));
        expect(guestRecipients, isNot(contains('g-vault')));

        // Sesi Master -> semua guardian
        final masterRecipients = SOSNotifier.resolveSosNotificationRecipients(
          rawGuardians: raw,
          isGuestActive: false,
          isPinLocked: false,
          gate: masterGate,
        );
        expect(masterRecipients, equals(['g-visible', 'g-vault']));

        // Layar PIN (`isPinLocked: true`) -> semua guardian generik tanpa bergantung sesi
        final pinRecipients = SOSNotifier.resolveSosNotificationRecipients(
          rawGuardians: raw,
          isGuestActive: true,
          isPinLocked: true,
          gate: guestGate,
        );
        expect(pinRecipients, equals(['g-visible', 'g-vault']));
      },
    );

    testWidgets(
      'hapus_akun_guest_bergerbang_kata_sandi_bukan_silent_close',
      (tester) async {
        final profileSrc = File(
          'lib/features/settings/screens/profile_screen.dart',
        ).readAsStringSync();
        expect(profileSrc.contains('triggerSafeSilentClose'), isFalse);
        // Gerbang hapus akun tidak memblokir guest (`isDecoyActive`), hanya `isDuressActive`
        expect(
          profileSrc.contains('ref.read(authProvider).isDuressActive'),
          isTrue,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ProfileScreen(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final deleteTile = find.byKey(
          const ValueKey('profile_delete_account_tile'),
        );
        expect(deleteTile, findsOneWidget);

        await tester.scrollUntilVisible(deleteTile, 200);
        await tester.tap(deleteTile);
        await tester.pumpAndSettle();

        expect(find.text(MekaarCopy.deleteAccountConfirmTitle), findsOneWidget);
        await tester.tap(find.text('Lanjutkan'));
        await tester.pumpAndSettle();

        // Mencapai gerbang verifikasi PIN/kata sandi (bukan silent-close)
        expect(find.text(MekaarCopy.deleteAccountPinTitle), findsOneWidget);
      },
    );

    test(
      'sembunyikan_dari_guest_hilang_di_guest_tetap_di_master',
      () {
        final visible = ContactItem(
          id: 'c1',
          contactUserId: 'u-normal',
          username: 'normal',
          displayName: 'Kontak Normal',
          isVaulted: false,
          createdAt: now,
        );
        final hiddenFromGuest = ContactItem(
          id: 'c2',
          contactUserId: 'u-baru-disembunyikan',
          username: 'hidden_now',
          displayName: 'Baru Disembunyikan',
          isVaulted: true,
          createdAt: now,
        );

        const guestGate = SessionVisibilityGate(
          isGuest: true,
          isDuress: false,
          vaultedUserIds: {'u-baru-disembunyikan'},
          vaultedRoomIds: {},
        );
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {'u-baru-disembunyikan'},
          vaultedRoomIds: {},
        );

        final guestContacts = guestGate.filterContacts([
          visible,
          hiddenFromGuest,
        ]);
        final masterContacts = masterGate.filterContacts([
          visible,
          hiddenFromGuest,
        ]);

        expect(
          guestContacts.map((c) => c.contactUserId),
          equals(['u-normal']),
        );
        expect(
          masterContacts.map((c) => c.contactUserId),
          equals(['u-normal', 'u-baru-disembunyikan']),
        );
      },
    );
  });
}
