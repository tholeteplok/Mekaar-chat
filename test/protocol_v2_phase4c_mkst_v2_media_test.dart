import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/media_upload_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeMkstCrypto implements MkstV2NativeCrypto {
  bool encryptCalled = false;
  bool decryptCalled = false;

  @override
  Future<({
    List<int> ciphertextHash,
    int origSize,
    int paddedPlaintextSize,
    int wireSize,
  })> encryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
  }) async {
    encryptCalled = true;
    final bytes = await File(inputPath).readAsBytes();
    await File(outputPath).writeAsBytes(bytes);
    return (
      ciphertextHash: List<int>.filled(32, 0xAB),
      origSize: bytes.length,
      paddedPlaintextSize: 16384,
      wireSize: 16430,
    );
  }

  @override
  Future<int> decryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
    required List<int> expectedCiphertextHash,
  }) async {
    decryptCalled = true;
    final bytes = await File(inputPath).readAsBytes();
    await File(outputPath).writeAsBytes(bytes);
    return bytes.length;
  }
}

void main() {
  test('MkstV2MediaUploadResult menjaga kontrak mkst-v2 & path RLS 128', () {
    const res = MkstV2MediaUploadResult(
      url:
          'https://proj.supabase.co/storage/v1/object/public/chat-media/blobs/abc.bin',
      objectName: 'blobs/abc.bin',
      keyB64: 'k',
      ciphertextHashB64: 'h',
      origSize: 100,
      paddedPlaintextSize: 16384,
      wireSize: 16430,
    );
    expect(res.cipherFormat, 'mkst-v2');
    expect(res.url.contains('/chat-media/${res.objectName}'), isTrue);
  });

  test('uploadEncryptedChatMediaMkstV2 menghormati cancelToken sebelum enkripsi',
      () async {
    final service = MediaUploadService(
      SupabaseClient('https://example.supabase.co', 'anon-key'),
    );
    final crypto = _FakeMkstCrypto();
    final token = MediaUploadCancelToken()..cancel();
    final tmp = File('${Directory.systemTemp.path}/mkst_cancel_in.bin')
      ..writeAsBytesSync([1, 2, 3]);
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync();
    });

    await expectLater(
      service.uploadEncryptedChatMediaMkstV2(
        tmp,
        'room-1',
        cancelToken: token,
        cryptoOverride: crypto,
      ),
      throwsA(isA<MediaUploadCancelledException>()),
    );
    expect(crypto.encryptCalled, isFalse);
  });

  test('decryptDownloadedMediaMkstV2 memvalidasi panjang key & hash 32 byte',
      () async {
    final enc = File('${Directory.systemTemp.path}/mkst_dec_in.bin')
      ..writeAsBytesSync([9, 8, 7]);
    final out = File('${Directory.systemTemp.path}/mkst_dec_out.bin');
    addTearDown(() {
      if (enc.existsSync()) enc.deleteSync();
      if (out.existsSync()) out.deleteSync();
    });
    final crypto = _FakeMkstCrypto();

    await expectLater(
      MediaUploadService.decryptDownloadedMediaMkstV2(
        encryptedFile: enc,
        outputFile: out,
        keyB64: base64Encode([1, 2, 3]),
        expectedCiphertextHashB64: base64Encode(List<int>.filled(32, 0)),
        cryptoOverride: crypto,
      ),
      throwsArgumentError,
    );

    final len = await MediaUploadService.decryptDownloadedMediaMkstV2(
      encryptedFile: enc,
      outputFile: out,
      keyB64: base64Encode(List<int>.filled(32, 1)),
      expectedCiphertextHashB64: base64Encode(List<int>.filled(32, 2)),
      cryptoOverride: crypto,
    );
    expect(crypto.decryptCalled, isTrue);
    expect(len, 3);
    expect(out.readAsBytesSync(), [9, 8, 7]);
  });
}
