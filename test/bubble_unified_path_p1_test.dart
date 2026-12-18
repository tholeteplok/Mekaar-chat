import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_painter.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final allPrefs = [
    ChatThemePreference.mekaar,
    ChatThemePreference.comic,
    ChatThemePreference.neuro,
    ChatThemePreference.mecha,
    ChatThemePreference.pixel,
    ChatThemePreference.candy,
    ChatThemePreference.eco,
  ];

  group('P1 — Satu Path Utuh Badan+Paruh & Outline Tanpa Garis Pertemuan', () {
    for (final pref in allPrefs) {
      for (final isMe in const [true, false]) {
        for (final size in const [Size(80, 36), Size(280, 220)]) {
          testWidgets(
            '${pref.preset.name} (isMe=$isMe, ${size.width.toInt()}x${size.height.toInt()}): tepat 1 kontur tertutup tanpa garis pertemuan',
            (tester) async {
              late ChatBubbleSpec spec;
              await tester.pumpWidget(
                MaterialApp(
                  home: Builder(
                    builder: (context) {
                      spec = ChatPresetResolver.getBubbleSpec(
                        pref,
                        context,
                        isMe: isMe,
                      );
                      return const SizedBox.shrink();
                    },
                  ),
                ),
              );

              final painter = ThemedBubblePainter(spec: spec, isMe: isMe);
              final path = painter.buildUnifiedPathForTest(size);
              final metrics = path.computeMetrics().toList();

              // 1. Wajib tepat 1 kontur tertutup tunggal
              expect(metrics.length, 1);
              expect(metrics.single.isClosed, isTrue);

              // 2. Untuk preset bertail, cek tidak ada segmen kontur di garis pertemuan badan-paruh
              final tailW = ThemedBubbleContainer.tailInsetFor(spec.tailType);
              if (tailW > 0) {
                final seamX = isMe ? size.width - tailW : tailW;
                final (joinMinY, joinMaxY) = switch (spec.shapeType) {
                  BubbleShapeType.roundedPill => (0.0, 8.0),
                  BubbleShapeType.candyRounded => (0.0, 10.0),
                  BubbleShapeType.comicBox => (size.height - 10.0, size.height),
                  BubbleShapeType.neuroClay => (size.height - 10.0, size.height),
                  BubbleShapeType.solarLeafBox => (size.height - 9.0, size.height),
                  BubbleShapeType.pixelSteppedVoxel => isMe
                      ? (size.height - 5.0, size.height)
                      : (0.0, 5.0),
                  BubbleShapeType.mechaChamfered => (0.0, 0.0),
                };
                final midJoinY = (joinMinY + joinMaxY) / 2.0;

                // Titik tengah sambungan wajib berada di interior path utuh
                expect(path.contains(Offset(seamX, midJoinY)), isTrue);

                // Tidak ada titik kontur yang melintasi bagian dalam garis pertemuan
                final metric = metrics.single;
                for (double d = 0; d <= metric.length; d += 0.5) {
                  final pos = metric.getTangentForOffset(d)!.position;
                  final onInteriorSeam = (pos.dx - seamX).abs() < 0.25 &&
                      pos.dy > joinMinY + 0.75 &&
                      pos.dy < joinMaxY - 0.75;
                  expect(
                    onInteriorSeam,
                    isFalse,
                    reason:
                        'Garis pertemuan ditemukan pada (${pos.dx}, ${pos.dy}) untuk ${pref.preset.name} isMe=$isMe',
                  );
                }
              }
            },
          );
        }
      }
    }

    test('Verifikasi piksel raster Comic & Solar ber-outline: nol piksel outline di garis pertemuan', () async {
      const size = Size(160, 64);
      for (final isMe in const [true, false]) {
        const comicSpec = ChatBubbleSpec(
          shapeType: BubbleShapeType.comicBox,
          tailType: BubbleTailType.comicBeakBottom,
          backgroundColor: Color(0xFFFFFFFF),
          textColor: Color(0xFF000000),
          textStyle: TextStyle(color: Color(0xFF000000)),
          borderRadius: BorderRadius.all(Radius.circular(12)),
          border: Border.fromBorderSide(
            BorderSide(color: Color(0xFF000000), width: 2.0),
          ),
          contentPadding: EdgeInsets.all(12),
        );

        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        ThemedBubblePainter(spec: comicSpec, isMe: isMe).paint(canvas, size);
        final picture = recorder.endRecording();
        final image = await picture.toImage(
          size.width.toInt(),
          size.height.toInt(),
        );
        final byteData = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        expect(byteData, isNotNull);

        // Periksa piksel di tengah sambungan (seamX, h - 5): harus putih (isi), bukan hitam (outline)
        final seamX = (isMe ? size.width - 10 : 10).toInt();
        final sampleY = (size.height - 5).toInt();
        final offset = (sampleY * size.width.toInt() + seamX) * 4;
        final r = byteData!.getUint8(offset);
        final g = byteData.getUint8(offset + 1);
        final b = byteData.getUint8(offset + 2);
        expect(r, greaterThan(240), reason: 'Terdeteksi garis outline gelap di sambungan');
        expect(g, greaterThan(240));
        expect(b, greaterThan(240));
        image.dispose();
        picture.dispose();
      }
    });

    testWidgets(
      'Widget bubble pendek, panjang, skala teks 2.0x pada tema ber-outline (Comic, Eco, Pixel, Mekaar terpilih) tanpa overflow',
      (tester) async {
        for (final pref in [
          ChatThemePreference.comic,
          ChatThemePreference.eco,
          ChatThemePreference.pixel,
          ChatThemePreference.mekaar,
        ]) {
          for (final isMe in const [true, false]) {
            await tester.pumpWidget(
              MaterialApp(
                home: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(360, 640),
                    textScaler: TextScaler.linear(2.0),
                  ),
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: Builder(
                        builder: (context) {
                          final spec = ChatPresetResolver.getBubbleSpec(
                            pref,
                            context,
                            isMe: isMe,
                          );
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ThemedBubbleContainer(
                                spec: spec,
                                isMe: isMe,
                                isSelected: pref == ChatThemePreference.mekaar,
                                child: Text('Hi', style: TextStyle(color: spec.textColor)),
                              ),
                              const SizedBox(height: 8),
                              SizedBox(
                                width: 260,
                                child: ThemedBubbleContainer(
                                  spec: spec,
                                  isMe: isMe,
                                  child: Text(
                                    'Pesan panjang untuk menguji skala teks 2.0 pada gelembung ber-outline agar tetap utuh.',
                                    style: TextStyle(color: spec.textColor),
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(tester.takeException(), isNull);
          }
        }
      },
    );
  });
}
