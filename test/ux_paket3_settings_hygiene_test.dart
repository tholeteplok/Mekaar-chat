import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/widgets/mekaar_badge.dart';
import 'package:mekaar_chat/data/models/blocked_user_model.dart';
import 'package:mekaar_chat/data/models/notification_preferences.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_storage_usage_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/nearby_friends_provider.dart';
import 'package:mekaar_chat/features/settings/providers/block_provider.dart';
import 'package:mekaar_chat/features/settings/providers/connected_devices_provider.dart';
import 'package:mekaar_chat/features/settings/providers/notification_preferences_provider.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';
import 'package:mekaar_chat/features/settings/providers/two_fa_provider.dart';
import 'package:mekaar_chat/features/settings/screens/settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/storage_settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {
  bool shouldThrow = false;
  Profile currentProfile = Profile(
    id: 'user_1',
    username: 'mika_user',
    email: 'mika@example.com',
    pinHash: 'hash',
    createdAt: DateTime.utc(2026, 12, 1, 10, 0),
    updatedAt: DateTime.utc(2026, 12, 1, 10, 0),
  );

  @override
  Future<Profile> updateAvatarPrivacy(String privacyValue) async {
    if (shouldThrow) throw Exception('network fail');
    currentProfile = currentProfile.copyWith(
      avatarPrivacy: LastSeenPrivacy.fromValue(privacyValue),
    );
    return currentProfile;
  }

  @override
  Future<Profile> updateBioPrivacy(String privacyValue) async {
    if (shouldThrow) throw Exception('network fail');
    currentProfile = currentProfile.copyWith(
      bioPrivacy: LastSeenPrivacy.fromValue(privacyValue),
    );
    return currentProfile;
  }

  @override
  Future<Profile> updateAutoDeleteDefault(int hours) async {
    if (shouldThrow) throw Exception('network fail');
    currentProfile = currentProfile.copyWith(autoDeleteDefaultHours: hours);
    return currentProfile;
  }
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(super.repo, AuthState initialState) {
    state = initialState;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('L6-3: Avatar & Bio Privacy + Migration 126 SQL Contract', () {
    test('Profile parses and preserves avatarPrivacy and bioPrivacy', () {
      final now = DateTime.utc(2026, 12, 1, 10, 0);
      final defaultProfile = Profile.fromJson({
        'id': 'u1',
        'username': 'ana',
        'email': 'ana@example.com',
        'pin_hash': 'h',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      expect(defaultProfile.avatarPrivacy, LastSeenPrivacy.everyone);
      expect(defaultProfile.bioPrivacy, LastSeenPrivacy.everyone);

      final custom = Profile.fromJson({
        'id': 'u1',
        'username': 'ana',
        'email': 'ana@example.com',
        'pin_hash': 'h',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
        'avatar_privacy': 'contacts',
        'bio_privacy': 'nobody',
      });
      expect(custom.avatarPrivacy, LastSeenPrivacy.contacts);
      expect(custom.bioPrivacy, LastSeenPrivacy.nobody);
      expect(custom.toJson()['avatar_privacy'], 'contacts');
      expect(custom.toJson()['bio_privacy'], 'nobody');
      expect(
        custom.copyWith(bioPrivacy: LastSeenPrivacy.everyone).bioPrivacy,
        LastSeenPrivacy.everyone,
      );
    });

    test('avatarPrivacyProvider & bioPrivacyProvider update optimistically and rollback on error', () async {
      final fakeRepo = _FakeAuthRepository();
      final container = ProviderContainer(
        overrides: [
          authRepositoryPrivacyProvider.overrideWithValue(fakeRepo),
          authRepositoryProvider.overrideWithValue(fakeRepo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              fakeRepo,
              AuthState(isLoading: false, profile: fakeRepo.currentProfile),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container
          .read(avatarPrivacyProvider.notifier)
          .setPrivacy(LastSeenPrivacy.contacts);
      expect(container.read(avatarPrivacyProvider), LastSeenPrivacy.contacts);

      await container
          .read(bioPrivacyProvider.notifier)
          .setPrivacy(LastSeenPrivacy.nobody);
      expect(container.read(bioPrivacyProvider), LastSeenPrivacy.nobody);

      fakeRepo.shouldThrow = true;
      await expectLater(
        () => container
            .read(avatarPrivacyProvider.notifier)
            .setPrivacy(LastSeenPrivacy.nobody),
        throwsException,
      );
      expect(container.read(avatarPrivacyProvider), LastSeenPrivacy.contacts);
    });

    test('Migration 126 defines avatar_privacy, bio_privacy, GRANT UPDATE, and secure view settings', () {
      final sql = File(
        'supabase/migrations/126_profile_avatar_bio_privacy.sql',
      ).readAsStringSync();

      expect(sql, contains('avatar_privacy TEXT NOT NULL DEFAULT'));
      expect(sql, contains('bio_privacy TEXT NOT NULL DEFAULT'));
      expect(
        sql,
        contains('GRANT UPDATE (avatar_privacy, bio_privacy) ON public.profiles TO authenticated'),
      );
      expect(sql, contains('security_invoker = false, security_barrier = true'));
      expect(sql, contains('GRANT SELECT ON public.public_profiles TO authenticated, service_role'));
    });
  });

  group('L6-2: Default Disappearing Messages Timer', () {
    test('supports 0/24/168/720 presets, labels, and rollback on failure', () async {
      expect(DefaultDisappearingNotifier.presets, [0, 24, 168, 720]);
      expect(DefaultDisappearingNotifier.labelForHours(0), 'Nonaktif');
      expect(DefaultDisappearingNotifier.labelForHours(24), '24 Jam');
      expect(DefaultDisappearingNotifier.labelForHours(168), '7 Hari');
      expect(DefaultDisappearingNotifier.labelForHours(720), '30 Hari');

      final fakeRepo = _FakeAuthRepository();
      final container = ProviderContainer(
        overrides: [
          authRepositoryPrivacyProvider.overrideWithValue(fakeRepo),
          authRepositoryProvider.overrideWithValue(fakeRepo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              fakeRepo,
              AuthState(isLoading: false, profile: fakeRepo.currentProfile),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(defaultDisappearingHoursProvider.notifier).setHours(168);
      expect(container.read(defaultDisappearingHoursProvider), 168);
      expect(
        container.read(authProvider).profile?.autoDeleteDefaultHours,
        168,
      );

      fakeRepo.shouldThrow = true;
      await expectLater(
        () => container
            .read(defaultDisappearingHoursProvider.notifier)
            .setHours(720),
        throwsException,
      );
      expect(container.read(defaultDisappearingHoursProvider), 168);
    });
  });

  group('L6-4: LocalStorageUsageService & StorageSettingsScreen', () {
    test('measures and clears only decrypted_* cache files while preserving other files', () async {
      final tempDir = await Directory.systemTemp.createTemp('mekaar_storage_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final cache1 = File('${tempDir.path}${Platform.pathSeparator}decrypted_m1.jpg');
      final cache2 = File('${tempDir.path}${Platform.pathSeparator}decrypted_m2.mp4');
      final dbFile = File('${tempDir.path}${Platform.pathSeparator}messages.db');

      await cache1.writeAsBytes(List<int>.filled(1200, 1));
      await cache2.writeAsBytes(List<int>.filled(848, 2));
      await dbFile.writeAsBytes(List<int>.filled(500, 3));

      final service = LocalStorageUsageService(tempDirProvider: () async => tempDir);
      final before = await service.measureMediaCache();
      expect(before.mediaCacheFileCount, 2);
      expect(before.mediaCacheBytes, 2048);
      expect(before.formattedSize, '2.0 KB');

      final deleted = await service.clearMediaCache();
      expect(deleted, 2);
      expect(await cache1.exists(), isFalse);
      expect(await cache2.exists(), isFalse);
      expect(await dbFile.exists(), isTrue);

      final after = await service.measureMediaCache();
      expect(after.mediaCacheFileCount, 0);
      expect(after.mediaCacheBytes, 0);
    });

    testWidgets('StorageSettingsScreen shows cache metrics, 7-day retention card, and clears cache', (
      tester,
    ) async {
      final service = _FakeLocalStorageUsageService(
        initialSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 2048,
          mediaCacheFileCount: 1,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: StorageSettingsScreen(storageService: service),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text(MekaarCopy.storageScreenTitle), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(MekaarBadge),
          matching: find.text('2.0 KB'),
        ),
        findsOneWidget,
      );
      expect(
        find.text('1 berkas sementara terdekripsi di perangkat ini.'),
        findsOneWidget,
      );
      expect(find.text(MekaarCopy.storageServerRetentionTitle), findsOneWidget);
      expect(find.text('TTL 7 Hari'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('clear_media_cache_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(MekaarCopy.storageClearCacheConfirmTitle), findsOneWidget);

      await tester.tap(find.text('Bersihkan'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.descendant(
          of: find.byType(MekaarBadge),
          matching: find.text('0 B'),
        ),
        findsOneWidget,
      );
      expect(
        find.text('0 berkas sementara terdekripsi di perangkat ini.'),
        findsOneWidget,
      );
    });
  });

  group('L6-1 & Temuan #8: SettingsScreen Search, Decoy Isolation & Pesan Menghilang Default', () {
    Widget buildSettingsTestApp(
      AuthUnlockMode unlockMode, {
      _FakeAuthRepository? authRepo,
    }) {
      final fakeRepo = authRepo ?? _FakeAuthRepository();
      return ProviderScope(
        overrides: [
          authRepositoryPrivacyProvider.overrideWithValue(fakeRepo),
          authRepositoryTwoFaProvider.overrideWithValue(fakeRepo),
          authRepositoryProvider.overrideWithValue(fakeRepo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              fakeRepo,
              AuthState(
                isLoading: false,
                profile: fakeRepo.currentProfile,
                unlockMode: unlockMode,
              ),
            ),
          ),
          blockProvider.overrideWith((ref) => _FakeBlockNotifier()),
          nearbyFriendsProvider.overrideWith((ref) => _FakeNearbyFriendsNotifier()),
          connectedDevicesProvider.overrideWith((ref) => _FakeConnectedDevicesNotifier()),
          notificationPreferencesProvider.overrideWith(
            (ref) => _FakeNotificationPreferencesNotifier(),
          ),
        ],
        child: const MaterialApp(home: SettingsScreen()),
      );
    }

    testWidgets('Temuan #8: search finds "menghilang", sheet uses single trailing check and note', (
      tester,
    ) async {
      final fakeRepo = _FakeAuthRepository();
      await tester.pumpWidget(
        buildSettingsTestApp(AuthUnlockMode.master, authRepo: fakeRepo),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Cari dengan kata "menghilang" -> menemukan Pesan Menghilang Default
      await tester.tap(find.byKey(const ValueKey('settings_search_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.enterText(find.byType(TextField), 'menghilang');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text(MekaarCopy.defaultDisappearingTitle), findsOneWidget);
      expect(find.text(MekaarCopy.defaultDisappearingSubtitle), findsOneWidget);

      // Buka bottom sheet Pesan Menghilang Default
      await tester.tap(find.text(MekaarCopy.defaultDisappearingTitle));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final sheetFinder = find.byType(BottomSheet);
      expect(find.text(MekaarCopy.defaultDisappearingSheetNote), findsOneWidget);
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byIcon(SolarIconsOutline.stopwatch),
        ),
        findsNWidgets(4),
      );
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byIcon(SolarIconsBold.checkCircle),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byIcon(MekaarIcons.check),
        ),
        findsOneWidget,
      );

      // Pilih 7 Hari -> menyimpan 168 jam dan menutup sheet
      await tester.tap(find.text('7 Hari'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text(MekaarCopy.defaultDisappearingSheetNote), findsNothing);
      expect(fakeRepo.currentProfile.autoDeleteDefaultHours, 168);
    });

    testWidgets('filters settings items and shows empty state for unmatched queries', (
      tester,
    ) async {
      await tester.pumpWidget(buildSettingsTestApp(AuthUnlockMode.master));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byKey(const ValueKey('settings_search_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.enterText(find.byType(TextField), 'Penyimpanan');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text(MekaarCopy.storageAndDataTitle), findsOneWidget);
      expect(find.text(MekaarCopy.autoLockTitle), findsNothing);

      await tester.enterText(find.byType(TextField), 'zzzznotfound');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(MekaarCopy.settingsSearchEmptyTitle), findsOneWidget);
    });

    testWidgets('shows Privacy and Safety items in search during Decoy session (Fase 2 parity)', (
      tester,
    ) async {
      await tester.pumpWidget(buildSettingsTestApp(AuthUnlockMode.decoy));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byKey(const ValueKey('settings_search_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.enterText(find.byType(TextField), 'Foto Profil');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.descendant(
          of: find.byType(ListView),
          matching: find.text(MekaarCopy.avatarPrivacyTitle),
        ),
        findsOneWidget,
      );
    });
  });
}

class _FakeBlockNotifier extends StateNotifier<AsyncValue<List<BlockedUser>>>
    implements BlockNotifier {
  _FakeBlockNotifier() : super(const AsyncValue.data([]));

  @override
  Set<String> get blockedIds => {};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNearbyFriendsNotifier extends StateNotifier<NearbyFriendsState>
    implements NearbyFriendsNotifier {
  _FakeNearbyFriendsNotifier() : super(const NearbyFriendsState());

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnectedDevicesNotifier extends StateNotifier<ConnectedDevicesState>
    implements ConnectedDevicesNotifier {
  _FakeConnectedDevicesNotifier() : super(const ConnectedDevicesState(isLoading: false));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNotificationPreferencesNotifier
    extends StateNotifier<AsyncValue<NotificationPreferences>>
    implements NotificationPreferencesNotifier {
  _FakeNotificationPreferencesNotifier()
      : super(const AsyncValue.data(NotificationPreferences()));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocalStorageUsageService extends LocalStorageUsageService {
  LocalStorageUsageSnapshot _snapshot;

  _FakeLocalStorageUsageService({
    required LocalStorageUsageSnapshot initialSnapshot,
  }) : _snapshot = initialSnapshot;

  @override
  Future<LocalStorageUsageSnapshot> measureMediaCache() async => _snapshot;

  @override
  Future<LocalStorageUsageSnapshot> measureStorageOverview({
    required bool isDecoyDatabase,
    required VaultSpace vaultSpace,
    required bool isDuressSession,
  }) async =>
      _snapshot;

  @override
  Future<int> runAutoCleanIfNeeded({
    required AutoCacheCleanInterval interval,
    String? accountId,
    DateTime? now,
  }) async =>
      0;

  @override
  Future<int> clearMediaCache({String? accountId, DateTime? now}) async {
    final removed = _snapshot.mediaCacheFileCount;
    _snapshot = const LocalStorageUsageSnapshot(
      mediaCacheBytes: 0,
      mediaCacheFileCount: 0,
    );
    return removed;
  }
}
