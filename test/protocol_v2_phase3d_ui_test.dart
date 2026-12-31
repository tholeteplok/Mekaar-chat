import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';

void main() {
  testWidgets('E2eeSecurityChip menampilkan status v2Ready & v2DowngradeBlocked',
      (tester) async {
    var safetyTapped = false;
    var retryTapped = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              E2eeSecurityChip(
                status: E2eeRoomStatus.v2Ready,
                onShowSafetyNumber: () => safetyTapped = true,
              ),
              E2eeSecurityChip(
                status: E2eeRoomStatus.v2DowngradeBlocked,
                onRetry: () => retryTapped = true,
              ),
              const E2eeSecurityChip(
                status: E2eeRoomStatus.v2ReadyFallback,
              ),
              E2eeSecurityChip(
                status: E2eeRoomStatus.v2BootstrapFailed,
                onRetry: () => retryTapped = true,
              ),
              E2eeSecurityChip(
                status: E2eeRoomStatus.v2IdentityFrozen,
                onShowSafetyNumber: () => safetyTapped = true,
              ),
              E2eeSecurityChip(
                status: E2eeRoomStatus.v2IdentityFrozen,
                isPeerVerified: true,
                onShowSafetyNumber: () => safetyTapped = true,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Terenkripsi PQC + Ratchet (v2)'), findsOneWidget);
    expect(find.text('Enkripsi v2 terkunci (tidak turun ke v1)'), findsOneWidget);
    expect(
      find.text('Terenkripsi PQC + Ratchet (v2 • Kunci Cadangan)'),
      findsOneWidget,
    );
    expect(find.text('Inisialisasi enkripsi v2 gagal'), findsOneWidget);
    expect(
      find.text('Kunci keamanan berubah (Pengiriman dibekukan)'),
      findsOneWidget,
    );
    expect(
      find.text('Kunci terverifikasi berubah (Pengiriman dibekukan)'),
      findsOneWidget,
    );

    await tester.tap(find.text('Terenkripsi PQC + Ratchet (v2)'));
    await tester.pump();
    expect(safetyTapped, isTrue);

    safetyTapped = false;
    await tester.tap(find.text('Tinjau').first);
    await tester.pump();
    expect(safetyTapped, isTrue);

    await tester.tap(find.text('Coba Lagi').first);
    await tester.pump();
    expect(retryTapped, isTrue);
  });

  testWidgets('SafetyNumberSheet menampilkan 12 grup & tombol verifikasi',
      (tester) async {
    const number =
        '11111 22222 33333 44444 55555 66666 77777 88888 99999 00000 12345 67890';
    var marked = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => SafetyNumberSheet.show(
                context,
                peerDisplayName: 'Bob',
                safetyNumber: number,
                onMarkVerified: () => marked = true,
              ),
              child: const Text('Buka'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Buka'));
    await tester.pumpAndSettle();

    expect(find.text('Nomor Keamanan'), findsOneWidget);
    expect(find.text('11111'), findsOneWidget);
    expect(find.text('67890'), findsOneWidget);

    await tester.tap(find.text('Tandai Terverifikasi'));
    await tester.pump();
    expect(marked, isTrue);
  });
}
