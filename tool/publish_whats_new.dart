import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:mekaar_chat/core/utils/whats_new_card_filter.dart';

/// CLI publikasi Feed "Apa yang Baru" Mekaar ke Cloudflare R2 & Supabase.
///
/// Membaca kredensial dari `.env.r2` (tidak pernah mencetak rahasia), menghitung
/// `sha256` & `bytes`, mengunggah media ke R2 (`https://media.rhytmu.space/...`),
/// lalu meng-upsert `whats_new_releases` & `whats_new_cards`.
Future<void> main(List<String> args) async {
  if (args.contains('--help') || args.contains('-h')) {
    _printUsage();
    return;
  }

  String? manifestPath;
  var envPath = '.env.r2';
  var dryRun = false;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--dry-run') {
      dryRun = true;
    } else if (arg == '--manifest' && i + 1 < args.length) {
      manifestPath = args[++i];
    } else if (arg == '--env' && i + 1 < args.length) {
      envPath = args[++i];
    }
  }

  if (manifestPath == null || manifestPath.trim().isEmpty) {
    stderr.writeln('Error: --manifest <path.json> wajib diisi.');
    _printUsage();
    exitCode = 64;
    return;
  }

  final manifestFile = File(manifestPath);
  if (!manifestFile.existsSync()) {
    stderr.writeln('Error: manifest tidak ditemukan: $manifestPath');
    exitCode = 66;
    return;
  }

  final env = _parseEnvFile(File(envPath));
  final publicBaseUrl = (env['R2_PUBLIC_BASE_URL'] ?? 'https://media.rhytmu.space')
      .replaceAll(RegExp(r'/+$'), '');
  if (!publicBaseUrl.startsWith('https://media.rhytmu.space')) {
    stderr.writeln(
      'Error: R2_PUBLIC_BASE_URL wajib berawalan https://media.rhytmu.space',
    );
    exitCode = 78;
    return;
  }

  final manifestJson = jsonDecode(manifestFile.readAsStringSync());
  if (manifestJson is! Map) {
    stderr.writeln('Error: manifest harus berupa objek JSON.');
    exitCode = 65;
    return;
  }

  final version = manifestJson['version']?.toString().trim() ?? '';
  final titleId = manifestJson['title_id']?.toString().trim() ?? '';
  final titleEn = manifestJson['title_en']?.toString().trim() ?? '';
  final githubUrl = manifestJson['github_url']?.toString().trim() ?? '';
  final isActive = manifestJson['is_active'] as bool? ?? true;
  final rawCards = manifestJson['cards'] as List<dynamic>? ?? const [];

  if (version.isEmpty || titleId.isEmpty || githubUrl.isEmpty) {
    stderr.writeln('Error: version, title_id, dan github_url wajib diisi.');
    exitCode = 65;
    return;
  }
  if (!githubUrl.startsWith('https://')) {
    stderr.writeln('Error: github_url wajib https://');
    exitCode = 65;
    return;
  }
  if (rawCards.isEmpty || rawCards.length > 5) {
    stderr.writeln(
      'Error: jumlah kartu harus 1..5 (terbaca: ${rawCards.length}).',
    );
    exitCode = 65;
    return;
  }

  final preparedCards = <_PreparedCard>[];
  for (var idx = 0; idx < rawCards.length; idx++) {
    final item = rawCards[idx];
    if (item is! Map) {
      stderr.writeln('Error: kartu indeks $idx bukan objek JSON.');
      exitCode = 65;
      return;
    }
    final sortOrder = (item['sort_order'] as num?)?.toInt() ?? (idx + 1);
    final audience = item['audience']?.toString().trim() ?? 'all';
    final mediaType = item['media_type']?.toString().trim() ?? '';
    final filePath = item['file']?.toString().trim() ?? '';
    final captionId = item['caption_id']?.toString().trim() ?? '';
    final captionEn = item['caption_en']?.toString().trim() ?? captionId;

    if (isWhatsNewGithubNotesCard(captionId: captionId, captionEn: captionEn)) {
      stderr.writeln(
        'Error: kartu $sortOrder ditolak karena judul mengandung "GitHub". '
        'Aturan penerbitan: kartu feed hanya untuk fitur/perubahan perilaku; '
        'tautan github_url rilis tetap wajib dan tampil otomatis di halaman detail.',
      );
      exitCode = 65;
      return;
    }

    if (!['all', 'master_only'].contains(audience)) {
      stderr.writeln('Error: audience tidak valid pada kartu $sortOrder.');
      exitCode = 65;
      return;
    }
    if (!['image', 'lottie', 'video'].contains(mediaType)) {
      stderr.writeln('Error: media_type tidak valid pada kartu $sortOrder.');
      exitCode = 65;
      return;
    }
    final mediaFile = File(filePath);
    if (!mediaFile.existsSync()) {
      stderr.writeln('Error: berkas media tidak ditemukan: $filePath');
      exitCode = 66;
      return;
    }
    final bytes = mediaFile.readAsBytesSync();
    if (bytes.isEmpty) {
      stderr.writeln('Error: berkas media kosong: $filePath');
      exitCode = 65;
      return;
    }
    final hash = sha256.convert(bytes).toString().toLowerCase();
    final ext = _resolveExtension(filePath, mediaType);
    final cleanVer = version.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final objectKey = 'releases/v$cleanVer/${sortOrder}_${hash.substring(0, 12)}.$ext';
    final mediaUrl = '$publicBaseUrl/$objectKey';

    preparedCards.add(
      _PreparedCard(
        sortOrder: sortOrder,
        audience: audience,
        mediaType: mediaType,
        contentType: _contentTypeFor(ext),
        objectKey: objectKey,
        mediaUrl: mediaUrl,
        sha256Hex: hash,
        data: bytes,
        captionId: captionId,
        captionEn: captionEn,
      ),
    );
  }

  stdout.writeln('Release: v$version — $titleId (is_active=$isActive)');
  stdout.writeln('GitHub : $githubUrl');
  for (final c in preparedCards) {
    stdout.writeln(
      '  [${c.sortOrder}] ${c.mediaType}/${c.audience} | '
      '${c.data.length} bytes | sha256=${c.sha256Hex} | ${c.mediaUrl}',
    );
  }

  if (dryRun) {
    stdout.writeln('Mode --dry-run aktif: tidak ada unggahan atau tulis DB.');
    return;
  }

  final bucket = env['R2_BUCKET']?.trim() ?? 'mekaar-whats-new';
  final endpoint = env['R2_ENDPOINT']?.trim() ?? '';
  final accessKey = env['R2_ACCESS_KEY_ID']?.trim() ?? '';
  final secretKey = env['R2_SECRET_ACCESS_KEY']?.trim() ?? '';
  final supabaseUrl = (env['SUPABASE_URL']?.trim() ?? '')
      .replaceAll(RegExp(r'/+$'), '');
  final serviceRoleKey = env['SUPABASE_SERVICE_ROLE_KEY']?.trim() ?? '';

  if (endpoint.isEmpty ||
      accessKey.isEmpty ||
      secretKey.isEmpty ||
      supabaseUrl.isEmpty ||
      serviceRoleKey.isEmpty) {
    stderr.writeln(
      'Error: kredensial R2 / SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY belum lengkap di $envPath.',
    );
    exitCode = 78;
    return;
  }

  final client = http.Client();
  try {
    // 1. Unggah tiap media ke Cloudflare R2 via S3 PutObject (SigV4)
    for (final c in preparedCards) {
      stdout.writeln('Mengunggah ${c.objectKey} ke bucket $bucket...');
      await _uploadToR2SigV4(
        client: client,
        endpoint: endpoint,
        bucket: bucket,
        objectKey: c.objectKey,
        contentType: c.contentType,
        payload: c.data,
        payloadSha256Hex: c.sha256Hex,
        accessKeyId: accessKey,
        secretAccessKey: secretKey,
      );
    }

    // 2. Upsert whats_new_releases
    final releaseRes = await client.post(
      Uri.parse('$supabaseUrl/rest/v1/whats_new_releases?on_conflict=version'),
      headers: {
        'apikey': serviceRoleKey,
        'Authorization': 'Bearer $serviceRoleKey',
        'Content-Type': 'application/json',
        'Prefer': 'resolution=merge-duplicates,return=representation',
      },
      body: jsonEncode({
        'version': version,
        'title_id': titleId,
        'title_en': titleEn.isEmpty ? titleId : titleEn,
        'github_url': githubUrl,
        'is_active': isActive,
      }),
    );
    if (releaseRes.statusCode < 200 || releaseRes.statusCode >= 300) {
      throw HttpException(
        'Gagal upsert whats_new_releases (${releaseRes.statusCode}): ${releaseRes.body}',
      );
    }
    final releaseRows = jsonDecode(releaseRes.body) as List<dynamic>;
    final releaseId = (releaseRows.first as Map)['id'].toString();

    // 3. Ganti kartu lama untuk release_id lalu insert kartu baru
    final delRes = await client.delete(
      Uri.parse('$supabaseUrl/rest/v1/whats_new_cards?release_id=eq.$releaseId'),
      headers: {
        'apikey': serviceRoleKey,
        'Authorization': 'Bearer $serviceRoleKey',
      },
    );
    if (delRes.statusCode < 200 || delRes.statusCode >= 300) {
      throw HttpException(
        'Gagal hapus kartu lama (${delRes.statusCode}): ${delRes.body}',
      );
    }

    final cardsPayload = preparedCards
        .map(
          (c) => {
            'release_id': releaseId,
            'sort_order': c.sortOrder,
            'audience': c.audience,
            'media_type': c.mediaType,
            'media_url': c.mediaUrl,
            'sha256': c.sha256Hex,
            'bytes': c.data.length,
            'caption_id': c.captionId,
            'caption_en': c.captionEn,
          },
        )
        .toList();

    final insertRes = await client.post(
      Uri.parse('$supabaseUrl/rest/v1/whats_new_cards'),
      headers: {
        'apikey': serviceRoleKey,
        'Authorization': 'Bearer $serviceRoleKey',
        'Content-Type': 'application/json',
        'Prefer': 'return=representation',
      },
      body: jsonEncode(cardsPayload),
    );
    if (insertRes.statusCode < 200 || insertRes.statusCode >= 300) {
      throw HttpException(
        'Gagal insert whats_new_cards (${insertRes.statusCode}): ${insertRes.body}',
      );
    }

    stdout.writeln('Sukses mempublikasikan rilis $version ($releaseId)!');
  } finally {
    client.close();
  }
}

void _printUsage() {
  stdout.writeln('''
Publikasi Feed "Apa yang Baru" Mekaar ke Cloudflare R2 & Supabase.

Pemakaian:
  dart run tool/publish_whats_new.dart --manifest <path.json> [--env .env.r2] [--dry-run]
''');
}

Map<String, String> _parseEnvFile(File file) {
  if (!file.existsSync()) return {};
  final map = <String, String>{};
  for (final rawLine in file.readAsLinesSync()) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final eqIdx = line.indexOf('=');
    if (eqIdx <= 0) continue;
    final key = line.substring(0, eqIdx).trim();
    var val = line.substring(eqIdx + 1).trim();
    if ((val.startsWith('"') && val.endsWith('"')) ||
        (val.startsWith("'") && val.endsWith("'"))) {
      val = val.substring(1, val.length - 1);
    }
    map[key] = val;
  }
  return map;
}

String _resolveExtension(String path, String mediaType) {
  final dot = path.lastIndexOf('.');
  if (dot >= 0 && dot < path.length - 1) {
    return path.substring(dot + 1).toLowerCase();
  }
  switch (mediaType) {
    case 'lottie':
      return 'json';
    case 'video':
      return 'mp4';
    default:
      return 'webp';
  }
}

String _contentTypeFor(String ext) {
  switch (ext) {
    case 'webp':
      return 'image/webp';
    case 'png':
      return 'image/png';
    case 'json':
      return 'application/json';
    case 'mp4':
      return 'video/mp4';
    default:
      return 'application/octet-stream';
  }
}

Future<void> _uploadToR2SigV4({
  required http.Client client,
  required String endpoint,
  required String bucket,
  required String objectKey,
  required String contentType,
  required Uint8List payload,
  required String payloadSha256Hex,
  required String accessKeyId,
  required String secretAccessKey,
}) async {
  final base = Uri.parse(endpoint);
  final cleanPath = '/$bucket/$objectKey'.replaceAll(RegExp(r'/+'), '/');
  final uri = base.replace(path: cleanPath);

  final now = DateTime.now().toUtc();
  final dateStamp =
      '${now.year.toString().padLeft(4, '0')}'
      '${now.month.toString().padLeft(2, '0')}'
      '${now.day.toString().padLeft(2, '0')}';
  final amzDate =
      '${dateStamp}T'
      '${now.hour.toString().padLeft(2, '0')}'
      '${now.minute.toString().padLeft(2, '0')}'
      '${now.second.toString().padLeft(2, '0')}Z';

  const region = 'auto';
  const service = 's3';
  final host = uri.host;
  final canonicalHeaders =
      'content-type:$contentType\n'
      'host:$host\n'
      'x-amz-content-sha256:$payloadSha256Hex\n'
      'x-amz-date:$amzDate\n';
  const signedHeaders = 'content-type;host;x-amz-content-sha256;x-amz-date';

  final canonicalRequest =
      'PUT\n'
      '${uri.path}\n'
      '\n'
      '$canonicalHeaders\n'
      '$signedHeaders\n'
      '$payloadSha256Hex';

  final canonicalHash = sha256.convert(utf8.encode(canonicalRequest)).toString();
  final credentialScope = '$dateStamp/$region/$service/aws4_request';
  final stringToSign =
      'AWS4-HMAC-SHA256\n'
      '$amzDate\n'
      '$credentialScope\n'
      '$canonicalHash';

  List<int> hmacSha256(List<int> key, String msg) =>
      Hmac(sha256, key).convert(utf8.encode(msg)).bytes;

  final kDate = hmacSha256(utf8.encode('AWS4$secretAccessKey'), dateStamp);
  final kRegion = hmacSha256(kDate, region);
  final kService = hmacSha256(kRegion, service);
  final kSigning = hmacSha256(kService, 'aws4_request');
  final signature = Hmac(sha256, kSigning)
      .convert(utf8.encode(stringToSign))
      .toString();

  final authHeader =
      'AWS4-HMAC-SHA256 Credential=$accessKeyId/$credentialScope, '
      'SignedHeaders=$signedHeaders, Signature=$signature';

  final res = await client.put(
    uri,
    headers: {
      'Content-Type': contentType,
      'Host': host,
      'x-amz-content-sha256': payloadSha256Hex,
      'x-amz-date': amzDate,
      'Authorization': authHeader,
    },
    body: payload,
  );
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw HttpException(
      'Gagal unggah R2 ${uri.path} (${res.statusCode}): ${res.body}',
    );
  }
}

class _PreparedCard {
  final int sortOrder;
  final String audience;
  final String mediaType;
  final String contentType;
  final String objectKey;
  final String mediaUrl;
  final String sha256Hex;
  final Uint8List data;
  final String captionId;
  final String captionEn;

  const _PreparedCard({
    required this.sortOrder,
    required this.audience,
    required this.mediaType,
    required this.contentType,
    required this.objectKey,
    required this.mediaUrl,
    required this.sha256Hex,
    required this.data,
    required this.captionId,
    required this.captionEn,
  });
}
