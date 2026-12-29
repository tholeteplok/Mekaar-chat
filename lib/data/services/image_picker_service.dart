import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/widgets/avatar_crop_screen.dart';
import 'app_lifecycle_grace_coordinator.dart';

/// Layanan pemilihan & pemotongan foto profil 1:1 (tanpa dialog izin berulang).
///
/// Mengandalkan System Photo Picker Android/iOS melalui `image_picker` sehingga
/// pengguna cukup memilih foto 1x dari galeri, lalu langsung masuk ke layar
/// potong manual persegi 1:1 ([AvatarCropScreen]).
class ImagePickerService {
  final ImagePicker _picker;
  final Future<Uint8List?> Function(BuildContext context, Uint8List imageBytes)
  _cropImage;
  final Future<Uint8List> Function(Uint8List imageBytes) _compressImage;
  final Future<Directory> Function() _tempDirProvider;

  ImagePickerService({
    ImagePicker? picker,
    Future<Uint8List?> Function(BuildContext context, Uint8List imageBytes)?
    cropImage,
    Future<Uint8List> Function(Uint8List imageBytes)? compressImage,
    Future<Directory> Function()? tempDirProvider,
  }) : _picker = picker ?? ImagePicker(),
       _cropImage =
           cropImage ??
           ((ctx, bytes) => AvatarCropScreen.show(ctx, imageBytes: bytes)),
       _compressImage = compressImage ?? _defaultCompressImage,
       _tempDirProvider = tempDirProvider ?? getTemporaryDirectory;

  static Future<Uint8List> _defaultCompressImage(Uint8List bytes) {
    return FlutterImageCompress.compressWithList(
      bytes,
      quality: 82,
      minWidth: 512,
      minHeight: 512,
      format: CompressFormat.jpeg,
      keepExif: false,
      autoCorrectionAngle: true,
    );
  }

  Future<File?> pickAndProcessImage(
    ImageSource source, {
    BuildContext? context,
  }) async {
    try {
      // 1. Pilih foto langsung via System Photo Picker / Kamera (1x alur).
      final pickedFile =
          await AppLifecycleGraceCoordinator.instance.runWithExternalFlow(
        () => _picker.pickImage(
          source: source,
          imageQuality: 100,
          maxWidth: 2048,
          maxHeight: 2048,
          requestFullMetadata: false,
        ),
      );

      if (pickedFile == null) return null;

      // 2. Baca byte gambar dan potong persegi 1:1 manual bila context tersedia.
      final rawBytes = await pickedFile.readAsBytes();
      final Uint8List bytesToCompress;
      if (context != null) {
        if (!context.mounted) return null;
        final croppedBytes = await _cropImage(context, rawBytes);
        if (croppedBytes == null) return null;
        bytesToCompress = croppedBytes;
      } else {
        bytesToCompress = rawBytes;
      }

      // 3. Kompres hasil potongan di memori lalu tulis satu file output final.
      final compressedBytes = await _compressImage(bytesToCompress);
      if (compressedBytes.isEmpty) return null;

      final tempDir = await _tempDirProvider();
      final outputPath =
          '${tempDir.path}${Platform.pathSeparator}avatar_${const Uuid().v4()}.jpg';
      final outputFile = File(outputPath);
      await outputFile.writeAsBytes(compressedBytes, flush: true);
      return outputFile;
    } catch (e) {
      debugPrint('Error picking/processing image: $e');
      return null;
    }
  }
}
