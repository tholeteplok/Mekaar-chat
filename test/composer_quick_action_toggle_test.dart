import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ChatComposer Adaptive Quick Action (Mic <-> Kamera Toggle) Tests', () {
    late TextEditingController textController;
    late FocusNode focusNode;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      textController = TextEditingController();
      focusNode = FocusNode();
    });

    tearDown(() {
      textController.dispose();
      focusNode.dispose();
    });

    Widget createHarness({
      ChatRoomThemeSpec? roomThemeSpec,
      bool canSend = true,
      bool enabled = true,
      GlobalKey<ChatComposerState>? key,
    }) {
      return ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposer(
                key: key,
                controller: textController,
                focusNode: focusNode,
                replyMessage: null,
                onCancelReply: () {},
                enabled: enabled,
                canSend: canSend,
                roomThemeSpec: roomThemeSpec,
                onSend: () {},
              ),
            ),
          ),
        ),
      );
    }

    bool hasCustomAction(WidgetTester tester, String buttonLabel, String actionLabel) {
      final node = tester.getSemantics(find.bySemanticsLabel(buttonLabel));
      final data = node.getSemanticsData();
      return data.customSemanticsActionIds?.any((id) {
            final action = CustomSemanticsAction.getAction(id);
            return action?.label == actionLabel;
          }) ??
          false;
    }

    testWidgets('Initial State: Default mode Mic, tombol mic aktif, micro-badge kamera tampil', (tester) async {
      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);

      // Micro-badge di sudut tombol aksi terlihat dengan panah ke atas
      final badge = find.byKey(const ValueKey('default_composer_switcher_badge'));
      expect(badge, findsOneWidget);
      expect(find.byIcon(SolarIconsOutline.altArrowUp), findsOneWidget);
      final badgeSize = tester.getSize(badge);
      expect(badgeSize.width, lessThan(44));
      expect(badgeSize.height, lessThan(36));

      // Pembaca layar mendapat CustomSemanticsAction pada tombol utama 48x48
      expect(find.bySemanticsLabel('Rekam suara'), findsOneWidget);
      expect(hasCustomAction(tester, 'Rekam suara', 'Beralih ke kamera'), isTrue);
    });

    testWidgets('Swipe Up Gesture: Mengubah mode dari Mic ke Kamera dan sebaliknya', (tester) async {
      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);

      // Cari tombol aksi kanan (Semantics "Rekam suara")
      final actionButton = find.bySemanticsLabel('Rekam suara');
      expect(actionButton, findsOneWidget);

      // Lakukan gestur drag ke atas (swipe up)
      await tester.drag(actionButton, const Offset(0, -60));
      await tester.pumpAndSettle();

      // State harus berubah menjadi camera
      expect(composerKey.currentState?.quickActionMode, QuickActionMode.camera);
      expect(find.bySemanticsLabel('Buka kamera'), findsOneWidget);
      expect(hasCustomAction(tester, 'Buka kamera', 'Beralih ke mikrofon'), isTrue);

      // Swipe up lagi untuk beralih kembali ke Mic
      final cameraActionButton = find.bySemanticsLabel('Buka kamera');
      await tester.drag(cameraActionButton, const Offset(0, -60));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);
      expect(find.bySemanticsLabel('Rekam suara'), findsOneWidget);
      expect(hasCustomAction(tester, 'Rekam suara', 'Beralih ke kamera'), isTrue);
    });

    testWidgets('Micro-badge visual: berada >= 8 dp di atas tombol utama, non-interaktif, dan usap ke atas menukar mode', (tester) async {
      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);

      // Tinggi tombol utama tetap 48 dp (nol layout jump)
      final mainBtnSizeEmpty = tester.getSize(find.bySemanticsLabel('Rekam suara'));
      expect(mainBtnSizeEmpty, const Size(48, 48));

      // Tap pada tengah/atas-tengah tombol utama TIDAK boleh menukar mode
      final mainRect = tester.getRect(find.bySemanticsLabel('Rekam suara'));
      await tester.tapAt(Offset(mainRect.center.dx, mainRect.top + 14));
      await tester.pumpAndSettle();
      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);

      // Micro-badge berada >= 8 dp di atas tombol utama dan bersifat penanda visual non-interaktif
      final badge = find.byKey(const ValueKey('default_composer_switcher_badge'));
      expect(badge, findsOneWidget);
      final badgeRect = tester.getRect(badge);
      expect(badgeRect.bottom, lessThanOrEqualTo(mainRect.top - 8));
      await tester.tap(badge);
      await tester.pumpAndSettle();
      expect(composerKey.currentState?.quickActionMode, QuickActionMode.mic);

      // Usap ke atas pada tombol utama menukar mode ke kamera
      await tester.drag(find.bySemanticsLabel('Rekam suara'), const Offset(0, -60));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.camera);
      expect(find.bySemanticsLabel('Buka kamera'), findsOneWidget);
    });

    testWidgets('Text Input: Micro-badge bersembunyi dan tombol aksi berubah menjadi Kirim', (tester) async {
      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('default_composer_switcher_badge')), findsOneWidget);
      expect(find.bySemanticsLabel('Rekam suara'), findsOneWidget);

      // Masukkan teks ke dalam text controller
      textController.text = 'Halo Mekaar';
      await tester.pumpAndSettle();

      // Micro-badge harus disembunyikan dan tombol utama tetap 48x48
      expect(find.byKey(const ValueKey('default_composer_switcher_badge')), findsNothing);
      expect(hasCustomAction(tester, 'Kirim pesan', 'Beralih ke kamera'), isFalse);
      expect(hasCustomAction(tester, 'Kirim pesan', 'Beralih ke mikrofon'), isFalse);
      expect(tester.getSize(find.bySemanticsLabel('Kirim pesan')), const Size(48, 48));

      // Tombol aksi berubah menjadi tombol kirim (plain)
      expect(find.bySemanticsLabel('Kirim pesan'), findsOneWidget);
      expect(find.byIcon(SolarIconsOutline.plain), findsOneWidget);

      // Hapus teks kembali kosong
      textController.clear();
      await tester.pumpAndSettle();

      // Micro-badge dan tombol mic kembali terlihat
      expect(find.byKey(const ValueKey('default_composer_switcher_badge')), findsOneWidget);
      expect(find.bySemanticsLabel('Rekam suara'), findsOneWidget);
    });

    testWidgets('Complementary Attachment Slot: Menyesuaikan opsi antara Buka Kamera dan Rekam Suara', (tester) async {
      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      // Saat mode Mic, buka attachment sheet
      final attachButton = find.byIcon(SolarIconsOutline.paperclip);
      expect(attachButton, findsOneWidget);
      await tester.tap(attachButton);
      await tester.pumpAndSettle();

      // Slot 2 harus "Buka Kamera"
      expect(find.text('Buka Kamera'), findsOneWidget);
      expect(find.text('Rekam Suara'), findsNothing);

      // Tutup sheet pertama secara deterministik dan pastikan tertutup
      Navigator.of(composerKey.currentContext!).pop();
      await tester.pumpAndSettle();
      expect(find.text('Buka Kamera'), findsNothing);

      // Alihkan mode ke Camera via usap ke atas pada tombol utama
      await tester.drag(find.bySemanticsLabel('Rekam suara'), const Offset(0, -60));
      await tester.pumpAndSettle();
      expect(composerKey.currentState?.quickActionMode, QuickActionMode.camera);

      // Buka attachment sheet lagi
      await tester.tap(attachButton);
      await tester.pumpAndSettle();

      // Sekarang Slot 2 harus "Rekam Suara" dan "Buka Kamera" tidak ada
      expect(find.text('Rekam Suara'), findsOneWidget);
      expect(find.text('Buka Kamera'), findsNothing);

      // Tutup sheet kedua sebelum test selesai untuk mencegah unclosed modal route / pending timer
      Navigator.of(composerKey.currentContext!).pop();
      await tester.pumpAndSettle();
      expect(find.text('Rekam Suara'), findsNothing);
    });

    testWidgets('Persistence: Preferensi mode Kamera dimuat dari SharedPreferences saat init', (tester) async {
      SharedPreferences.setMockInitialValues({
        'chat_composer_quick_action_mode': 'camera',
      });

      final composerKey = GlobalKey<ChatComposerState>();
      await tester.pumpWidget(createHarness(key: composerKey));
      await tester.pumpAndSettle();

      expect(composerKey.currentState?.quickActionMode, QuickActionMode.camera);
      expect(find.bySemanticsLabel('Buka kamera'), findsOneWidget);
      expect(hasCustomAction(tester, 'Buka kamera', 'Beralih ke mikrofon'), isTrue);
    });
  });
}
