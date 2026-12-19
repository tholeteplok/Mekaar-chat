import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/utils/call_history_presenter.dart';
import 'package:mekaar_chat/core/widgets/mekaar_in_app_notification_banner.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    await initializeDateFormatting('id_ID', null);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PushNotificationService.syncAppLocked(false);
  });

  tearDown(() async {
    MekaarInAppNotificationBanner.dismiss();
    await PushNotificationService.syncAppLocked(true);
  });

  group('P2 — Konsistensi Label & Ikon Bersama Riwayat Panggilan', () {
    testWidgets(
      'CallHistoryBubble, CallModel.getDisplayStatus, dan CallHistoryPresenter memakai label bersama yang identik',
      (tester) async {
        final now = DateTime.parse('2026-12-14T09:15:00Z');
        final samples = <({CallModel call, bool isOutgoing})>[
          (
            call: CallModel(
              id: 'c1',
              roomId: 'r1',
              callerId: 'other',
              receiverId: 'me',
              callType: 'voice',
              status: 'ended',
              durationSeconds: 95,
              createdAt: now,
              updatedAt: now,
            ),
            isOutgoing: false,
          ),
          (
            call: CallModel(
              id: 'c2',
              roomId: 'r1',
              callerId: 'me',
              receiverId: 'other',
              callType: 'video',
              status: 'ended',
              durationSeconds: 45,
              createdAt: now,
              updatedAt: now,
            ),
            isOutgoing: true,
          ),
          (
            call: CallModel(
              id: 'c3',
              roomId: 'r1',
              callerId: 'other',
              receiverId: 'me',
              callType: 'video',
              status: 'missed',
              createdAt: now,
              updatedAt: now,
            ),
            isOutgoing: false,
          ),
          (
            call: CallModel(
              id: 'c4',
              roomId: 'r1',
              callerId: 'other',
              receiverId: 'me',
              callType: 'voice',
              status: 'declined',
              createdAt: now,
              updatedAt: now,
            ),
            isOutgoing: false,
          ),
        ];

        for (final s in samples) {
          final presented = CallHistoryPresenter.resolve(
            s.call,
            isOutgoing: s.isOutgoing,
          );
          expect(
            s.call.getDisplayStatus(s.isOutgoing),
            presented.statusLabel,
          );

          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: MekaarTheme.lightTheme(),
                home: Scaffold(
                  body: CallHistoryBubble(
                    call: s.call,
                    isMe: s.isOutgoing,
                    currentUserId: 'me',
                  ),
                ),
              ),
            ),
          );

          expect(find.text(presented.typeLabel), findsOneWidget);
          expect(find.text(presented.compactStatusLabel), findsOneWidget);
          if (s.call.isVideo) {
            expect(find.byIcon(MekaarIcons.videocamBold), findsOneWidget);
          } else {
            final svgIcon = tester.widget<MekaarSvgIcon>(
              find.byKey(
                ValueKey('call_direction_svg_${presented.direction.name}'),
              ),
            );
            expect(svgIcon.assetPath, presented.directionSvgAsset);
          }
        }
      },
    );

    testWidgets(
      'notifikasi panggilan tak terjawab memakai judul dan isi dari CallHistoryPresenter',
      (tester) async {
        NotificationService.overrideNotificationsEnabled = true;

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: AppNavigator.navigatorKey,
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        );
        await tester.pumpAndSettle();

        await NotificationService.showMissedCallNotification(
          callerName: 'Mika',
          callType: 'voice',
          roomId: 'room-1',
          callId: 'call-voice-1',
          callerId: 'u-mika',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          find.text(
            CallHistoryPresenter.missedCallNotificationTitle(isVideo: false),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            CallHistoryPresenter.missedCallNotificationBody(
              callerName: 'Mika',
              isVideo: false,
            ),
          ),
          findsOneWidget,
        );

        MekaarInAppNotificationBanner.dismiss();
        await tester.pumpAndSettle();
      },
    );

    test('grep label lama di lib/ == nol', () {
      const legacyLabels = <String>[
        'Terhubung •',
        'Panggilan Tak Terjawab',
        'Panggilan dibatalkan',
      ];
      final libDir = Directory('lib');
      final violations = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final trimmed = lines[i].trimLeft();
          if (trimmed.startsWith('//')) continue;
          for (final legacy in legacyLabels) {
            if (lines[i].contains(legacy)) {
              violations.add('${entity.path}:${i + 1}: mengandung "$legacy"');
            }
          }
        }
      }
      expect(violations, isEmpty);
    });
  });
}
