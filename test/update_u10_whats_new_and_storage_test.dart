import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/update_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final updateService = UpdateService();
  const int mb = 1024 * 1024;

  group('U-10 Cek Ruang Kosong Sebelum Unduh APK', () {
    test('Margin menggunakan max(10%, 100 MB) untuk APK kecil & besar', () {
      // APK 55 MB -> 10% = 5.5 MB < 100 MB -> margin 100 MB -> 155 MB
      expect(
        UpdateService.computeRequiredStorageBytes(expectedTotalBytes: 55 * mb),
        155 * mb,
      );

      // APK 1.2 GB (1200 MB) -> 10% = 120 MB > 100 MB -> margin 120 MB -> 1320 MB
      expect(
        UpdateService.computeRequiredStorageBytes(
          expectedTotalBytes: 1200 * mb,
        ),
        1320 * mb,
      );

      // Expected size <= 0 -> 0
      expect(
        UpdateService.computeRequiredStorageBytes(expectedTotalBytes: 0),
        0,
      );
    });

    test('Perhitungan resume mengurangi byte yang sudah terunduh', () {
      // Total 55 MB, sudah ada 40 MB -> sisa 15 MB + margin 100 MB = 115 MB
      expect(
        UpdateService.computeRequiredStorageBytes(
          expectedTotalBytes: 55 * mb,
          existingBytes: 40 * mb,
        ),
        115 * mb,
      );
    });

    test('checkStorageSpaceForUpdate menolak dengan pesan berangka saat kurang',
        () async {
      final result = await updateService.checkStorageSpaceForUpdate(
        expectedTotalBytes: 55 * mb,
        availableBytesOverride: 80 * mb,
      );

      expect(result.hasEnoughSpace, isFalse);
      expect(result.requiredBytes, 155 * mb);
      expect(result.availableBytes, 80 * mb);
      expect(result.errorMessage, isNotNull);
      expect(result.errorMessage, contains('155.0 MB'));
      expect(result.errorMessage, contains('80.0 MB'));
      expect(result.errorMessage, contains('155.0 MB'));
      expect(result.errorMessage, contains('80.0 MB'));
      expect(result.errorMessage, contains('Penyimpanan kurang'));
      expect(result.errorMessage, contains('tersedia 80.0 MB'));
    });

    test('checkStorageSpaceForUpdate lolos saat ruang cukup atau null (fail-open)',
        () async {
      final okExact = await updateService.checkStorageSpaceForUpdate(
        expectedTotalBytes: 55 * mb,
        availableBytesOverride: 155 * mb,
      );
      expect(okExact.hasEnoughSpace, isTrue);
      expect(okExact.errorMessage, isNull);

      final failOpen = await updateService.checkStorageSpaceForUpdate(
        expectedTotalBytes: 55 * mb,
        availableBytesOverride: null,
      );
      expect(failOpen.hasEnoughSpace, isTrue);
    });

    test('downloadApk gagal dengan pesan berangka sebelum membuka koneksi HTTP',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('mekaar_u10_test_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);

      try {
        await expectLater(
          () => updateService.downloadApk(
            downloadUrl:
                'https://github.com/tholeteplok/Mekaar_chat/releases/download/v2.0.0/app.apk',
            version: '2.0.0+10',
            expectedTotalBytes: 55 * mb,
            availableStorageBytesOverride: 90 * mb,
            onProgress: (_, _, _) {},
          ),
          throwsA(
            predicate<Object>(
              (e) =>
                  e.toString().contains('155.0 MB') &&
                  e.toString().contains('90.0 MB') &&
                  e.toString().contains('155.0 MB') &&
                  e.toString().contains('90.0 MB'),
            ),
          ),
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });
}
