# Checklist Uji Lapangan Dua Ponsel Nyata — Protokol v2 (Fase 5C)

> **Status:** Siap diuji pada 2 perangkat Android fisik sebelum masuk **Fase 5D** (merge ke `development` → `main` & rilis bertahap).
> **Flag build uji:** `--dart-define=ENABLE_PROTOCOL_V2=true` (default produksi masih `false`).

---

## 1. Prasyarat Sebelum Mulai (Alur Supabase CLI)

Migrasi Protokol v2 telah **direlokasi ke `172`–`175`** agar berada sesudah migrasi `170`–`171` yang sudah terpasang *live*:
- `172_protocol_v2_prekey_bundles_and_rate_limit.sql`
- `173_protocol_v2_single_device_epoch.sql`
- `174_protocol_v2_room_encryption_and_group_epoch.sql`
- `175_protocol_v2_inbox_and_push_control_filter.sql`

- [ ] Periksa status sinkronisasi migrasi di database target:
  ```bash
  supabase migration list
  ```
- [ ] Bila migrasi terdahulu yang pernah diterapkan lewat SQL Editor (khususnya `170` dan `171`) belum tercatat di kolom *Remote*, selaraskan histori **per versi spesifik** (hindari `--include-all` tanpa verifikasi):
  ```bash
  supabase migration repair --status applied 170
  supabase migration repair --status applied 171
  ```
- [ ] Uji kering lalu dorong migrasi `172`–`175` via Supabase CLI:
  ```bash
  supabase db push --dry-run
  supabase db push
  ```
- [ ] Deploy ulang Edge Function push:
  ```bash
  supabase functions deploy send-push-notification
  ```
- [ ] Jalankan probe SQL live [probe_protocol_v2_wave1.sql](../supabase/probes/probe_protocol_v2_wave1.sql) (**11 skenario wajib `PASS`** dalam `BEGIN ... ROLLBACK`, mencakup `01` s.d. `11_interleaving_last_otk_consumed_next_sender_gets_fallback_no_dup`, rate limit fallback `09`, race downgrade/epoch `10`, dan catatan uji konkurensi 2-tab `FOR UPDATE SKIP LOCKED`) sebelum memulai uji 2 ponsel.
- [ ] Catatan batas jujur (**5A + 9A**): ML-KEM-768 statis di epoch 1 (HNDL aktif sejak pesan pertama; FS PQ mulai epoch ≥ 2), dan master key `redb` dilindungi *at-rest* via `flutter_secure_storage` + `AegisMemoryGuardService` + zeroize `Uint8List` Dart sesudah FFI.
- [ ] Build & pasang APK uji pada 2 perangkat Android nyata (A & B):
  ```bash
  flutter build apk --split-per-abi --dart-define-from-file=.env --dart-define=ENABLE_PROTOCOL_V2=true
  ```

---

## 2. Hasil Benchmark Host Release & Ukuran APK (Fase 5B, 21 Des 2026)

| Metrik | Hasil Aktual | Catatan |
|---|---:|---|
| ML-KEM-768 Keygen (avg 50x) | `37.1 µs` | `libcrux-ml-kem 0.0.13`, `--release` x86_64 |
| ML-KEM-768 Encaps (avg 50x) | `37.1 µs` | `libcrux-ml-kem 0.0.13`, `--release` x86_64 |
| ML-KEM-768 Decaps (avg 50x) | `34.6 µs` | `libcrux-ml-kem 0.0.13`, `--release` x86_64 |
| Olm + PQ 1:1 round-trip (avg 50x) | `4.66 ms` | Termasuk commit `redb` ACID + `ack` |
| `MKST` v2 streaming 1 MiB encrypt | `16.35 ms` | Padding 16 KiB + SHA-256 streaming |
| `MKST` v2 streaming 1 MiB decrypt | `16.79 ms` | Verifikasi MAC + SHA-256 *fail-closed* |
| Argon2id 19 MiB (legacy buka brankas) | `33.81 ms` | `t=2, p=1, 32 B`, Rust native |
| Argon2id 64 MiB (target auto-rekey) | `173.72 ms` | `t=3, p=4, 32 B`, Rust native |
| `app-armeabi-v7a-release.apk` | `56.90 MB` | Linker Android rilis bersih |
| `app-arm64-v8a-release.apk` | `67.51 MB` | Linker Android rilis bersih |
| `app-x86_64-release.apk` | `75.61 MB` | Linker Android rilis bersih |

> *Catatan Gerbang 5:* Linker rilis Android (`armeabi-v7a`, `arm64-v8a`, `x86_64`) **lulus penuh**. Build iOS nyata tetap dijadwalkan terpisah sebelum rilis iOS.

---

## 3. 10 Skenario Uji Lapangan Dua Ponsel Nyata

| # | Skenario | Langkah Uji | Kriteria Lulus | Status |
|---|---|---|---|---|
| 1 | Upgrade dari `v2.16.0` | Pasang APK v2 di atas `v2.16.0` tanpa hapus data | Riwayat pesan lokal utuh (`LocalMessageDatabase` v9 → v10), indeks `reply_to_id` aktif, tidak crash | [ ] |
| 2 | Handshake 1:1 v2 & *Safety Number* | A & B buka room 1:1 v2, ketuk chip v2 untuk membuka `SafetyNumberSheet` | Kedua layar menampilkan 60 digit (12 × 5) **identik**; tombol Salin & Tandai Terverifikasi berfungsi | [ ] |
| 3 | *Glare* kirim simultan | A & B mematikan internet, mengirim pesan pertama bersamaan, lalu nyalakan internet | Kedua pesan *in-flight* berhasil didekripsi dan percakapan konvergen tanpa error | [ ] |
| 4 | Dual-room (`normal` vs `guardian`) | Kirim pesan bergantian di room `normal` dan `guardian` pasangan yang sama (**D-16 B**) | Tidak terjadi duplikasi handshake; pesan lintas room tidak bisa di-replay | [ ] |
| 5 | Crash-recovery *Two-Phase Staging* | *Force-stop* aplikasi B tepat saat menerima pesan baru, lalu buka ulang | Pesan muncul utuh setelah `drainPendingStaged()`, tidak hilang dan tidak dobel | [ ] |
| 6 | *Single-active-device* `device_epoch` | Login akun A di perangkat C, coba publikasi prekey dari perangkat A lama (**D-9 A**) | `user_devices` A lama menjadi `is_active = FALSE`, push berhenti di A lama, RPC prekey A ditolak (`42501`) | [ ] |
| 7 | Grup v2 SKDM & *membership shrink* | Kirim pesan grup v2, keluarkan anggota C, kirim pesan baru (**D-6 A**) | Sender Key berotasi, `chat_rooms.group_epoch` bertambah, C tidak bisa membaca pesan baru | [ ] |
| 8 | Event *append-only* tanpa push palsu | Kirim `edit`, `reaction`, dan `live_location_update` dengan `is_control_event = true` (**D-7 A**) | UI memperbarui pesan lokal secara idempoten; `unreadCount` inbox & notifikasi push tidak bertambah | [ ] |
| 9 | Media streaming `MKST` v2 | Unggah & unduh foto/berkas 10 MB melalui `uploadEncryptedChatMediaMkstV2` | RAM stabil, path storage `blobs/<uuid>.bin`, RLS `chat-media` lolos, berkas temp ter-shred | [ ] |
| 10 | Panggilan SDP D-10 & auto-rekey brankas | Mulai panggilan suara/video + buka brankas lama 19 MiB | Tanda tangan SDP `IK_Ed25519` terverifikasi; brankas sukses `PRAGMA rekey` ke 64 MiB dan tetap terbuka di restart berikutnya | [ ] |
| 11 | *Last-resort Olm fallback* (**2A**) | Habiskan pool OTK target lalu mulai sesi baru dari pengirim lain | Chip menampilkan `Terenkripsi PQC + Ratchet (v2 • Kunci Cadangan)` dan pesan dua arah tetap terdekripsi | [ ] |
| 12 | Pembekuan F-8 kontak `verified` (**1B**) | Verifikasi *Safety Number* B, lalu B ganti perangkat / identitas baru | Komposer A terkunci (`v2IdentityFrozen`) & kirim ditolak sampai A meninjau & menyetujui perubahan kunci; kontak `unverified` hanya menampilkan banner peringatan | [ ] |

---

## 4. Kriteria Masuk Fase 5D (Rilis Bertahap)

- Seluruh 10 skenario lapangan pada tabel di atas bertanda `[x]`.
- Tidak ada crash fatal atau kehilangan pesan di Logcat kedua perangkat.
- `flutter analyze` bersih (tanpa error/warning baru) dan `cargo test` + `flutter test` hijau.
- Setelah itu baru lakukan: merge ke `development` → `main`, ubah `kEnableProtocolV2` default sesuai keputusan rilis, perbarui `WHATSNEW.md`, dan terbitkan kartu feed "Apa yang Baru" via `tool/publish_whats_new.dart`.
