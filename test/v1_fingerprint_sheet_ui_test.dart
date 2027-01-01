import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';

const _peerFp64 =
    'A1B2 C3D4 E5F6 0718 293A 4B5C 6D7E 8F90 1122 3344 5566 7788 99AA BBCC DDEE FF00';
const _ed25519Fp64 =
    'F0E1 D2C3 B4A5 9687 7869 5A4B 3C2D 1E0F 0011 2233 4455 6677 8899 AABB CCDD EEFF';
const _ownLocalFp64 =
    '1234 5678 9ABC DEF0 1234 5678 9ABC DEF0 1111 2222 3333 4444 5555 6666 7777 8888';
const _ownServerConflictFp64 =
    '9876 5432 10FE DCBA 9876 5432 10FE DCBA AAAA BBBB CCCC DDDD EEEE FFFF 0000 1111';

OwnIdentityFingerprintStatus _syncedStatus() => OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.synced,
      localFingerprint: _ownLocalFp64,
      serverFingerprint: _ownLocalFp64,
    );

OwnIdentityFingerprintStatus _conflictStatus() => OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.conflictWithServer,
      localFingerprint: _ownLocalFp64,
      serverFingerprint: _ownServerConflictFp64,
    );

int _countTextLines(WidgetTester tester, Finder finder) {
  final widget = tester.widget<Text>(finder);
  final element = tester.element(finder);
  final media = MediaQuery.of(element);
  final style = DefaultTextStyle.of(element).style.merge(widget.style);
  final box = tester.renderObject<RenderBox>(finder);
  final tp = TextPainter(
    text: TextSpan(text: widget.data, style: style),
    textDirection: TextDirection.ltr,
    textScaler: media.textScaler,
  )..layout(maxWidth: box.size.width + 0.5);
  return tp.computeLineMetrics().length;
}

Future<void> _openSheet(
  WidgetTester tester, {
  Size size = const Size(360, 640),
  double textScale = 1.0,
  Brightness brightness = Brightness.light,
  bool isVerified = false,
  bool hasChanged = false,
  OwnIdentityFingerprintStatus? ownStatus,
  Future<void> Function()? onVerify,
  Future<void> Function()? onRevoke,
  Future<void> Function()? onResolveOwnConflict,
  NavigatorObserver? navigatorObserver,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      navigatorObservers: [if (navigatorObserver != null) navigatorObserver],
      theme: brightness == Brightness.dark
          ? MekaarTheme.darkTheme()
          : MekaarTheme.lightTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => SafetyNumberSheet.showV1FingerprintVerificationDialog(
              context,
              peerFingerprint: _peerFp64,
              ed25519Fingerprint: _ed25519Fp64,
              isVerified: isVerified,
              hasChanged: hasChanged,
              ownStatus: ownStatus ?? _syncedStatus(),
              onVerify: onVerify,
              onRevoke: onRevoke,
              onResolveOwnConflict: onResolveOwnConflict,
            ),
            child: const Text('Buka'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Buka'));
  await tester.pumpAndSettle();
}

class _PopOrderObserver extends NavigatorObserver {
  final VoidCallback onPopped;
  _PopOrderObserver(this.onPopped);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    onPopped();
    super.didPop(route, previousRoute);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final clipboardLog = <String>[];

  setUp(() {
    clipboardLog.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        final text = args?['text']?.toString() ?? '';
        clipboardLog.add(text);
        return null;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('sidik_jari_v1_sheet_lebar_penuh_judul_satu_baris',
      (tester) async {
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.3,
      ownStatus: _syncedStatus(),
    );

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(MekaarBottomSheet), findsOneWidget);

    final sheetRect = tester.getRect(find.byType(MekaarBottomSheet));
    expect(sheetRect.width, equals(360));

    final titleFinder = find.text('Verifikasi Enkripsi');
    expect(titleFinder, findsOneWidget);
    expect(_countTextLines(tester, titleFinder), equals(1));
    final err = tester.takeException();
    if (err is FlutterError) {
      debugPrint(err.toStringDeep());
    }
    expect(err, isNull);
  });

  testWidgets('sidik_jari_v1_synced_satu_blok_tanpa_duplikasi', (tester) async {
    await _openSheet(
      tester,
      isVerified: true,
      ownStatus: _syncedStatus(),
    );

    expect(find.text('Lokal & Server (sama)'), findsOneWidget);
    expect(find.text('Lokal'), findsNothing);
    expect(find.text('Server'), findsNothing);
    expect(find.text('Selaras dengan server'), findsOneWidget);

    final expectedGrid =
        SafetyNumberSheet.formatFingerprintGrid4xN(_ownLocalFp64);
    expect(find.text(expectedGrid), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_konflik_dua_blok_berlabel', (tester) async {
    await _openSheet(
      tester,
      hasChanged: true,
      ownStatus: _conflictStatus(),
      onResolveOwnConflict: () async {},
    );

    expect(find.text('Lokal & Server (sama)'), findsNothing);
    expect(find.text('Lokal'), findsOneWidget);
    expect(find.text('Server'), findsOneWidget);
    expect(find.text('Berbeda dengan kunci server aktif'), findsOneWidget);

    expect(
      find.text(SafetyNumberSheet.formatFingerprintGrid4xN(_ownLocalFp64)),
      findsOneWidget,
    );
    expect(
      find.text(
        SafetyNumberSheet.formatFingerprintGrid4xN(_ownServerConflictFp64),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_label_kartu_tidak_terjepit_badge', (tester) async {
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.3,
      hasChanged: true,
      ownStatus: _conflictStatus(),
      onResolveOwnConflict: () async {},
    );

    expect(
      _countTextLines(tester, find.text('Sidik Jari Lawan Bicara')),
      equals(1),
    );
    expect(
      _countTextLines(tester, find.text('Sidik Jari Perangkat Saya')),
      equals(1),
    );
    expect(tester.takeException(), isNull);

    // Tutup sheet pertama sebelum menguji dialog konflik identitas.
    await tester.tap(find.byKey(MekaarBottomSheet.closeButtonKey));
    await tester.pumpAndSettle();

    // Periksa juga dialog konflik identitas yang memakai kartu sama.
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: MekaarTheme.lightTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.3),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => SafetyNumberSheet.showV1IdentityConflictDialog(
                context,
                status: _conflictStatus(),
              ),
              child: const Text('Konflik'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Konflik'));
    await tester.pumpAndSettle();

    expect(
      _countTextLines(tester, find.text('Sidik Jari Perangkat Saya')),
      equals(1),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_grid_empat_kelompok_per_baris', (tester) async {
    await _openSheet(tester, ownStatus: _syncedStatus());

    final formattedPeer = SafetyNumberSheet.formatFingerprintGrid4xN(_peerFp64);
    final rows = formattedPeer.split('\n');
    expect(rows.length, equals(4));
    for (final row in rows) {
      final groups = row.split(RegExp(r'\s+'));
      expect(groups.length, equals(4));
      for (final g in groups) {
        expect(g.length, equals(4));
      }
    }

    expect(find.text(formattedPeer), findsOneWidget);
    await tester.tap(find.byTooltip('Salin sidik jari lawan bicara'));
    await tester.pump();
    expect(clipboardLog, contains(_peerFp64));
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_aksi_terlihat_tanpa_scroll_360x640',
      (tester) async {
    // 1. Belum diverifikasi -> Tandai Terverifikasi terlihat & pop-then-callback
    final events = <String>[];
    final navObserver = _PopOrderObserver(() => events.add('popped'));
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.0,
      isVerified: false,
      ownStatus: _syncedStatus(),
      navigatorObserver: navObserver,
      onVerify: () async {
        events.add('verify_cb');
      },
    );
    final verifyBtn = find.widgetWithText(FilledButton, 'Tandai Terverifikasi');
    expect(verifyBtn, findsOneWidget);
    final verifyRect = tester.getRect(verifyBtn);
    expect(verifyRect.bottom, lessThanOrEqualTo(640));
    expect(verifyRect.height, greaterThanOrEqualTo(MekaarSizes.touchTargetMin));
    await tester.tap(verifyBtn);
    await tester.pumpAndSettle();
    expect(events, equals(['popped', 'verify_cb']));
    expect(tester.takeException(), isNull);

    // 2. Sudah diverifikasi -> Cabut Verifikasi terlihat & pop-then-callback
    events.clear();
    final navObserver2 = _PopOrderObserver(() => events.add('popped'));
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.0,
      isVerified: true,
      ownStatus: _syncedStatus(),
      navigatorObserver: navObserver2,
      onRevoke: () async {
        events.add('revoke_cb');
      },
    );
    final revokeBtn = find.widgetWithText(TextButton, 'Cabut Verifikasi');
    expect(revokeBtn, findsOneWidget);
    final revokeRect = tester.getRect(revokeBtn);
    expect(revokeRect.bottom, lessThanOrEqualTo(640));
    expect(revokeRect.height, greaterThanOrEqualTo(MekaarSizes.touchTargetMin));
    await tester.tap(revokeBtn);
    await tester.pumpAndSettle();
    expect(events, equals(['popped', 'revoke_cb']));
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_ed25519_terlipat_dapat_dibuka_dan_disalin',
      (tester) async {
    await _openSheet(tester, ownStatus: _syncedStatus());

    final formattedEd =
        SafetyNumberSheet.formatFingerprintGrid4xN(_ed25519Fp64);
    expect(find.text(formattedEd), findsNothing);

    await tester.ensureVisible(find.text('Identitas Grup (Ed25519)'));
    await tester.tap(find.text('Identitas Grup (Ed25519)'));
    await tester.pumpAndSettle();

    expect(find.text(formattedEd), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('Salin identitas grup Ed25519'));
    await tester.tap(find.byTooltip('Salin identitas grup Ed25519'));
    await tester.pump();
    expect(clipboardLog, contains(_ed25519Fp64));
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidik_jari_v1_tanpa_overflow_textscaler_1_3', (tester) async {
    for (final size in const [Size(360, 640), Size(390, 844)]) {
      for (final brightness in Brightness.values) {
        for (final isConflict in const [false, true]) {
          await _openSheet(
            tester,
            size: size,
            textScale: 1.3,
            brightness: brightness,
            isVerified: !isConflict,
            hasChanged: isConflict,
            ownStatus: isConflict ? _conflictStatus() : _syncedStatus(),
            onRevoke: () async {},
            onResolveOwnConflict: () async {},
          );
          await tester.ensureVisible(find.text('Identitas Grup (Ed25519)'));
          await tester.tap(find.text('Identitas Grup (Ed25519)'));
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason:
                'Overflow pada size=$size brightness=$brightness conflict=$isConflict',
          );
          await tester.tap(find.byKey(MekaarBottomSheet.closeButtonKey));
          await tester.pumpAndSettle();
        }
      }
    }
  });

  testWidgets('golden_v1_fingerprint_sheet_dark_verified_synced',
      (tester) async {
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.0,
      brightness: Brightness.dark,
      isVerified: true,
      hasChanged: false,
      ownStatus: _syncedStatus(),
      onRevoke: () async {},
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/v1_fingerprint_sheet_dark_verified_synced.png'),
    );
  });

  testWidgets('golden_v1_fingerprint_sheet_light_changed_conflict',
      (tester) async {
    await _openSheet(
      tester,
      size: const Size(360, 640),
      textScale: 1.0,
      brightness: Brightness.light,
      isVerified: false,
      hasChanged: true,
      ownStatus: _conflictStatus(),
      onResolveOwnConflict: () async {},
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile(
        'goldens/v1_fingerprint_sheet_light_changed_conflict.png',
      ),
    );
  });
}
