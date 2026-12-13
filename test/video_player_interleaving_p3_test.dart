import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_controller.dart';
import 'package:mekaar_chat/core/widgets/video/mekaar_video_player_screen.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';

class _FakeNativeScreenProtection extends NativeScreenProtection {
  final List<bool> calls = <bool>[];
  bool currentEnabled = false;

  @override
  Future<void> setEnabled(bool enabled) async {
    currentEnabled = enabled;
    calls.add(enabled);
  }
}

class _P3FakeVideoAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  bool disposed = false;

  _P3FakeVideoAdapter()
      : super(
          const MekaarVideoPlaybackState(
            isInitialized: false,
            hasFirstFrame: false,
            duration: Duration(seconds: 60),
            aspectRatio: 16 / 9,
          ),
        );

  @override
  Future<void> initialize() async {
    value = value.copyWith(isInitialized: true, hasFirstFrame: true);
  }

  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true, hasFirstFrame: true);
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    value = value.copyWith(position: position);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    value = value.copyWith(playbackSpeed: speed);
  }

  @override
  Widget buildVideoView(BuildContext context) => const SizedBox.expand();

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandboxDir;
  late VideoPlaybackLifecycleService lifecycle;

  setUp(() async {
    sandboxDir = await Directory.systemTemp.createTemp('mekaar_video_p3_');
    lifecycle = VideoPlaybackLifecycleService.forTesting(
      tempDirProvider: () async => sandboxDir,
    );
  });

  tearDown(() async {
    if (await sandboxDir.exists()) {
      try {
        await sandboxDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('P3 — Perlindungan Layar & Interleaving Pemicu', () {
    testWidgets(
      'Proteksi layar aktif selama pemutar vault/viewOnce tampil dan dilepas bersih saat tutup',
      (tester) async {
        final fakeNative = _FakeNativeScreenProtection();
        final controller = ScreenProtectionController(
          repository: ScreenProtectionRepository(SupabaseService()),
          native: fakeNative,
        );

        for (final kind in [VideoPlaybackKind.vault, VideoPlaybackKind.viewOnce]) {
          fakeNative.calls.clear();
          fakeNative.currentEnabled = false;

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                screenProtectionControllerProvider.overrideWithValue(controller),
              ],
              child: MaterialApp(
                home: Builder(
                  builder: (ctx) => Scaffold(
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () {
                          MekaarVideoPlayerScreen.open(
                            ctx,
                            file: File('${sandboxDir.path}/${kind.name}.mp4'),
                            kind: kind,
                            lifecycleService: lifecycle,
                            adapterFactory: (_) => _P3FakeVideoAdapter(),
                          );
                        },
                        child: const Text('Buka'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Buka'));
          await tester.pumpAndSettle();
          expect(fakeNative.currentEnabled, isTrue);
          expect(fakeNative.calls, contains(true));

          // Tutup pemutar -> proteksi dilepas
          await tester.tap(find.byKey(const Key('video_player_back_btn')));
          await tester.pumpAndSettle();
          expect(fakeNative.currentEnabled, isFalse);
        }

        // Jika surface lain (mis. vault_screen) sudah aktif, menutup viewOnce tidak mematikannya
        await controller.enterMandatorySurface('vault_screen');
        expect(fakeNative.currentEnabled, isTrue);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              screenProtectionControllerProvider.overrideWithValue(controller),
            ],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        MekaarVideoPlayerScreen.open(
                          ctx,
                          file: File('${sandboxDir.path}/vault_sub.mp4'),
                          kind: VideoPlaybackKind.vault,
                          lifecycleService: lifecycle,
                          adapterFactory: (_) => _P3FakeVideoAdapter(),
                        );
                      },
                      child: const Text('Buka Vault'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Buka Vault'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('video_player_back_btn')));
        await tester.pumpAndSettle();
        expect(fakeNative.currentEnabled, isTrue);
      },
    );

    for (final reason in VideoInterruptionReason.values) {
      testWidgets(
        'Interleaving pemicu ${reason.name}: hentikan putar, shred berkas, dan tutup pemutar',
        (tester) async {
          final playable = await tester.runAsync(() async {
            final src = File('${sandboxDir.path}/src_${reason.name}.mp4')
              ..writeAsBytesSync([1, 2, 3, 4, 5]);
            return lifecycle.preparePlayableFile(
              mediaId: 'msg-${reason.name}',
              sourceFile: src,
              kind: VideoPlaybackKind.viewOnce,
              roomId: 'room-target',
            );
          });
          expect(playable, isNotNull);
          expect(playable!.existsSync(), isTrue);

          late _P3FakeVideoAdapter adapter;
          final fakeNative = _FakeNativeScreenProtection();
          final protectionCtrl = ScreenProtectionController(
            repository: ScreenProtectionRepository(SupabaseService()),
            native: fakeNative,
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                screenProtectionControllerProvider
                    .overrideWithValue(protectionCtrl),
              ],
              child: MaterialApp(
                home: Builder(
                  builder: (ctx) => Scaffold(
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () {
                          MekaarVideoPlayerScreen.open(
                            ctx,
                            file: playable,
                            kind: VideoPlaybackKind.viewOnce,
                            roomId: 'room-target',
                            lifecycleService: lifecycle,
                            adapterFactory: (_) {
                              adapter = _P3FakeVideoAdapter();
                              return adapter;
                            },
                            onClosed: (f, k) => lifecycle.onPlayerClosed(
                              playbackFile: f,
                              kind: k,
                            ),
                          );
                        },
                        child: const Text('Putar'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Putar'));
          await tester.pumpAndSettle();
          expect(adapter.value.isPlaying, isTrue);
          expect(fakeNative.currentEnabled, isTrue);

          // Picu interupsi
          lifecycle.notifyInterruption(reason, roomId: 'room-target');
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            if (!playable.existsSync() &&
                find.text('Putar').evaluate().isNotEmpty) {
              break;
            }
          }

          // Keadaan berhenti + adapter disposed + berkas ter-shred + proteksi dilepas + layar tertutup
          expect(adapter.value.isPlaying, isFalse);
          expect(adapter.disposed, isTrue);
          expect(playable.existsSync(), isFalse);
          expect(fakeNative.currentEnabled, isFalse);
          expect(find.text('Putar'), findsOneWidget);
        },
      );
    }

    testWidgets(
      'activeCallOverlayProvider aktif menghentikan pemutar video secara otomatis',
      (tester) async {
        final playable = (await tester.runAsync(() async {
          final src = File('${sandboxDir.path}/src_call_provider.mp4')
            ..writeAsBytesSync([9, 8, 7]);
          return lifecycle.preparePlayableFile(
            mediaId: 'msg-call-prov',
            sourceFile: src,
            kind: VideoPlaybackKind.regular,
            roomId: 'room-1',
          );
        }))!;
        late _P3FakeVideoAdapter adapter;
        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        MekaarVideoPlayerScreen.open(
                          ctx,
                          file: playable!,
                          kind: VideoPlaybackKind.regular,
                          roomId: 'room-1',
                          lifecycleService: lifecycle,
                          adapterFactory: (_) {
                            adapter = _P3FakeVideoAdapter();
                            return adapter;
                          },
                          onClosed: (f, k) => lifecycle.onPlayerClosed(
                            playbackFile: f,
                            kind: k,
                          ),
                        );
                      },
                      child: const Text('Putar'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Putar'));
        await tester.pumpAndSettle();
        expect(adapter.value.isPlaying, isTrue);

        // Simulasikan panggilan aktif masuk melalui state Riverpod
        container.read(activeCallOverlayProvider.notifier).startSession(
              const ActiveCallSession(
                callId: 'call-1',
                roomId: 'room-call',
                chatName: 'Budi',
                callerId: 'peer-1',
                receiverId: 'me',
                isCaller: false,
                callType: 'video',
                sessionKey: 'sess-1',
              ),
            );
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          if (!playable.existsSync() &&
              find.text('Putar').evaluate().isNotEmpty) {
            break;
          }
        }

        expect(adapter.value.isPlaying, isFalse);
        expect(adapter.disposed, isTrue);
        expect(playable.existsSync(), isFalse);
        expect(find.text('Putar'), findsOneWidget);
      },
    );
  });
}
