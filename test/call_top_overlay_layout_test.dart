import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';

void main() {
  group('CallTopOverlayStack anti-overlap geometri', () {
    for (final scenario in const [
      (name: 'portrait normal', size: Size(390, 844), textScale: 1.0),
      (name: 'layar pendek', size: Size(360, 640), textScale: 1.0),
      (name: 'landscape', size: Size(800, 360), textScale: 1.0),
      (name: 'textScaler besar', size: Size(390, 844), textScale: 1.6),
    ]) {
      testWidgets('tidak overlap pada ${scenario.name}', (tester) async {
        tester.view.physicalSize = scenario.size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: MediaQuery(
              data: MediaQueryData(
                size: scenario.size,
                textScaler: TextScaler.linear(scenario.textScale),
              ),
              child: Scaffold(
                body: Stack(
                  children: [
                    Positioned(
                      top: 64,
                      left: 20,
                      right: 20,
                      bottom: 136,
                      child: SafeArea(
                        bottom: false,
                        child: CallTopOverlayStack(
                          showRemoteVideo: false,
                          isVideoCall: true,
                          isVideoOn: true,
                          isReconnecting: true,
                          remoteMicMuted: true,
                          isWeakConnection: true,
                          isVideoPausedByWeakSignal: true,
                          showDataSaverSuggestion: true,
                          chatName: 'Alice',
                          reconnectingLabel: 'Menyambungkan ulang...',
                          onAcceptDataSaver: () {},
                          onDismissDataSaver: () {},
                          avatarSection: Column(
                            key: const Key('call_remote_avatar_block'),
                            mainAxisSize: MainAxisSize.min,
                            children: const [
                              SizedBox(width: 110, height: 110),
                              SizedBox(height: 24),
                              Text('Terhubung (00:45)'),
                              SizedBox(height: 6),
                              Text('Alice'),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final statusRect = tester.getRect(
          find.byKey(const Key('call_top_status_column')),
        );
        final avatarRect = tester.getRect(
          find.byKey(const Key('call_remote_avatar_block')),
        );
        expect(
          statusRect.bottom,
          lessThanOrEqualTo(avatarRect.top),
          reason:
              'Banner status atas (${statusRect.bottom}) tidak boleh menimpa blok avatar (${avatarRect.top})',
        );
      });
    }
  });
}
