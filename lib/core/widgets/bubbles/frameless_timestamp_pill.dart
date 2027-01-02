import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../constants/colors.dart';
import '../../constants/dimensions.dart';
import 'bubble_media_helper.dart';
import 'read_receipt_icon.dart';

/// Pill label waktu tunggal tersentralisasi untuk seluruh pesan frameless
/// (emoji-only 1–4, custom emoji tunggal, stiker/GIF, dan gambar frameless murni).
///
/// Menjamin keterbacaan di atas wallpaper terang/gelap serta seluruh preset tema,
/// dengan semua metadata (`autoDelete`, `'diedit '`, waktu, centang baca) tetap
/// utuh di dalam container pill yang sama.
class FramelessTimestampPill extends StatelessWidget {
  final String formattedTime;
  final bool isMe;
  final bool isDeleted;
  final bool isEdited;
  final bool hasAutoDelete;
  final ReadReceiptStatus? receiptStatus;
  final String? fontFamily;

  const FramelessTimestampPill({
    super.key,
    required this.formattedTime,
    required this.isMe,
    this.isDeleted = false,
    this.isEdited = false,
    this.hasAutoDelete = false,
    this.receiptStatus,
    this.fontFamily,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('frameless_timestamp_pill_container'),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: MekaarColors.framelessTimestampBg,
        borderRadius: BorderRadius.circular(MekaarRadius.pill),
        border: Border.all(
          color: MekaarColors.mediaOutlineDark,
          width: 0.5,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (hasAutoDelete && !isDeleted) ...[
            const Icon(
              SolarIconsOutline.stopwatch,
              size: 10.5,
              color: MekaarColors.framelessTimestampInk,
              semanticLabel: 'Pesan menghilang aktif',
            ),
            const SizedBox(width: 3),
          ],
          if (isEdited && !isDeleted)
            Text(
              'diedit ',
              style: resolveBubbleTextStyle(
                fontSize: 10,
                fontStyle: FontStyle.italic,
                color: MekaarColors.framelessTimestampInk,
                fontFamily: fontFamily,
              ),
            ),
          Text(
            formattedTime,
            style: resolveBubbleTextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w500,
              color: MekaarColors.framelessTimestampInk,
              fontFamily: fontFamily,
            ),
          ),
          if (isMe && !isDeleted && receiptStatus != null) ...[
            const SizedBox(width: 3),
            ReadReceiptIcon(
              status: receiptStatus!,
              color: MekaarColors.framelessTimestampInk,
              readColor: MekaarColors.readReceiptColorFor(
                MekaarColors.framelessTimestampBg,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
