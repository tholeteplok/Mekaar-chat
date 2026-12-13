# Verifikasi Metadata Media & Risiko Residual (EX-06, EX-07, EX-08, EX-09)

Dokumen ini mencatat ruang lingkup jaminan pembersihan metadata media pada MEKAAR 2.0, risiko residual yang belum dapat dihilangkan oleh pemrosesan sisi aplikasi tanpa native transcoder/muxer khusus, serta checklist audit manual menggunakan `exiftool`.

---

## 1. Jaminan Aktif Saat Ini

1. **Server Storage & Envelope:**
   - Seluruh media obrolan diunggah sebagai blob terenkripsi acak (`blobs/<uuid>.bin`, AES-256-GCM + padding) tanpa nama berkas asli, `roomId`, atau `userId` pada objek server.
2. **Foto & Video Jalur Kamera / Galeri / Share Intent (`EX-01`, `EX-03`, `EX-04`, `EX-05`):**
   - Disanitasi fail-closed melalui `MediaCompressor`: gambar di-encode ulang JPEG `keepExif: false` & `autoCorrectionAngle: true`; avatar grup juga melewati `MediaCompressor.compressImage`.
3. **Stiker & WebP Sisipan Keyboard (`EX-08`):**
   - `MediaMetadataStripper.stripKeyboardMedia` membuang chunk metadata pasif PNG (`tEXt`, `zTXt`, `iTXt`, `eXIf`, `tIME`) dan WebP (`EXIF`, `XMP `, serta flag `VP8X` terkait) sebelum berkas dikirim.
4. **Berkas Jalur Dokumen (`EX-02`):**
   - Berkas yang dikirim lewat Dokumen memang sengaja mempertahankan byte utuh, namun pratinjau `DocumentSendPreviewSheet` menampilkan peringatan eksplisit beserta opsi konversi **"Kirim sebagai Foto/Video (metadata dibersihkan)"** untuk berkas gambar/video.

---

## 2. Risiko Residual yang Didokumentasikan

- **`EX-06` (Kontainer Video Transcode):** `video_compress` (Android MediaCodec / iOS `AVAssetExportSession`) membuat kontainer MP4 baru tanpa konfigurasi strip metadata kontainer eksplisit. *(Inferensi — belum diverifikasi dengan fixture perangkat nyata)*: muxer transcode pada umumnya hanya menulis `creation_time` & tag encoder saat pengiriman, bukan GPS asal rekam, namun perilaku ini wajib dibuktikan pada perangkat fisik Android dan iOS menggunakan `exiftool`.
- **`EX-07` (Propagasi Penerima & Brankas):** Forward pesan, Brankas Berkas, dan ekspor dokumen mempertahankan byte yang sudah didekripsi. Sekali berkas utuh (mis. dikirim lewat Dokumen tanpa opsi konversi) diterima pihak lawan, salinan pada perangkat penerima tidak dapat ditarik mundur.
- **`EX-08` (Stiker, JPEG Keyboard & Voice Note `.m4a`):**
  - `MediaMetadataStripper` membersihkan chunk/segmen metadata secara fail-closed (PNG `tEXt`/`zTXt`/`iTXt`/`eXIf`/`tIME`/`iCCP`, WebP `EXIF`/`XMP `/`ICCP` + bit `VP8X` `0x2C`, serta JPEG `APP1`/`APP2`/`APP13`/`COM` disertai re-encode `MediaCompressor.compressImage` untuk foto sisipan keyboard).
  - GIF sisipan keyboard hanya memvalidasi header (strip blok animasi GIF berisiko mematahkan kontrol animasi tertentu).
  - Voice note `.m4a` (AAC) direkam segar di tempat tanpa GPS, namun kontainer MP4/M4A standar menyertakan `creation_time` lokal/encoder.

---

## 3. Checklist Audit Manual `exiftool` (Pre-Release Android & iOS)

Jalankan pada komputer penguji setelah mengambil berkas hasil kirim/unduh dari perangkat nyata (gunakan fixture foto ber-GPS & video `.mp4`/`.mov` beratom lokasi `©xyz` / `com.apple.quicktime.location.ISO6709`):

```bash
exiftool -a -G1 -s <nama_berkas>
```

| Objek Uji | Jalur Pengiriman | Kriteria Lulus |
| :--- | :--- | :--- |
| Foto ber-GPS (JPEG/HEIC) | Galeri / Kamera / Share Intent / Konversi Dokumen | Tidak ada grup `[EXIF]`, `[GPS]`, `[XMP]`, tag `Make`, `Model`, `DateTimeOriginal`, `GPSLatitude`, `GPSLongitude`. |
| Video beratom lokasi | Galeri / Kamera / Share Intent / Konversi Dokumen | Tidak ada `GPSCoordinates`, `Location`, `©xyz`, `com.apple.quicktime.location.ISO6709`, `Make`, `Model`. Catat keberadaan `CreateDate`/`HandlerDescription` (`EX-06`). |
| Stiker Keyboard (PNG/WebP) | Keyboard Rich Content | Tidak ada chunk `tEXt`, `zTXt`, `iTXt`, `eXIf`, `tIME`, `EXIF`, atau `XMP`. Animasi APNG/WebP tetap berjalan normal. |
| Voice Note (`.m4a`) | Rekaman suara komposer | Tidak ada koordinat GPS atau identitas perangkat keras pengguna. |
| Ekspor Unduhan (`EX-07`) | Menu bubble -> `Unduh ke Download/Mekaar` | Nama berkas keluaran kanonis (`mekaar_foto_*`, `mekaar_video_*`, `mekaar_suara_*`) dengan akhiran unik anti-tabrakan, tidak berupa ciphertext dan bukan bernama `dokumen`. |

---

## 4. Log Hasil Uji Fixture Perangkat (Android & iOS)

*(Diisi setelah uji `exiftool` pada perangkat fisik — sementara menunggu bukti perangkat nyata, klaim video pada layar Tentang Mekaar diturunkan sesuai `EX-09`.)*

| Tanggal Uji | Platform & Perangkat | Fixture Video (`©xyz` / ISO6709) | Hasil `exiftool -a -G1 -s` | Status |
| :--- | :--- | :--- | :--- | :--- |
| *Belum dijalankan* | Android (fisik) | Video `.mp4` beratom lokasi | *Menunggu hasil uji* | Tertunda |
| *Belum dijalankan* | iOS (fisik) | Video `.mov` `com.apple.quicktime.location.ISO6709` | *Menunggu hasil uji* | Tertunda |
