import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/utils/call_history_presenter.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_painter.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  setUpAll(() async {
    await initializeDateFormatting('id_ID', null);
  });

  CallModel buildCall({
    String id = 'call-1',
    String callerId = 'user-other',
    String receiverId = 'user-me',
    String callType = 'voice',
    String status = 'ended',
    int durationSeconds = 0,
  }) {
    final ts = DateTime.parse('2026-12-14T09:15:00Z');
    return CallModel(
      id: id,
      roomId: 'room-1',
      callerId: callerId,
      receiverId: receiverId,
      callType: callType,
      status: status,
      durationSeconds: durationSeconds,
      createdAt: ts,
      updatedAt: ts,
    );
  }

  Widget wrap(Widget child, {double textScale = 1.0, ThemeData? theme}) {
    return ProviderScope(
      child: MaterialApp(
        theme: theme ?? MekaarTheme.lightTheme(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(textScale),
            ),
            child: Scaffold(body: child),
          ),
        ),
      ),
    );
  }

  group('P1 — Kartu Berkas Riwayat Panggilan dalam Bubble', () {
    testWidgets(
      'merender 4 keadaan arah (masuk, keluar, tak terjawab, ditolak) dengan ikon Solar & warna berbeda jujur',
      (tester) async {
        final cases = <({
          String name,
          CallModel call,
          bool isMe,
          String expectedType,
          String expectedStatus,
          IconData? expectedDirectionIcon,
          IconData? expectedTypeIcon,
          String? expectedSvgAsset,
        })>[
          (
            name: 'masuk terjawab',
            call: buildCall(
              callerId: 'user-other',
              receiverId: 'user-me',
              callType: 'voice',
              status: 'ended',
              durationSeconds: 125,
            ),
            isMe: false,
            expectedType: 'Panggilan suara',
            expectedStatus: '2 mnt 5 dtk',
            expectedDirectionIcon: null,
            expectedTypeIcon: null,
            expectedSvgAsset: MekaarIcons.callIncomingSvgAsset,
          ),
          (
            name: 'keluar terjawab',
            call: buildCall(
              callerId: 'user-me',
              receiverId: 'user-other',
              callType: 'video',
              status: 'ended',
              durationSeconds: 65,
            ),
            isMe: true,
            expectedType: 'Panggilan video',
            expectedStatus: '1 mnt 5 dtk',
            expectedDirectionIcon: SolarIconsBold.arrowRightUp,
            expectedTypeIcon: MekaarIcons.videocamBold,
            expectedSvgAsset: null,
          ),
          (
            name: 'tak terjawab',
            call: buildCall(
              callerId: 'user-other',
              receiverId: 'user-me',
              callType: 'video',
              status: 'missed',
            ),
            isMe: false,
            expectedType: 'Panggilan video',
            expectedStatus: 'Tak terjawab',
            expectedDirectionIcon: SolarIconsBold.closeCircle,
            expectedTypeIcon: MekaarIcons.videocamBold,
            expectedSvgAsset: null,
          ),
          (
            name: 'ditolak',
            call: buildCall(
              callerId: 'user-other',
              receiverId: 'user-me',
              callType: 'voice',
              status: 'declined',
            ),
            isMe: false,
            expectedType: 'Panggilan suara',
            expectedStatus: 'Ditolak',
            expectedDirectionIcon: null,
            expectedTypeIcon: null,
            expectedSvgAsset: MekaarIcons.callDeclinedSvgAsset,
          ),
        ];

        final recordedColors = <String, Color>{};

        for (final c in cases) {
          await tester.pumpWidget(
            wrap(
              CallHistoryBubble(
                call: c.call,
                isMe: c.isMe,
                currentUserId: 'user-me',
              ),
            ),
          );

          expect(find.byKey(const Key('call_history_inner_card')), findsOneWidget);
          expect(find.text(c.expectedType), findsOneWidget);
          expect(find.text(c.expectedStatus), findsOneWidget);
          if (c.expectedSvgAsset != null) {
            final svgIcon = tester.widget<MekaarSvgIcon>(
              find.descendant(
                of: find.byKey(const Key('call_history_direction_badge')),
                matching: find.byType(MekaarSvgIcon),
              ),
            );
            expect(svgIcon.assetPath, c.expectedSvgAsset);
            recordedColors[c.name] = svgIcon.color!;
          } else {
            expect(find.byIcon(c.expectedDirectionIcon!), findsOneWidget);
            expect(find.byIcon(c.expectedTypeIcon!), findsOneWidget);
            final badgeIcon = tester.widget<Icon>(
              find
                  .descendant(
                    of: find.byKey(const Key('call_history_direction_badge')),
                    matching: find.byType(Icon),
                  )
                  .first,
            );
            recordedColors[c.name] = badgeIcon.color!;
          }
        }

        expect(
          recordedColors['masuk terjawab'],
          isNot(equals(recordedColors['keluar terjawab'])),
        );
        expect(
          recordedColors['masuk terjawab'],
          isNot(equals(recordedColors['tak terjawab'])),
        );
        expect(
          recordedColors['keluar terjawab'],
          isNot(equals(recordedColors['tak terjawab'])),
        );
      },
    );

    testWidgets('bubble riwayat tidak berbalik sisi', (tester) async {
      final outgoing = buildCall(
        id: 'call-out',
        callerId: 'user-me',
        receiverId: 'user-other',
        status: 'ended',
        durationSeconds: 30,
      );
      final incoming = buildCall(
        id: 'call-in',
        callerId: 'user-other',
        receiverId: 'user-me',
        status: 'missed',
      );

      // Sengaja kirim isMe terbalik; currentUserId wajib menjaga sisi tetap konsisten
      await tester.pumpWidget(
        wrap(
          Column(
            children: [
              CallHistoryBubble(
                key: const Key('out_bubble'),
                call: outgoing,
                isMe: false,
                currentUserId: 'user-me',
              ),
              CallHistoryBubble(
                key: const Key('in_bubble'),
                call: incoming,
                isMe: true,
                currentUserId: 'user-me',
              ),
            ],
          ),
        ),
      );

      final outAlign = tester.widget<Align>(
        find
            .descendant(
              of: find.byKey(const Key('out_bubble')),
              matching: find.byType(Align),
            )
            .first,
      );
      final inAlign = tester.widget<Align>(
        find
            .descendant(
              of: find.byKey(const Key('in_bubble')),
              matching: find.byType(Align),
            )
            .first,
      );

      expect(outAlign.alignment, Alignment.centerRight);
      expect(inAlign.alignment, Alignment.centerLeft);
    });

    testWidgets(
      'mempertahankan bubble berparuh/ekor sesuai tema (bukan BubbleTailType.none) pada tema default dan tema ber-outline (Comic, Pixel, Neuro)',
      (tester) async {
        final call = buildCall(
          callerId: 'user-other',
          receiverId: 'user-me',
          status: 'ended',
          durationSeconds: 45,
        );

        for (final preset in [
          ChatThemePreset.mekaar,
          ChatThemePreset.comic,
          ChatThemePreset.pixel,
          ChatThemePreset.neuro,
        ]) {
          late ChatBubbleSpec expectedSpec;
          await tester.pumpWidget(
            wrap(
              Builder(
                builder: (context) {
                  expectedSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference(preset: preset),
                    context,
                    isMe: false,
                  );
                  return CallHistoryBubble(
                    call: call,
                    isMe: false,
                    currentUserId: 'user-me',
                    bubbleSpec: expectedSpec,
                  );
                },
              ),
            ),
          );

          final container = tester.widget<ThemedBubbleContainer>(
            find.byType(ThemedBubbleContainer),
          );
          expect(container.spec.tailType, expectedSpec.tailType);
          expect(container.spec.tailType, isNot(BubbleTailType.none));

          final painter = ThemedBubblePainter(
            spec: container.spec,
            isMe: false,
          );
          final path = painter.buildUnifiedPathForTest(const Size(240, 80));
          expect(path.getBounds(), const Rect.fromLTWH(0, 0, 240, 80));
        }
      },
    );

    testWidgets(
      'kontras label arah dan ikon badge >= 4.5:1 di kedua sisi (pengirim bubble biru & penerima bubble putih)',
      (tester) async {
        final scenarios = <({bool isMe, String status, int duration})>[
          (isMe: true, status: 'ended', duration: 90),
          (isMe: true, status: 'missed', duration: 0),
          (isMe: true, status: 'declined', duration: 0),
          (isMe: false, status: 'ended', duration: 90),
          (isMe: false, status: 'missed', duration: 0),
          (isMe: false, status: 'declined', duration: 0),
        ];

        for (final s in scenarios) {
          final call = buildCall(
            callerId: s.isMe ? 'user-me' : 'user-other',
            receiverId: s.isMe ? 'user-other' : 'user-me',
            status: s.status,
            durationSeconds: s.duration,
          );

          late ChatBubbleSpec spec;
          late Color canvasBg;
          await tester.pumpWidget(
            wrap(
              Builder(
                builder: (context) {
                  canvasBg = MekaarColors.backgroundOf(context);
                  spec = ChatPresetResolver.getBubbleSpec(
                    const ChatThemePreference(preset: ChatThemePreset.mekaar),
                    context,
                    isMe: s.isMe,
                  );
                  return CallHistoryBubble(
                    call: call,
                    isMe: s.isMe,
                    currentUserId: 'user-me',
                    bubbleSpec: spec,
                  );
                },
              ),
            ),
          );

          expect(
            find.byKey(const Key('call_history_inner_card')),
            findsOneWidget,
          );
          final compositedBubble = Color.alphaBlend(
            spec.backgroundColor,
            canvasBg,
          );
          final compositedCard = compositedBubble;
          final presented = CallHistoryPresenter.resolve(
            call,
            isOutgoing: s.isMe,
          );

          final statusText = tester.widget<Text>(
            find.text(presented.compactStatusLabel),
          );
          final labelContrast = MekaarColors.contrastRatio(
            statusText.style!.color!,
            compositedCard,
          );
          expect(
            labelContrast,
            greaterThanOrEqualTo(4.5),
            reason:
                'Kontras label kurang pada isMe=${s.isMe} status=${s.status}: $labelContrast',
          );

          final badgeContainer = tester.widget<Container>(
            find.byKey(const Key('call_history_direction_badge')),
          );
          final badgeOverlay =
              (badgeContainer.decoration as BoxDecoration).color!;
          final compositedBadge = Color.alphaBlend(
            badgeOverlay,
            compositedCard,
          );
          final badgeSvgIcon = tester.widget<MekaarSvgIcon>(
            find.descendant(
              of: find.byKey(const Key('call_history_direction_badge')),
              matching: find.byType(MekaarSvgIcon),
            ),
          );
          final badgeContrast = MekaarColors.contrastRatio(
            badgeSvgIcon.color!,
            compositedBadge,
          );
          expect(
            badgeContrast,
            greaterThanOrEqualTo(4.5),
            reason:
                'Kontras ikon badge kurang pada isMe=${s.isMe} status=${s.status}: $badgeContrast',
          );
        }
      },
    );

    testWidgets(
      'ketuk kartu memanggil balik jenis sama pada non-vault dan diblokir pada ruang vault',
      (tester) async {
        var tappedCount = 0;
        final videoCall = buildCall(
          callerId: 'user-other',
          receiverId: 'user-me',
          callType: 'video',
          status: 'missed',
        );

        // 1. Non-vault -> panggil balik terpanggil
        await tester.pumpWidget(
          wrap(
            CallHistoryBubble(
              call: videoCall,
              isMe: false,
              currentUserId: 'user-me',
              isVaulted: false,
              onCallBack: () => tappedCount++,
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('call_history_inner_card')));
        await tester.pump();
        expect(tappedCount, 1);

        // 2. Vault -> ketuk kartu tidak memanggil balik
        await tester.pumpWidget(
          wrap(
            CallHistoryBubble(
              call: videoCall,
              isMe: false,
              currentUserId: 'user-me',
              isVaulted: true,
              onCallBack: () => tappedCount++,
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('call_history_inner_card')));
        await tester.pump();
        expect(tappedCount, 1);
      },
    );

    testWidgets(
      'aman pada chat grup (senderName) dan skala teks 2.0x tanpa overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());

        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        try {
          FlutterError.onError = (d) => errors.add(d);

          final groupCall = buildCall(
            callerId: 'user-other',
            receiverId: 'user-me',
            callType: 'video',
            status: 'ended',
            durationSeconds: 3661,
          );

          await tester.pumpWidget(
            wrap(
              Builder(
                builder: (context) {
                  final comicSpec = ChatPresetResolver.getBubbleSpec(
                    const ChatThemePreference(preset: ChatThemePreset.comic),
                    context,
                    isMe: false,
                  );
                  return CallHistoryBubble(
                    call: groupCall,
                    isMe: false,
                    currentUserId: 'user-me',
                    senderName: 'Siti Aminah (Grup Keluarga)',
                    bubbleSpec: comicSpec,
                  );
                },
              ),
              textScale: 2.0,
            ),
          );
          await tester.pumpAndSettle();
        } finally {
          FlutterError.onError = prevOnError;
        }

        expect(find.text('Siti Aminah (Grup Keluarga)'), findsOneWidget);
        expect(find.text('Panggilan video'), findsOneWidget);
        expect(find.text('1 jam 1 mnt'), findsOneWidget);
        expect(
          errors.where((e) => e.toString().contains('overflowed')),
          isEmpty,
        );
      },
    );
  });
}
