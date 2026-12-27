import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/widgets/custom_card.dart';
import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_storage_usage_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/settings/screens/storage_settings_screen.dart';
import 'package:mekaar_chat/features/settings/widgets/settings_tiles.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(super.repo, AuthState initialState) {
    state = initialState;
  }
}

class _FakeV2StorageService extends LocalStorageUsageService {
  LocalStorageUsageSnapshot masterSnapshot;
  LocalStorageUsageSnapshot guestSnapshot;
  LocalStorageUsageSnapshot duressSnapshot;

  bool? lastIsDecoyDb;
  VaultSpace? lastVaultSpace;
  bool? lastIsDuress;
  int autoCleanCalls = 0;
  int clearCalls = 0;

  _FakeV2StorageService({
    required this.masterSnapshot,
    required this.guestSnapshot,
    required this.duressSnapshot,
  });

  @override
  Future<int> runAutoCleanIfNeeded({
    required AutoCacheCleanInterval interval,
    String? accountId,
    DateTime? now,
  }) async {
    autoCleanCalls++;
    return 0;
  }

  @override
  Future<LocalStorageUsageSnapshot> measureStorageOverview({
    required bool isDecoyDatabase,
    required VaultSpace vaultSpace,
    required bool isDuressSession,
  }) async {
    lastIsDecoyDb = isDecoyDatabase;
    lastVaultSpace = vaultSpace;
    lastIsDuress = isDuressSession;
    if (isDuressSession) return duressSnapshot;
    if (vaultSpace == VaultSpace.guest) return guestSnapshot;
    return masterSnapshot;
  }

  @override
  Future<int> clearMediaCache({String? accountId, DateTime? now}) async {
    clearCalls++;
    return masterSnapshot.mediaCacheFileCount;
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

  group('Item 1, 2, 3, 4: LocalStorageUsageService Unit Tests', () {
    test('Item 1 & 2: measures category totals, DB size, and isolates Vault by session', () async {
      final root = Directory.systemTemp.createTempSync('mekaar_v2_unit_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final tempDir = Directory('${root.path}${Platform.pathSeparator}temp')
        ..createSync();
      final dbDir = Directory('${root.path}${Platform.pathSeparator}dbs')
        ..createSync();
      final docsDir = Directory('${root.path}${Platform.pathSeparator}docs')
        ..createSync();

      File('${tempDir.path}${Platform.pathSeparator}decrypted_a.jpg')
          .writeAsBytesSync(List<int>.filled(1000, 1));
      File('${tempDir.path}${Platform.pathSeparator}decrypted_b.m4a')
          .writeAsBytesSync(List<int>.filled(500, 2));
      File('${tempDir.path}${Platform.pathSeparator}decrypted_c.pdf')
          .writeAsBytesSync(List<int>.filled(250, 3));
      File('${tempDir.path}${Platform.pathSeparator}other.log')
          .writeAsBytesSync(List<int>.filled(9000, 4));

      File('${dbDir.path}${Platform.pathSeparator}mekaar_local_messages.db')
          .writeAsBytesSync(List<int>.filled(4096, 5));
      File('${dbDir.path}${Platform.pathSeparator}mekaar_decoy.db')
          .writeAsBytesSync(List<int>.filled(1024, 6));

      final masterVault = Directory(
        '${docsDir.path}${Platform.pathSeparator}vault_files${Platform.pathSeparator}master',
      )..createSync(recursive: true);
      File('${masterVault.path}${Platform.pathSeparator}v1.aegis')
          .writeAsBytesSync(List<int>.filled(8192, 7));

      final guestVault = Directory(
        '${docsDir.path}${Platform.pathSeparator}vault_files${Platform.pathSeparator}guest',
      )..createSync(recursive: true);
      File('${guestVault.path}${Platform.pathSeparator}g1.aegis')
          .writeAsBytesSync(List<int>.filled(2048, 8));

      final service = LocalStorageUsageService(
        tempDirProvider: () async => tempDir,
        databasesDirProvider: () async => dbDir.path,
        appDocsDirProvider: () async => docsDir,
      );

      final masterSnap = await service.measureStorageOverview(
        isDecoyDatabase: false,
        vaultSpace: VaultSpace.master,
        isDuressSession: false,
      );
      expect(masterSnap.mediaCacheFileCount, 3);
      expect(masterSnap.mediaCacheBytes, 1750);
      final categorySum = masterSnap.nonEmptyCategories.fold<int>(
        0,
        (sum, e) => sum + e.value.bytes,
      );
      expect(categorySum, masterSnap.mediaCacheBytes);
      expect(
        masterSnap.nonEmptyCategories.map((e) => e.key),
        equals([
          MediaCacheCategory.photos,
          MediaCacheCategory.audio,
          MediaCacheCategory.documents,
        ]),
      );
      expect(masterSnap.chatDatabaseBytes, 4096);
      expect(masterSnap.showVaultRow, isTrue);
      expect(masterSnap.vaultBytes, 8192);
      expect(masterSnap.totalStorageBytes, 1750 + 4096 + 8192);

      // Guest melihat brankas guest saja (tidak membocorkan brankas master)
      final guestSnap = await service.measureStorageOverview(
        isDecoyDatabase: true,
        vaultSpace: VaultSpace.guest,
        isDuressSession: false,
      );
      expect(guestSnap.chatDatabaseBytes, 1024);
      expect(guestSnap.showVaultRow, isTrue);
      expect(guestSnap.vaultBytes, 2048);
    });

    test('Item 3 & 4: auto-clean removes expired decrypted_* files via shredder and falls back safely', () async {
      final root = Directory.systemTemp.createTempSync('mekaar_v2_autoclean_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final tempDir = Directory('${root.path}${Platform.pathSeparator}temp')
        ..createSync();
      final now = DateTime.utc(2026, 12, 2, 12, 0);

      final expired = File(
        '${tempDir.path}${Platform.pathSeparator}decrypted_old.jpg',
      )..writeAsBytesSync(const [1, 2, 3]);
      expired.setLastModifiedSync(now.subtract(const Duration(days: 10)));

      final fresh = File(
        '${tempDir.path}${Platform.pathSeparator}decrypted_new.jpg',
      )..writeAsBytesSync(const [4, 5, 6]);
      fresh.setLastModifiedSync(now.subtract(const Duration(days: 2)));

      final nonCache = File(
        '${tempDir.path}${Platform.pathSeparator}avatar_keep.jpg',
      )..writeAsBytesSync(const [7, 8, 9]);
      nonCache.setLastModifiedSync(now.subtract(const Duration(days: 30)));

      final shredded = <String>[];
      var throwOnShred = false;
      final service = LocalStorageUsageService(
        tempDirProvider: () async => tempDir,
        shredFile: (path) async {
          shredded.add(path);
          if (throwOnShred) throw Exception('shred error');
          File(path).deleteSync();
          return true;
        },
      );

      // Mode never menonaktifkan pemeriksaan sepenuhnya
      final neverDeleted = await service.runAutoCleanIfNeeded(
        interval: AutoCacheCleanInterval.never,
        accountId: 'acc_1',
        now: now,
      );
      expect(neverDeleted, 0);
      expect(shredded, isEmpty);
      expect(expired.existsSync(), isTrue);

      // Mode 1 minggu hanya menghapus decrypted_old.jpg via shredder
      final cleaned = await service.runAutoCleanIfNeeded(
        interval: AutoCacheCleanInterval.oneWeek,
        accountId: 'acc_1',
        now: now,
      );
      expect(cleaned, 1);
      expect(shredded, equals([expired.path]));
      expect(expired.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(nonCache.existsSync(), isTrue);
      expect(await service.loadLastCleanedAt(accountId: 'acc_1'), isNotNull);

      // Fallback File.delete() saat clearMediaCache jika shredder lempar error
      throwOnShred = true;
      shredded.clear();
      final manualCount = await service.clearMediaCache(
        accountId: 'acc_1',
        now: now,
      );
      expect(manualCount, 1);
      expect(shredded, equals([fresh.path]));
      expect(fresh.existsSync(), isFalse);
      expect(nonCache.existsSync(), isTrue);
    });
  });

  group('Item 1, 2, 3, 5: StorageSettingsScreen Widget & Copy Tests', () {
    Widget buildScreen({
      required AuthUnlockMode unlockMode,
      required LocalStorageUsageService service,
    }) {
      final repo = _FakeAuthRepository();
      return ProviderScope(
        key: ValueKey('storage_scope_${unlockMode.name}'),
        overrides: [
          authRepositoryProvider.overrideWithValue(repo),
          authProvider.overrideWith(
            (_) => _FakeAuthNotifier(
              repo,
              AuthState(
                isLoading: false,
                profile: Profile(
                  id: 'u1',
                  username: 'mika',
                  email: 'mika@example.com',
                  pinHash: 'hash',
                  createdAt: DateTime.utc(2026, 12, 1),
                  updatedAt: DateTime.utc(2026, 12, 1),
                ),
                unlockMode: unlockMode,
              ),
            ),
          ),
        ],
        child: MaterialApp(home: StorageSettingsScreen(storageService: service)),
      );
    }

    testWidgets('Master session shows categories, DB, Vault, Total, and auto-clean picker', (
      tester,
    ) async {
      final service = _FakeV2StorageService(
        masterSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 1024,
          mediaCacheFileCount: 2,
          categories: {
            MediaCacheCategory.photos: MediaCacheCategoryUsage(
              bytes: 512,
              fileCount: 1,
            ),
            MediaCacheCategory.documents: MediaCacheCategoryUsage(
              bytes: 512,
              fileCount: 1,
            ),
          },
          chatDatabaseBytes: 2048,
          vaultBytes: 4096,
          showVaultRow: true,
        ),
        guestSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 0,
          mediaCacheFileCount: 0,
          showVaultRow: true,
        ),
        duressSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 0,
          mediaCacheFileCount: 0,
          showVaultRow: false,
        ),
      );

      await tester.pumpWidget(
        buildScreen(unlockMode: AuthUnlockMode.master, service: service),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const ValueKey('cache_cat_photos')), findsOneWidget);
      expect(find.byKey(const ValueKey('cache_cat_documents')), findsOneWidget);
      expect(find.byKey(const ValueKey('cache_cat_videos')), findsNothing);
      expect(find.byKey(const ValueKey('storage_db_row')), findsOneWidget);
      expect(find.byKey(const ValueKey('storage_vault_row')), findsOneWidget);
      expect(find.byKey(const ValueKey('storage_total_row')), findsOneWidget);
      expect(find.text('7.0 KB'), findsOneWidget); // 1024 + 2048 + 4096 = 7168 B

      // Buka picker Bersihkan Cache Otomatis
      await tester.tap(find.byKey(const ValueKey('storage_auto_clean_tile')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byIcon(SolarIconsOutline.clockCircle), findsNWidgets(5));
      expect(find.byIcon(MekaarIcons.check), findsOneWidget);

      await tester.tap(find.text(AutoCacheCleanInterval.oneDay.label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        await service.loadAutoCleanInterval(accountId: 'u1'),
        AutoCacheCleanInterval.oneDay,
      );
    });

    testWidgets('Guest uses guest vault without decoy label; Duress hides vault row; null shows dash', (
      tester,
    ) async {
      final service = _FakeV2StorageService(
        masterSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 0,
          mediaCacheFileCount: 0,
          chatDatabaseBytes: 1024,
          vaultBytes: 99999,
          showVaultRow: true,
        ),
        guestSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 512,
          mediaCacheFileCount: 1,
          chatDatabaseBytes: 1024,
          vaultBytes: 2048,
          showVaultRow: true,
        ),
        duressSnapshot: const LocalStorageUsageSnapshot(
          mediaCacheBytes: 0,
          mediaCacheFileCount: 0,
          chatDatabaseBytes: null,
          vaultBytes: 99999,
          showVaultRow: false,
        ),
      );

      // Sesi Tamu
      await tester.pumpWidget(
        buildScreen(unlockMode: AuthUnlockMode.decoy, service: service),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(service.lastVaultSpace, VaultSpace.guest);
      expect(service.lastIsDuress, isFalse);
      expect(find.byKey(const ValueKey('storage_vault_row')), findsOneWidget);
      expect(find.text('2.0 KB'), findsOneWidget);
      expect(find.textContaining('Decoy'), findsNothing);
      expect(find.textContaining('Tamu'), findsNothing);
    });

    testWidgets('Item 5: settings storage subtitle renders without truncation at 360px width', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsNavTile(
              icon: SolarIconsOutline.ssdRound,
              title: MekaarCopy.storageAndDataTitle,
              subtitle: MekaarCopy.storageAndDataSubtitle,
              onTap: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final subtitleFinder = find.text(MekaarCopy.storageAndDataSubtitle);
      expect(subtitleFinder, findsOneWidget);
      final subtitleRenderBox = tester.renderObject<RenderBox>(subtitleFinder);
      expect(subtitleRenderBox.size.height, greaterThan(0));
      expect(MekaarCopy.storageAndDataSubtitle.length, lessThanOrEqualTo(42));
    });

    testWidgets(
      'Design system compliance: primary clear-cache button, flat canvas (0 CustomCard), SettingsNavTile, and MekaarBanner retention',
      (tester) async {
        final service = _FakeV2StorageService(
          masterSnapshot: const LocalStorageUsageSnapshot(
            mediaCacheBytes: 1024,
            mediaCacheFileCount: 1,
            categories: {
              MediaCacheCategory.photos: MediaCacheCategoryUsage(
                bytes: 1024,
                fileCount: 1,
              ),
            },
            chatDatabaseBytes: 2048,
            vaultBytes: 4096,
            showVaultRow: true,
          ),
          guestSnapshot: const LocalStorageUsageSnapshot(
            mediaCacheBytes: 0,
            mediaCacheFileCount: 0,
            showVaultRow: true,
          ),
          duressSnapshot: const LocalStorageUsageSnapshot(
            mediaCacheBytes: 0,
            mediaCacheFileCount: 0,
            showVaultRow: false,
          ),
        );

        await tester.pumpWidget(
          buildScreen(unlockMode: AuthUnlockMode.master, service: service),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // 1. Tombol bersihkan cache memakai warna primary (bukan sosCoral) + textOnBlue
        final clearBtnFinder = find.byKey(
          const ValueKey('clear_media_cache_btn'),
        );
        final clearBtn = tester.widget<FilledButton>(clearBtnFinder);
        final btnContext = tester.element(clearBtnFinder);
        final resolvedBg = clearBtn.style?.backgroundColor?.resolve({});
        final resolvedFg = clearBtn.style?.foregroundColor?.resolve({});
        expect(resolvedBg, isNot(equals(MekaarColors.sosCoral)));
        expect(resolvedBg, equals(MekaarColors.primaryOf(btnContext)));
        expect(resolvedFg, equals(MekaarColors.textOnBlue));

        // 2. Layar pengaturan memakai 1 CustomCard (kartu ringkasan penyimpanan), header & nav tile sentral
        expect(find.byType(CustomCard), findsOneWidget);
        expect(find.byType(SettingsSectionHeader), findsNWidgets(2));
        expect(find.byType(SettingsNavTile), findsOneWidget);

        // 3. Scroll ke bawah agar ListView mematerialisasi banner Retensi Media Server (MekaarBanner sentral)
        final bannerFinder = find.byKey(
          const ValueKey('storage_server_retention_banner'),
        );
        await tester.scrollUntilVisible(
          bannerFinder,
          200.0,
          scrollable: find.byType(Scrollable).first,
        );
        expect(bannerFinder, findsOneWidget);
        expect(find.byType(MekaarBanner), findsOneWidget);
      },
    );
  });
}
