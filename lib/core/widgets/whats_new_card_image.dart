import 'dart:io';

import 'package:flutter/material.dart';

import '../constants/colors.dart';
import '../constants/icons.dart';
import 'bubbles/full_screen_image_viewer.dart';

/// Media gambar kartu "Apa yang Baru" yang membuka [FullScreenImageViewer]
/// dengan berkas cache yang sama saat diketuk.
///
/// - Target ketuk mencakup seluruh area media dengan `Semantics` tombol
///   sesuai bahasa aktif (`id` / `en`).
/// - Keadaan berkas hilang atau gambar rusak tidak mengaktifkan aksi ketuk,
///   tidak membuka penampil, dan tidak menimbulkan crash.
/// - Tidak meneruskan `tempFileToPurge` agar berkas cache What's New tetap utuh
///   setelah penampil ditutup.
class WhatsNewCardImage extends StatefulWidget {
  final String? filePath;
  final String? caption;
  final Key? tapKey;
  final String? semanticLabel;

  const WhatsNewCardImage({
    super.key,
    required this.filePath,
    this.caption,
    this.tapKey,
    this.semanticLabel,
  });

  @override
  State<WhatsNewCardImage> createState() => _WhatsNewCardImageState();
}

class _WhatsNewCardImageState extends State<WhatsNewCardImage> {
  bool _hasLoadError = false;
  bool _errorScheduled = false;

  @override
  void didUpdateWidget(covariant WhatsNewCardImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      _hasLoadError = false;
      _errorScheduled = false;
    }
  }

  void _markLoadError() {
    if (_hasLoadError || _errorScheduled) return;
    _errorScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _errorScheduled = false;
      if (mounted && !_hasLoadError) {
        setState(() => _hasLoadError = true);
      }
    });
  }

  Future<void> _handleTap() async {
    if (_hasLoadError) return;
    final path = widget.filePath;
    if (path == null || path.isEmpty) return;
    final file = File(path);
    if (!await file.exists() || !mounted) return;

    final trimmedCaption = widget.caption?.trim() ?? '';
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => FullScreenImageViewer(
          imageProvider: FileImage(file),
          caption: trimmedCaption.isNotEmpty ? trimmedCaption : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final primary = MekaarColors.primaryOf(context);
    final isEn = Localizations.localeOf(context).languageCode == 'en';
    final label = widget.semanticLabel ??
        (isEn ? 'View image fullscreen' : 'Lihat gambar layar penuh');

    final path = widget.filePath;
    final file = (path != null && path.isNotEmpty) ? File(path) : null;
    final fileExists = file != null && file.existsSync();
    final canOpen = fileExists && !_hasLoadError;

    return SizedBox.expand(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ExcludeSemantics(
            child: Center(
              child: fileExists
                  ? Image.file(
                      file,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) {
                        _markLoadError();
                        return Icon(
                          MekaarIcons.brokenImage,
                          size: 40,
                          color: primary,
                        );
                      },
                    )
                  : Icon(MekaarIcons.brokenImage, size: 40, color: primary),
            ),
          ),
          if (canOpen)
            Positioned.fill(
              child: Semantics(
                container: true,
                button: true,
                excludeSemantics: true,
                label: label,
                onTap: _handleTap,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    key: widget.tapKey,
                    onTap: _handleTap,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
