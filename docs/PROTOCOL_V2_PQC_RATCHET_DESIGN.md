# Desain Diskusi: Protokol v2 — PQC + Ratchet Mekaar Chat (Arsitektur *Thick Rust, Thin Dart*)

Dokumen **spesifikasi awal terkunci** (**rev5, 20 Des 2026**, pembaruan pasca-rilis `v2.16.0` atas rev4 20 Des 2026, rev3 17 Des 2026, dan kesepakatan awal mika–Muse 13 Des 2026). Basis kode: head `development` **`c65d31b`** per 20 Des 2026 (rilis `v2.16.0`, *rollback baseline* bersih di perangkat uji). Seluruh keputusan **`D-1` sampai `D-16` telah terkunci** (termasuk **D-5 = A1** faktual, **D-11 `libcrux-ml-kem`**, **D-14 `vodozemac` Apache-2.0 + *hybrid* `libcrux-ml-kem`**, **D-15 = A** *casual/UI deniability*, dan **D-16 = B** sesi per pasangan pengguna dengan `room_id` hanya di AAD). Eksekusi Fase 1 tetap bersyarat seluruh **7 Gerbang Fase 0** lulus. Status **Gerbang 5 saat rev5: LULUS SEBAGIAN** (host Windows + cross-check Android `aarch64`/`armv7`/`x86_64`; benturan linker iOS `staticlib` vs `sqflite_sqlcipher` **belum terbukti** sampai ada build iOS nyata).

Status klaim dipisahkan: **(A) terbukti dari kode**, **(B) inferensi**, **(C) belum terverifikasi** + siapa yang bisa memverifikasi.

## Prinsip pengingat (mika, 17 Des 2026)

Rancangan keamanan yang bagus mengutamakan pengalaman pengguna, termasuk kejujuran dan batasan. Setiap keputusan v2 wajib lulus tiga uji: (1) pengguna biasa bisa memakainya tanpa berpikir, (2) batas jaminannya dinyatakan jujur, tidak dijual lebih, (3) kegagalannya terlihat jelas, bukan diam-diam. Keamanan yang membingungkan, memperlambat, atau menjanjikan berlebih adalah keamanan yang gagal dipakai.

## 1. Keadaan kini

### A. Terbukti dari kode (`development` HEAD `c65d31b`, rilis `v2.16.0`)

* **1:1 statis, `self_device`, & pola dekripsi *stateless*.** Identitas X25519 per akun; kunci room = ECDH(priv saya, pub lawan) → HKDF-SHA256 info `mekaar-room:{roomId}` → XChaCha20-Poly1305. Envelope `{"v":1,...}`. Tidak ada ratchet, tidak ada *forward secrecy*: kompromi satu *private key* membuka seluruh riwayat room itu, dulu dan nanti, sampai identitas diganti (`lib/data/services/e2ee_service.dart`). Fakta arsitektur tambahan yang berdampak langsung ke v2:
  * **Room `self_device`** (`e2ee_service.dart:500`) memakai ECDH ke kunci publik sendiri (tidak ada lawan).
  * **Tiga jalur dekripsi independen & paralel:** `MessageNotificationListener` (`lib/features/chat/providers/message_notification_listener.dart:160-179`), `ChatRepository.streamMessages` → `processBatch` yang memakai `Future.wait` paralel (`lib/data/repositories/chat_repository.dart:1494-1603`), dan `get_user_inbox` → `resolveLastMessageText` (`chat_repository.dart:1120-1166`).
  * ***In-place overwrite* pada edit & live location:** `editMessage()` (`chat_repository.dart:2468-2512`) dan `updateMessageContent()` (`chat_repository.dart:2291-2353`) menimpa kolom `messages.content` baris yang sama dengan ciphertext baru.
* **Backup PIN dipensiunkan penuh di `v2.16.0` (D-5 = A1 faktual).** Seluruh 7 API backup/restore PIN, helper KDF yatim, `needsRestore`, `_showE2eeRestoreDialog`, `chat_e2ee_restore_sheet.dart`, kait transaksi backup di `updateActivePin`/`SessionResetService`, `user_model.e2eeKeyBackup`, dan kolom select `e2ee_key_backup` telah dihapus (`e26363a`), sementara server ditutup oleh `supabase/migrations/165_retire_e2ee_key_backup.sql` (`UPDATE ... SET e2ee_key_backup = NULL` + trigger `BEFORE INSERT OR UPDATE` `SECURITY INVOKER` memaksa `NEW.e2ee_key_backup := NULL`). Identitas v1 kini murni *device-only* tanpa risiko *offline brute-force* $10^6$ atas backup PIN 6-digit.
* **Grup v1 Sender Keys (5 tabel, bukan 3).** Rantai per pengirim HKDF (`mekaar-sk-msg`/`mekaar-sk-next`), XChaCha20-Poly1305, Ed25519 diverifikasi sebelum dekripsi, SKDM bertanda tangan anti-rollback, rotasi 5.000 pesan/30 hari, *skipped keys* maks 1.000 (`lib/data/services/group_e2ee_service.dart`). State grup disimpan di **5 tabel** pada database Dart (`lib/data/services/group_sender_key_store.dart:285-289`): `group_sender_keys`, `group_sender_states`, `group_skipped_keys`, serta **`group_membership_tracker`** dan **`group_skdm_distributed`** (dua terakhir dibuat *lazy* via `CREATE TABLE IF NOT EXISTS` di luar migrasi skema utama `LocalMessageDatabase`). Grup v0 plaintext masih ada (`encryption_version` per room). Selain itu:
  * Cek `encVersion == 1` di `chat_repository.dart` dan `e2ee_room_status_provider.dart` sudah diperbaiki menjadi `>= 1` (`32fb003`).
  * Trigger `141_enforce_group_v1_encryption.sql` saat ini **hanya** melindungi `room_type = 'group'` (tidak mencakup room 1:1) dan mengecualikan `msg_type = 'system'`.
* **Database pesan tunggal (SQLCipher + FTS5 di Dart) & konsolidasi Shredder.** `LocalMessageDatabase` (`lib/data/services/local_message_database.dart`) mengelola satu berkas **`mekaar_local_messages.db`** dengan `sqflite_sqlcipher` (AES-256 + `PRAGMA secure_delete = ON`), dikunci satu kunci acak 256-bit di `FlutterSecureStorage` (`sqlcipher_message_db_key_v1`, *fail-closed* di `lib/core/storage/mekaar_secure_storage.dart`). Di dalamnya tersimpan pesan terdekripsi (`local_messages`), indeks FTS5 (`local_messages_fts`, `local_messages_fts_map`), draf, panggilan lokal, dan 5 tabel *state* grup. `DatabaseKeyService.shredFile()` telah didelegasikan ke `AegisShredderService.instance.shredFile` (`32fb003`, termasuk berkas `-wal`/`-shm`/`-journal`).
* **Mode Duress sudah dihapus; mode Guest adalah filter tampilan atas stream Supabase *live*.** Artefak Duress dan berkas `mekaar_decoy.db` dihapus oleh `DatabaseKeyService.destroyLegacyDuressArtifacts()` dan `LocalMessageDatabase.destroyLegacyDecoyMessageDb()`. **Koreksi total atas rev3:** `getDecoyRooms()` (`"Mekaar Official"`) adalah ***dead code*** — karena `LocalMessageDatabase.isDecoy` selalu `false` (`local_message_database.dart:55`), cabang `if (isDecoy)` di `chat_repository.dart:485-487` tidak pernah terpanggil. Mode Guest sebenarnya menampilkan **obrolan non-vault asli dari Supabase**, disaring lokal oleh `SessionVisibilityGate` (`lib/core/services/session_visibility_gate.dart`) + `PrivateContactRepository` (`lib/data/repositories/private_contact_repository.dart`; kolom cloud `is_vaulted` & `vault_slot` sudah dipensiunkan oleh `supabase/migrations/161_retire_user_contacts_is_vaulted.sql`).
* **Antrean referensi buram (`OpaqueNotificationQueueService`) & gerbang Guest pra-dekripsi.** `lib/data/services/opaque_notification_queue_service.dart` sudah mengenkripsi antrean dengan `XChaCha20-Poly1305` ke `SharedPreferences` (kunci di `FlutterSecureStorage`), termasuk struktur `senderChainKey`, `messageIndex`, `ciphertextB64`. Sejak `32fb003` (`v2.16.0`), gerbang Guest+Vault sudah dipasang di awal `MessageNotificationListener.handleInsert()` sebelum mutasi inbox, `_processLocalFirstUpdate()`, atau penulisan DB lokal.
* **Brankas berkas (*File Vault*) masih 2-jalur & derivasi kunci ganda.** `LocalVaultDatabase` (`lib/data/services/local_vault_database.dart`) masih membuat dua berkas DB terpisah (**`mekaar_vault_<uid>.db`** dan **`mekaar_vault_guest_<uid>.db`**) serta dua direktori `.aegis` terpisah (`vault_files/<uid>/master/` dan `vault_files/<uid>/guest/`). Pada `DatabaseKeyService._deriveArgon2KeyAndSlot` (`lib/data/services/database_key_service.dart:222-265`), derivasi kunci brankas berjalan **dua kali**: (1) lewat Rust (`memory_guard.rs`, Argon2id **64 MiB, `t=3`, `p=4`**) ke `slot_id` untuk `.aegis`, dan (2) lewat Dart `Isolate.run` (`_deriveArgon2idHexSync`, Argon2id **19 MiB, `t=2`, `p=1`**) menjadi *hex* `String` di *heap* Dart untuk membuka `sqflite_sqlcipher`.
* **Media, Bucket Private, & Legal Hold Supabase.** Bucket `chat-media` sudah `public = false` (`128_private_chat_media_bucket.sql`). Empat mekanisme server aktif **bergantung penuh pada kolom `public.messages.media_url`**: (1) RLS SELECT `can_access_chat_media()` (`128:48-58`), (2) pembersih objek orphan > 1 jam `purge_expired_chat_media_storage()` (`123:101-109`), (3) immediate purge `delete_message_for_everyone_with_media()` (`124:112-141`), dan (4) Legal Hold & hapus akun `delete_account_atomic()` (`152:307-366`). Di klien, `MediaUploadService` (`media_upload_service.dart:85-89`) memuat seluruh berkas (hingga 15 MB) ke RAM lalu mengenkripsinya di Dart (`E2eeService.encryptMedia`, padding blok 16 KB `MKP1`), sementara `stream_cipher.rs` (`MKST` v1) streaming 64 KB **belum** memiliki padding blok maupun kalkulasi `ciphertext_hash` (SHA-256).
* **Multi-perangkat & Panggilan WebRTC.** `DeviceRepository` (`lib/data/repositories/device_repository.dart`, tabel `user_devices`) saat ini **mengizinkan multi-device aktif bersamaan** tanpa *auto-revoke* perangkat lama saat login baru. Sementara `WebRtcSignalingService` (`lib/data/services/webrtc_signaling_service.dart:780-789`) mengirim SDP `a=fingerprint:sha-256` lewat Broadcast tanpa tanda tangan Ed25519 (verifikasi dilakukan manual via 4 emoji `CallE2eeHelper`).
* **Rust core (`mekaar_aegis_core`) & lisensi.** Crate di `rust/src/api/` berisi `memory_guard.rs` (`KEY_REGISTRY` berbasis `Zeroizing<[u8; 32]>`), `stream_cipher.rs` (`MKST` v1), `shredder.rs` (`OsRng` → `0x00` → `set_len(0)` → hapus), dan `safety_signature.rs`. `rust/Cargo.toml` membangun `crate-type = ["cdylib", "staticlib", "lib"]`. Repositori berlisensi **MIT** (`LICENSE`).
* **Trust records & aturan ganti perangkat.** TOFU + verifikasi manual, fingerprint X25519 dan Ed25519 terpisah, banner kunci berubah (`e2ee_key_trust_service.dart`). Aturan ganti perangkat: keypair baru, obrolan lama terhapus, verifikasi ulang per percakapan via PIN. Reaksi masih metadata plaintext server (KG-08 terbuka); legal hold pengecualian sah atas penghapusan.

### B. Inferensi

* Risiko terbesar v1 bukan komputer kuantum besok, melainkan **satu *private key* bocor = seluruh riwayat 1:1 terbuka** (perangkat disita terbuka, *offline brute-force* `e2ee_key_backup` PIN 6 digit yang saat ini bahkan sudah tidak dipakai restore, atau operator menukar kunci publik). Ratchet menyerang risiko ini langsung; PQC menyerang risiko panen-sekarang-dekripsi-nanti (HNDL).
* **Kebocoran ratchet di mode Guest** dan **crash split-brain 2-DB** (store kripto Rust vs `mekaar_local_messages.db` Dart) adalah dua sumber bug fatal paling mungkin bila pola *stateless* v1 dibawa langsung ke `vodozemac`.
* Menambahkan `rusqlite` + `bundled-sqlcipher` di Rust (`staticlib` iOS) berdampingan dengan `sqflite_sqlcipher` Dart berisiko tinggi memicu **konflik simbol linker C (`_sqlite3_*` / OpenSSL) di iOS** serta bloat biner +3–5 MB per ABI di Android.
* Derivasi kunci ganda di `DatabaseKeyService` membuat database metadata brankas jauh lebih murah di-*brute-force* (19 MiB, `t=2`, `p=1`) dibanding berkas `.aegis`-nya (64 MiB, `t=3`, `p=4`), sekaligus membiarkan *hex key* SQLCipher menetap di *heap* Dart tanpa `zeroize` deterministik.
* Keberadaan dua file `mekaar_vault_*.db` dan folder `vault_files/<uid>/master/` berdampingan dengan `guest/` merupakan sidik jari forensik ruang Master di level *filesystem*. Selama `mekaar_local_messages.db` + `local_messages_fts` dibuka satu kunci Keystore tunggal, mode Guest hanya memberikan *casual/UI deniability*, bukan *forensic disk deniability*.
* Membangun *state machine* Double Ratchet mandiri di Rust membawa risiko tinggi **kegagalan hening (*silent failure*)**. Menggunakan pustaka teraudit (`vodozemac` + `libcrux-ml-kem`) menutup risiko tersebut dengan lisensi permisif (MIT / Apache-2.0).

### C. Belum terverifikasi

* Performa `libcrux-ml-kem` (ML-KEM-768) dan `vodozemac` pada perangkat Android kelas bawah pengguna Mekaar (verifikasi: benchmark di perangkat mika pada Fase 1).
* Overhead ukuran biner APK/IPA dan hasil uji linker Android/iOS untuk perbandingan **`redb` (pure Rust) + AEAD per-entry** vs `rusqlite` + `bundled-sqlcipher` berdampingan dengan `sqflite_sqlcipher` (verifikasi: prototipe Fase 0, Gerbang 5).
* Strategi pemindahan metadata brankas (`vault_items`) ke store Rust agar kunci SQLCipher brankas 100% tidak pernah menyentuh *heap* Dart (verifikasi: keputusan desain Fase 0/4).

## 2. Tujuan & model ancaman

Urutan prioritas:

1. **Forward secrecy (FS) per pesan 1:1** — kompromi perangkat hari ini tidak membuka ciphertext pesan kemarin.
2. **Post-compromise security (PCS / *healing*)** — sesudah kompromi berhenti, percakapan pulih sendiri tanpa ganti identitas.
3. **Mitigasi HNDL (*Harvest Now, Decrypt Later*)** — ciphertext yang dipanen hari ini tidak terbuka oleh komputer kuantum relevan-kripto (CRQC) di masa depan.
4. **Isolasi *key material* & *state* kripto di Rust (batas jujur 9A):** tidak ada *private key*, *chain key*, maupun *ratchet state* yang menetap di *heap* Dart; seluruh siklus hidup kunci sesi dikelola `memory_guard.rs` (`Zeroizing`). *Catatan jujur 9A (22 Des 2026):* kunci master `redb` disimpan di Android Keystore/Keychain via `flutter_secure_storage`, dikirim ke Rust lewat `AegisMemoryGuardService`, dan buffer `Uint8List` Dart di-zeroize segera sesudah FFI — ini melindungi *at-rest / disk forensics*, bukan kompromi runtime memori proses Dart.
5. **Operator tidak bisa** membaca atau menukar kunci diam-diam tanpa terdeteksi (batas: deteksi, bukan pencegahan mutlak, selama direktori kunci berada di server).
6. **Kompatibilitas lisensi permisif, integritas storage/Legal Hold, & fitur khas Mekaar** — tetap kompatibel dengan lisensi MIT (bebas *copyleft* AGPL-3.0), tidak mematahkan RLS/purge/Legal Hold Supabase (`123`/`124`/`128`/`152`), tanpa nomor telepon, mempertahankan brankas/mode Guest, SOS, dan aturan ganti perangkat = putus kontinuitas.

Di luar cakupan: metadata server (siapa bicara dengan siapa, kapan) — jalur *sealed-sender* terpisah bila pernah diinginkan.

## 3. Arsitektur Inti: *Thick Rust, Thin Dart*

Protokol v2 menjadikan `mekaar_aegis_core` sebagai **mesin kripto ber-*state* tunggal** (*Thick Rust*) yang membungkus `vodozemac` (Olm) dan `libcrux-ml-kem` (serta *Sender Keys* Mekaar yang di-porting) di balik *trait* internal, sementara Flutter/Dart berperan sebagai lapisan UI, transport jaringan Supabase, dan tampilan pesan (*Thin Dart*).

### Prinsip Pemisahan Tanggung Jawab

| Lapisan | Tanggung Jawab di v2 | Yang Dilarang |
| :--- | :--- | :--- |
| **Rust (`mekaar_aegis_core`)** | Kepemilikan penuh identitas kripto, *prekey*, *state* sesi `vodozemac` (Olm) + *PQ hybrid state* (`libcrux-ml-kem`), *Sender Keys* grup (5 state), jalur `v2-self`, enkripsi *streaming* media `MKST` v2, derivasi kunci tunggal (`memory_guard.rs`), pemusnahan berkas tunggal (`shredder.rs`), serta DB kripto atomik (*Two-Phase Staging*). | Melakukan panggilan jaringan langsung (tetap agnostik transport agar mudah diuji dan di-*fuzz*). |
| **Flutter / Dart** | UI, transport Supabase (Realtime/RPC), antrean pengiriman, **Single Decryption Coordinator** serial per `peer_user_id` (1:1) / `group_id` (grup), penyimpanan riwayat *plaintext* untuk pencarian/tampilan di `mekaar_local_messages.db` (batas FS dinyatakan jujur: perangkat terbuka membaca DB UI), gerbang `SessionVisibilityGate` sebelum dekripsi, dan orkestrasi mode (Master/Guest). | Menjalankan dekripsi Olm paralel (`Future.wait`) atau multijalur, menyimpan/menurunkan kunci SQLCipher brankas via Isolate Dart, menyentuh *private key* / *ratchet state* mentah di *heap* Dart, atau memakai `DatabaseKeyService.shredFile()`. |

### Lima Pilar Implementasi

1. **Batas FFI Tingkat Tinggi (`flutter_rust_bridge`) + *Single Decryption Coordinator*:**
   * Dart tidak pernah meminta kunci mentah dari Rust. Interaksi dibatasi pada perintah berlevel pesan (`init_session`, `encrypt_message`, `decrypt_envelope`, `ack_message_persisted`, `encrypt_media_file`, `export_prekey_bundle`).
   * Di dalam Rust, `vodozemac` dan `libcrux-ml-kem` disembunyikan di balik *trait* `ProtocolEngine` + *field* versi amplop `"v": 2` agar mesin kripto bisa diganti pada `v3` tanpa merombak Dart/Supabase.
   * **Single Decryption Coordinator (wajib):** Seluruh jalur masuk (`MessageNotificationListener`, `streamMessages`, `resolveLastMessageText`) wajib menyalurkan amplop v2 lewat **satu antrean serial per `peer_user_id` untuk sesi 1:1** (dan per `group_id` untuk grup) — karena di bawah arah **D-16 (B)**, pesan serentak di room `normal` dan `guardian` berbagi satu sesi Olm+PQ yang sama — agar tidak terjadi balapan dekripsi atau lonjakan *skipped keys* palsu. Hapus `Future.wait` pada dekripsi batch di `chat_repository.dart:1494`.

2. **Transaksi Atomik + *Two-Phase Staging* (Anti-Message-Loss):**
   * Karena plaintext UI disimpan di DB terpisah (`mekaar_local_messages.db` di Dart), transaksi *"decrypt + pickle commit"* saja **tidak cukup**: crash OS tepat setelah commit DB Rust dan sebelum Dart menulis plaintext akan memusnahkan kunci pesan selamanya (**pesan hilang hening**).
   * **Solusi *Two-Phase Staging*:** Transaksi atomik di store Rust menyimpan `(message_id → plaintext staging terenkripsi)` **bersamaan** dengan pembaruan *pickle* `vodozemac` + *PQ epoch state*. Setelah Dart sukses menulis plaintext ke `mekaar_local_messages.db`, Dart memanggil `ack_message_persisted(message_id)` agar Rust menghapus baris staging tersebut. Jika aplikasi crash sebelum `ack`, pemanggilan ulang `decrypt_envelope(message_id)` mengembalikan plaintext dari staging secara idempoten tanpa menyentuh ratchet lagi.

3. **Penyimpanan Kripto Rust (`redb` Pure Rust + AEAD vs SQLCipher) & Kejujuran Mode Guest:**
   * Karena seluruh *state* kripto disimpan dalam **satu tabel homogen** berisi *blob* terenkripsi AEAD (`XChaCha20-Poly1305`) per-entry, DB kripto Rust **tidak membutuhkan SQLCipher maupun OpenSSL**. Kandidat utama Fase 0 adalah **`redb`** (embedded ACID B-tree **100% pure Rust**, MIT/Apache-2.0, *copy-on-write crash-safe*, **nol konflik simbol linker iOS/Android**), yang diadu langsung melawan `rusqlite`+`bundled-sqlcipher` pada Gerbang 5.
   * **Batas jujur master key `redb` (9A, terkunci 22 Des 2026):** Kunci master store `redb` disimpan di Android Keystore/Keychain via `flutter_secure_storage`, dikirim ke Rust lewat `AegisMemoryGuardService`, dan salinan buffer `Uint8List` Dart di-zeroize segera sesudah FFI (melindungi *at-rest / disk forensics*, bukan kompromi RAM proses Dart).
   * **Penghapusan derivasi kunci ganda + auto-rekey brankas:** Hapus `_deriveArgon2idHexSync` (19 MiB) di Dart dan jalankan seluruh derivasi Argon2id (64 MiB, `t=3`, `p=4`) satu kali di `memory_guard.rs`. Wajib sertakan jalur **auto-rekey satu kali** di `LocalVaultDatabase.openVault` agar pengguna brankas 19 MiB lama tidak terkunci. *Catatan jujur:* selama metadata `vault_items` masih dibuka via `sqflite_sqlcipher` Dart, kunci SQLCipher secara teknis masih melintasi *heap* Dart sekali saat `openDatabase`; eliminasi 100% menuntut pemindahan metadata brankas ke store Rust.
   * **Gerbang Guest di pintu masuk `handleInsert`:** `SessionVisibilityGate` wajib memeriksa status kontak *vaulted* **sebelum** memanggil Rust di `MessageNotificationListener.handleInsert` — amplop kontak Master yang masuk saat Guest aktif langsung diarahkan ke `OpaqueNotificationQueueService` tanpa memajukan ratchet Olm maupun menulis ke `mekaar_local_messages.db`.
   * **Kejujuran *deniability* (TERKUNCI D-15 = A, 20 Des 2026):** Selama `mekaar_local_messages.db` + FTS5 + cache `decrypted_<msgId>.*` + `SharedPreferences` antrean buram + `PrivateContactRepository` masih menggunakan satu kunci Keystore tunggal, v2 **tidak** mengejar klaim *forensic disk deniability* semu. Mode Guest dikunci jujur sebagai ***casual/UI deniability*** (konsisten dengan prinsip privasi bukan keamanan semu); fokus nyata adalah memblokir dekripsi kontak *vaulted* saat Guest aktif, menghapus derivasi kunci ganda 19 MiB vs 64 MiB, dan menyatukan direktori `vault_files/<uid>/master/` & `guest/`.

4. **Enkripsi Media Terpadu di Rust (Kompatibel RLS & Legal Hold):**
   * **Koreksi wajib atas rev3:** Kolom `public.messages.media_url` **tetap wajib menyimpan path anonim `blobs/<uuid>.bin`** (tanpa `roomId`, `userId`, waktu, atau ekstensi asli). Menghapus `media_url` dari kolom SQL akan mematahkan RLS `can_access_chat_media()` (Migrasi 128), orphan cleanup > 1 jam (Migrasi 123), immediate purge (Migrasi 124), dan Legal Hold/hapus akun (Migrasi 152).
   * Metadata sensitif `{media_key, ciphertext_hash, cipher_format, orig_size, mime, file_name}` dimasukkan ke dalam *payload* terenkripsi 1:1 / grup.
   * `stream_cipher.rs` diperluas dari `MKST` v1 ke **`MKST` v2** dengan **padding blok kelipatan 16 KB** (setara `MKP1` Dart saat ini) + **streaming SHA-256** untuk menghitung `ciphertext_hash` tanpa memuat berkas 15 MB ke RAM.

5. **Kontrak `editMessage`, Live Location, & `self_device`:**
   * **Event *append-only* (tanpa *in-place overwrite*):** Pada room v2, `editMessage()` dan pembaruan live location tidak lagi menimpa kolom `messages.content` baris lama dengan ciphertext Olm baru (yang memicu timbunan *skipped keys* yatim bagi penerima *offline* dan membuat pengirim tak bisa mendekripsi ulang pesannya sendiri). Keduanya dikirim sebagai **event/pesan kontrol terenkripsi *append-only*** (memakai jalur yang sama dengan reaksi V2-5).
   * **Jalur `v2-self`:** Room `self_device` ("Pesan Tersimpan") memakai enkripsi AEAD `XChaCha20-Poly1305` dengan kunci simetris lokal perangkat di store Rust (bukan sesi Olm 2-pihak). `ChatRepository` **tidak pernah** mengirim pesan `sender_id == currentUserId` ke `decrypt_envelope` Olm.

## 4. Pilihan ratchet 1:1 & Fondasi Pustaka (`vodozemac`)

| Pilihan | FS | Healing (PCS) | Risiko *Silent Failure* | Lisensi & Catatan |
| :--- | :--- | :--- | :--- | :--- |
| A. Simetris saja (rantai HKDF) | Ya, per pesan | Tidak | Rendah | Kunci awal bocor = masa depan bocor |
| B. Bangun Double Ratchet mandiri di Rust | Ya | Ya, tiap *turn* | **Tinggi** | Rawan *bug* tersembunyi di *skipped keys* / *glare* / uji bias sendiri |
| C. `libsignal-protocol` resmi (`signalapp/libsignal`) | Ya | Ya (klasik + SPQR) | Sangat rendah | **AGPL-3.0** (mengikat biner gabungan; potensi friksi Apple App Store & *closed-source*) |
| **D. `vodozemac` (Olm) + lapisan `libcrux-ml-kem`** | **Ya** | **Ya (klasik via Olm)** | **Rendah** | **Apache-2.0** (kompatibel MIT), diaudit Least Authority (2022), *pickling* Serde matang |

**Keputusan terkunci mika 17 Des 2026 (D-14): Opsi D — `vodozemac` (`v0.12.x`, Apache-2.0) di balik *trait* internal, ditambah lapisan *hybrid* `libcrux-ml-kem` di luar Olm.**

Batasan & disiplin pemakaian `vodozemac` yang wajib dipatuhi di Fase 0–1:

* **Dilarang memakai `low-level-api` Olm:** Gunakan hanya API publik `olm::Account` dan `olm::Session` beserta Serde *pickling* bawaannya.
* **Kejujuran primitif kawat Olm:** Di dalam lapisan Olm, enkripsi pesan menggunakan spesifikasi Matrix Olm (**X25519 + AES-256-CBC + HMAC-SHA256 terpotong 8-byte** — catatan protokol audit Least Authority 2022), bukan XChaCha20-Poly1305. Lapisan *hybrid* PQ luar dan *streaming* media tetap memakai **XChaCha20-Poly1305** (AEAD 16-byte tag), sehingga setiap amplop v2 di jaringan tetap terotentikasi penuh oleh tag Poly1305 128-bit.
* **Aturan *simultaneous initiation* (*glare*):** Lapisan orkestrasi Rust menetapkan *tie-breaker* deterministik (perbandingan leksikografis `IK_X25519`). **Koreksi penting:** saat glare terjadi, pesan inisiasi dari pihak yang "kalah" *tie-breaker* tetap terenkripsi dengan `SS_MLKEM` milik *prekey* pihak "menang" — Rust **wajib mendekripsi pesan *in-flight* tersebut terlebih dulu** sebelum mengonvergensikan ke satu sesi aktif agar pesan pembuka tidak hilang.
* **Bonus bawaan:** `vodozemac` menyediakan modul **SAS** (verifikasi emoji/angka) yang dapat dievaluasi untuk verifikasi identitas.

## 5. Hybrid KEM: X25519 (Olm) + `libcrux-ml-kem` (ML-KEM-768)

Karena `vodozemac` tidak menyediakan hook PQXDH di dalam *root key* Olm tanpa meretas internalnya, proteksi kuantum diterapkan sebagai **lapisan *hybrid* terikat transkrip di luar Olm** menggunakan **`libcrux-ml-kem`** (FIPS 203 final, Apache-2.0/MIT, terverifikasi formal dengan `hax`/F\* untuk bebas *panic* & *constant-time* anti-KyberSlash, pembuktian FIPS 203 per Des 2026, serta digunakan di produksi Signal SPQR):

1. **Handshake awal (*Hybrid Outer Layer*, batas jujur 5A):** Saat Alice menginisiasi sesi v2 dengan Bob, Alice melakukan dua operasi serentak: (a) membuat sesi *outbound* `vodozemac::olm::Session` menggunakan *identity key* + *one-time prekey* X25519 Bob (atau *last-resort Olm fallback key* bertanda tangan bila pool OTK habis, **2A**), dan (b) mengenkapsulasi `SS_MLKEM` (32 byte) terhadap kunci publik **ML-KEM-768 statis** Bob pada **epoch 1** (keputusan pemilik **5A**: *PQ one-time prekeys* belum dipublikasikan di epoch 1).
2. **Satu Kunci AEAD Tetap per `pq_epoch` + *Transcript Binding* (Koreksi rev3):**
   * **Jangan membangun ratchet simetris kedua di lapisan luar.** Meratchet kunci pembungkus luar per pesan memaksa terciptanya `pq_msg_counter` dan tabel *skipped keys* kedua — mengembalikan risiko *silent failure* yang justru dihindari dengan memilih `vodozemac`.
   * Dari `SS_MLKEM` diturunkan **satu kunci pembungkus AEAD tetap untuk seluruh `pq_epoch`** via HKDF-SHA256 label `mekaar-v2-pq-outer` dengan *salt* berupa *transcript hash* sesi (`IK_X25519_A || IK_Ed25519_A || IK_X25519_B || IK_Ed25519_B || pq_epoch`). Setiap amplop Olm dibungkus `XChaCha20-Poly1305` memakai **24-byte random `XNonce`** (aman secara kriptografis hingga $2^{64}$ pesan per epoch) dengan **`room_id` + `sender_id` + header v2 sebagai AAD**. Penyerang wajib mematahkan **X25519/Olm dan ML-KEM-768** sekaligus, dan `room_id` di AAD mencegah *cross-room replay* antara room `normal` dan `guardian`.
   * **Ruang lingkup sesi terhadap dual-room (D-16 condong B, dikonfirmasi di Fase 0 Gerbang 3):** Mekaar mengizinkan pasangan pengguna yang sama memiliki **dua room 1:1** (`normal` dan `guardian`; SKDM grup selalu lewat `'normal'`, `group_key_distribution_service.dart:470`). Dengan arah **B (sesi Olm+PQ per pasangan `user_id`, `room_id` hanya di AAD)**, dual-room tidak menggandakan *handshake* dan klaim *prekey*. Dua implikasi wajib yang harus divalidasi di Gerbang 3: (a) **lock serial dekripsi per `peer_user_id`** (bukan per `room_id`), dan (b) **`burn_on_exit` / `scheduled_wipe` satu room tidak boleh mereset sesi Olm+PQ pasangan** agar room pasangannya tidak ikut putus.
3. **Rotasi *Acknowledged PQ Epoch* Berkala (Tahan Paket Hilang):** Ambang 7 hari atau 1.000 pesan menggunakan **state *acknowledged PQ epoch* eksplisit** dengan jendela terima terbatas `(current_epoch, previous_epoch)` untuk pesan *in-flight*: pengirim menyertakan *ephemeral ML-KEM-768 pubkey* (ditandatangani `IK_Ed25519` + `pq_epoch`) hingga menerima `ciphertext` balasan untuk `pq_epoch + 1`. Ack lawan hanya menghentikan pengiriman ulang `pq_ct` (`outbound_pq_ct`), **bukan** menghapus `previous_epoch`; kunci `previous_epoch` dipertahankan hingga batas maksimum **32 pesan epoch kini** atau **7 hari** sejak promosi (mana lebih dulu) sebelum di-zeroize dan dihapus.
4. **Batas jaminan yang dinyatakan jujur (5A, 22 Des 2026):** Pada **epoch 1**, `pq_sk` ML-KEM-768 bersifat statis per perangkat (`pqOpks` kosong), sehingga desain memberikan **perlindungan HNDL aktif sejak pesan pertama**, **FS per pesan** (Olm), **PCS klasik tiap giliran balas** (Olm), sedangkan **FS PQ & PCS PQ tertunda dimulai pada epoch ≥ 2** lewat rotasi *acknowledged ephemeral PQ rekey*. SPQR penuh tetap di luar cakupan v2.

## 6. Tanda tangan & *Cross-Binding* Identitas

* Pertahankan **Ed25519** untuk penandatanganan *prekey bundle*, *PQ epoch rekey*, dan SKDM grup; **tunda ML-DSA** karena tidak ada risiko HNDL retroaktif untuk tanda tangan yang sudah diverifikasi, namun siapkan *field* versi dan slot tanda tangan kedua sejak format v2.
* **Wajib *Cross-Binding* X25519 + Ed25519:** `IK_Ed25519` wajib menandatangani seluruh *bundle* termasuk `IK_X25519 || user_id || device_id || bundle_version || serial`, dan kedua kunci publik (`IK_X25519 || IK_Ed25519`) wajib masuk ke *transcript hash* lapisan PQ maupun AD amplop awal untuk menutup serangan *unknown key-share* dan *key-substitution*.

## 7. Prekey bundle di server

Server Supabase menyimpan *bundle* publik per pengguna:

* *Identity key* X25519 + Ed25519 (jangka panjang, basis *safety number*).
* *Signed prekey* X25519 (rotasi mingguan, ditandatangani `IK_Ed25519`).
* *One-time prekeys* X25519 (`vodozemac::olm::Account`, batch 50–100, sekali pakai, dihapus atomik server sesudah diklaim via `FOR UPDATE SKIP LOCKED`), masing-masing ditandatangani terpisah oleh `IK_Ed25519` (`OTK_DOMAIN`), **ditambah 1 *last-resort Olm fallback key*** (`generate_fallback_key`, **2A**) yang ditandatangani dengan domain terpisah **`FALLBACK_OTK_DOMAIN`** (`b"mekaar-v2-fallback-otk-sig-v1"`) sehingga server tidak dapat menyamarkan fallback sebagai OTK reguler. Fallback otomatis dirotasi & diunggah ulang sesudah terpakai pada `PreKeyMessage` masuk (atau usia ≥ 7 hari / pool 0) sementara `previous_fallback_key` dijaga untuk pesan *in-flight*.
* Kunci publik PQ ML-KEM-768 (`libcrux-ml-kem`, **5A**): **1 kunci statis per perangkat** pada epoch 1 (1.184 B, tanpa batch PQ *one-time prekeys* pada rilis v2 awal). *Forward Secrecy* PQ dimulai pada epoch ≥ 2 melalui rotasi *ephemeral*. Tambahkan **ambang *auto-replenish* proaktif** X25519 OTK (unggah ulang otomatis saat sisa < 20 kunci) untuk mengantisipasi lonjakan klaim distribusi SKDM grup baru.
* **Rate limit mencakup fallback:** pada RPC `claim_v2_prekey_bundle`, batas `10 klaim / 10 menit` per pasangan `(caller_id, target_id)` dieksekusi **sebelum** pemilihan OTK maupun fallback, sehingga klaim fallback tetap dibatasi rate limit per pasangan (diverifikasi di probe skenario `09`).

**Mitigasi penyalahgunaan & integritas:**

* Rust menolak *bundle* tak bertanda tangan atau nomor seri *bundle* yang mundur (*anti-rollback*). Pemakaian *last-resort* ditampilkan lewat penanda jujur di UI chip.
* **Proteksi *prekey exhaustion* di Supabase:** RPC pengambilan *bundle* dibatasi lewat RLS (hanya kontak terhubung / undangan aktif / satu grup aktif) + *rate limit* berbasis pasangan `(caller_id, target_id)` (dengan arah **D-16 condong B**, dual-room tidak lagi menggandakan klaim *prekey*; *rate limit* cukup memberi ruang wajar bagi *re-handshake* terotentikasi).
* **Isolasi SOS/Guardian:** Jalur darurat SOS tidak bergantung pada *prekey* lawan dan tetap berjalan di luar sesi ratchet seperti saat ini.

## 8. Semantik backup PIN baru & Identitas

Karena kode v1 hari ini sudah mengalami *split-brain* (`ensureIdentity()` sudah *device-only*, namun `auth_provider.dart`, `pin_screen.dart`, dan `session_reset_service.dart` masih menulis `profiles.e2ee_key_backup`):

* **Quick Win pra-v2 (rekomendasi segera):** Hentikan penulisan `profiles.e2ee_key_backup` di `auth_provider.dart`, `pin_screen.dart`, dan `session_reset_service.dart`, lalu kosongkan kolom server agar risiko *offline brute-force* $10^6$ atas backup PIN 6 digit langsung hilang **bahkan sebelum Fase 1 v2 dimulai**.
* **A1 (*Device-only identity*, rekomendasi utama v2):** Tanpa backup *private key* di server. Perangkat baru membuat identitas baru secara penuh (memicu verifikasi ulang jujur), obrolan lama tidak pulih. PIN 6 digit hanya dipakai lokal untuk membuka aplikasi dan brankas via `memory_guard.rs`.
* **A2 (Opsi cadangan bila daftar *trust* wajib pulih):** Backup hanya `IK_Ed25519` + daftar *trust* dengan *Recovery Key* acak 128/256-bit luring (bukan PIN 6 digit); riwayat lama tetap tidak pulih.

Yang **tidak pernah** dibackup: *pickle* sesi `vodozemac`, *PQ epoch keys*, *private one-time prekeys*, *private last-resort ML-KEM*, dan *sender keys* grup.

## 9. Grup

* **V2-1 Riwayat anggota baru:** Tidak mendapat riwayat sebelum bergabung. Pertahankan.
* **V2-2 Kerahasiaan pasca-keluar & penegakan `group_epoch`:** Rotasi aktif *sender key* semua anggota terpicu peristiwa anggota keluar/dikeluarkan (menutup KG-02). Server Supabase menegakkan `group_epoch` monoton pada RPC kirim pesan grup dan menolak amplop dengan `group_epoch` usang.
* **V2-3 Grup v0:** Migrasi paksa ke v2 saat semua anggota memakai klien v2; beri label jujur sampai waktu itu, lalu bekukan (hanya-baca) pada tanggal yang diumumkan.
* **V2-4 Penegakan enkripsi server (diperluas ke 1:1):** Perluas trigger `141_enforce_group_v1_encryption.sql` agar menolak *plaintext* di **room 1:1 v2 maupun grup v2**, serta batasi pengecualian `msg_type = 'system'` agar tidak menjadi celah injeksi plaintext.
* **V2-5 Reaksi, edit, live location, & `reply_to_id`:** Reaksi (menutup KG-08), `editMessage`, dan pembaruan live location pada room v2 dikirim sebagai **event kontrol terenkripsi *append-only*** yang disaring di `get_user_inbox`, `MessageNotificationListener`, dan webhook push FCM. Karena `reply_to_id` dipindah ke dalam amplop, `LocalMessageDatabase` wajib mengindeks `reply_to_id` hasil dekripsi agar fitur *jump-to-reply* (`chat_repository.dart:1917`) tetap bekerja.
* **V2-6 Backup/keberlanjutan grup:** *Sender key* tidak dibackup; perangkat baru meminta SKDM ulang.
* **V2-7 Kepercayaan verifikasi anggota:** *Safety number* per anggota + penanda terverifikasi; perubahan identitas memicu banner grup.
* **V2-8 Bentuk ratchet grup (rekomendasi diperkuat):** Seluruh SKDM dikirim lewat sesi 1:1 v2 (`vodozemac` + `libcrux-ml-kem`) di Rust sehingga celah HNDL grup tertutup lewat 1:1. **Rekomendasi: porting *Sender Keys* v1 Mekaar ke Rust** (mempertahankan `XChaCha20-Poly1305`, canonical AAD, batas keras 1.000 *skipped keys*, dan seluruh **5 tabel state grup** termasuk `group_membership_tracker` & `group_skdm_distributed`) alih-alih pindah ke `vodozemac::megolm` yang menurunkan primitif ke AES-256-CBC + HMAC-SHA256.

## 10. Migrasi v1 → v2, Single-Device, & koeksistensi

* **Audit cek versi `== 1`:** Perbaiki seluruh pengecekan `encVersion == 1` (seperti di `chat_repository.dart:116, 2071`) menjadi `>= 1` atau pencabangan eksplisit per versi sebelum `encryption_version = 2` diaktifkan.
* **Penegakan *single-active-device* (konsisten dengan D-9):** Karena `user_devices` saat ini mengizinkan multi-device aktif bersamaan, publikasi *bundle* perangkat baru wajib menaikkan `device_epoch` / `bundle_serial`, otomatis mengirim `device_commands` (`logout` / `superseded`) ke perangkat lama, dan **menolak `INSERT` pesan v2 / klaim prekey dari `device_id` usang** di level RPC/RLS.
* Negosiasi per room: `encryption_version` 2 aktif hanya bila **kedua** pihak (1:1) atau semua anggota aktif (grup) mengumumkan dukungan v2 di *bundle*.
* Pesan v2 ke klien lama **tidak** diturunkan diam-diam ke v1 — pengirim diberi pilihan jujur berlabel atau batal untuk mencegah *forced downgrade*.
* Sesi v2 dimulai bersih (*handshake* baru); riwayat v1 tetap terbaca lokal di `mekaar_local_messages.db` sampai room diarsipkan/dihapus. Kunci identitas v1 dan backup PIN v1 di server dimusnahkan sesudah masa transisi (mis. 90 hari).
* Legal hold membekukan penghapusan, bukan memaksa dekripsi atau migrasi paksa.

## 11. Metadata & reaksi

Ratchet/PQC tidak menyembunyikan graf sosial maupun waktu pengiriman di Supabase. Yang diperbaiki di v2: reaksi/edit/live-location terenkripsi (V2-5), *padding* ukuran pesan ke kelipatan blok (dengan catatan jujur bahwa *timing correlation* dan selisih ukuran ekstrem reaksi vs lampiran masih dapat diamati secara statistik), dan enkripsi *streaming* media `MKST` v2 dengan padding 16 KB + hash SHA-256 di Rust.

## 12. Verifikasi identitas / *safety number*

* *Safety number* diturunkan di Rust dari `IK_X25519 + IK_Ed25519` kedua pihak (bisa memanfaatkan modul SAS `vodozemac`), ditampilkan sebagai angka + QR; *trust record* lokal mencakup nomor seri *bundle*.
* Perubahan identitas memicu banner; sesuai keputusan **1B (22 Des 2026)**, untuk kontak yang sudah pernah diverifikasi manual (`verified`), pengiriman v2 **dibekukan penuh** (dan Rust menolak menimpa sesi lama dengan `PEER_IDENTITY_CHANGED`) sampai pengguna meninjau & menyetujui secara eksplisit. Untuk kontak TOFU (`unverified`), banner peringatan non-blocking tetap ditampilkan tanpa menghentikan pengiriman.
* **Isolasi namespace trust v1 vs v2:** `E2eeKeyTrustService` memisahkan catatan kepercayaan menjadi `KeyTrustNamespace.v1` (`e2ee_key_trust_<owner>_<peer>`) dan `KeyTrustNamespace.v2` (`e2ee_key_trust_v2_<owner>_<peer>`) tanpa menarik record v1 ke v2. Kontak `verified` di v1 tidak pernah memicu *false-positive freeze* saat pertama memakai v2, dan `markVerified` v2 tidak menimpa catatan v1.
* **Perilaku pesan masuk dari identitas baru:** Rust menolak dekripsi `decrypt_envelope` dengan `PEER_IDENTITY_CHANGED` tanpa menimpa sesi aktif. Bila kontak berstatus `verified`, room langsung masuk `v2IdentityFrozen`; begitu pengguna menyetujui perubahan lewat `acceptVerifiedPeerIdentityChange`, sesi lama dihapus via `v2_reset_peer_session` (**3A**) agar pesan `PreKey` masuk berikutnya dari perangkat baru diterima bersih.
* **Quick Win opsional untuk panggilan WebRTC (D-10):** Meski pengikatan kunci media WebRTC ke ratchet ditunda ke v2.1, menandatangani SDP `a=fingerprint:sha-256` dengan `IK_Ed25519` saat v2 sudah otomatis menutup risiko MITM operator di `WebRtcSignalingService` dengan biaya sangat rendah.

## 13. Performa & ukuran

* **Per pesan 1:1:** Amplop Olm (AES-256-CBC + HMAC-SHA256) dibungkus AEAD `XChaCha20-Poly1305` lapisan PQ (overhead \~40–60 B). Seluruh siklus baca-*pickle* → dekripsi → tulis staging → commit *pickle* selesai dalam satu panggilan FFI Dart–Rust.
* **Per *handshake* / rotasi *PQ epoch*:** +1.088 B *ciphertext* ML-KEM-768 (+1.184 B *ephemeral public key* + 64 B tanda tangan Ed25519 saat inisiasi *PQ epoch* baru).
* **Bundle server per pengguna (aktual epoch 1, 5A + 2A):** ±10–15 KB (1 kunci publik ML-KEM-768 1.184 B + 1 *fallback key* Olm bertanda tangan + 50–100 X25519 OTK bertanda tangan).
* **Komputasi:** `libcrux-ml-kem` beroperasi di orde puluhan mikrodetik pada CPU modern; performa di ponsel Android kelas bawah diukur di Fase 1 (C).

## 14. Pustaka, lisensi & risiko

* **Kripto inti & penyimpanan Fase 0A di `mekaar_aegis_core` (semua permisif, kompatibel MIT, `rust/Cargo.lock` di-pin & `cargo test` paralel aktif di CI):**
  * **`vodozemac = "0.12.0"` (`default-features = false`, `features = ["precomputed-tables"]`, Apache-2.0):** Double Ratchet (Olm), SAS, dan Serde *pickling* — tanpa `libolm-compat` dan tanpa `low-level-api`. Diaudit eksternal oleh Least Authority (2022).
  * **`libcrux-ml-kem = "0.0.13"` (`default-features = false`, `features = ["mlkem768", "std"]`, Apache-2.0):** ML-KEM-768 FIPS 203 final, terverifikasi formal (`hax`/F\* untuk bebas *panic* & *constant-time* anti-KyberSlash, pembuktian FIPS 203 Des 2026), dipakai di produksi Signal SPQR.
  * **`redb = "5.0.1"` (MIT/Apache-2.0, 100% pure Rust, ACID *copy-on-write*) + AEAD `XChaCha20-Poly1305` per-entry** — nol dependensi C/OpenSSL; status uji linker dicatat jujur di Gerbang 5.
* **Pembanding Fase 0 (cadangan bila build iOS `redb` bermasalah):** `rusqlite` + `bundled-sqlcipher`. Hanya dipilih bila lulus uji linker rilis iOS + Android dan memberi keunggulan konkret.
* **Wajib sebelum v2 menjadi bawaan:** vektor uji NIST ACVP untuk `libcrux-ml-kem`, uji *interoperability* + *property-based testing* (`proptest`) untuk *glare* (termasuk pesan *in-flight* pihak kalah), paket hilang/duplikat pada rotasi *PQ epoch*, *crash-recovery* *Two-Phase Staging* (kill di antara DB Rust & DB Dart), *fuzzing* parser amplop v2, serta tinjauan eksternal.

## 15. Fase pengerjaan & estimasi

Gerbang stabil tetap prasyarat mulai.

* **Fase 0 — Spesifikasi tertulis & 7 Gerbang Prototipe (`2–3 minggu`):**
  1. **Gerbang 1 (Pickling atomik) — STATUS: LULUS (prototipe Fase 0B, 20 Des 2026):** `CryptoStore::save_account_and_session` menyimpan `AccountPickle` + `StoredPeerSession` (`SessionPickle` + `PqEpochState`) terenkripsi AEAD per-entry dalam 1 transaksi `redb`; transaksi yang di-*abort* sebelum `commit()` terbukti mempertahankan state lama (`gate1_atomic_pickle_commit_and_abort_preserves_prior_state`).
  2. **Gerbang 2 (Glare Olm + PQ) — STATUS: LULUS (prototipe Fase 0B, 20 Des 2026):** `VodozemacPqEngine` menerapkan *tie-breaker* deterministik `local_x25519 < peer_x25519` dengan urutan: (a) coba dekripsi `PreKey` berulang dengan sesi aktif lebih dulu (hasil temuan `proptest`!), (b) bila gagal (*glare* sesungguhnya), dekripsi pesan *in-flight* pihak lawan via `create_inbound_session` sebelum konvergensi (`gate2_glare_simultaneous_prekey_decrypts_both_inflight_and_converges`).
  3. **Gerbang 3 (Ikatan transkrip PQ & model sesi D-16 B) — STATUS: LULUS (prototipe Fase 0B, 20 Des 2026; diperbarui F-6/F-7):** *cross-binding* `SignedPrekeyBundle` + penolakan rollback serial, HKDF-SHA256 `mekaar-v2-pq-outer` terikat transkrip (1 kunci AEAD tetap per `pq_epoch`), jendela `(current_epoch, previous_epoch)` maks **32 pesan epoch kini atau 7 hari** (mana lebih dulu), ack hanya menghentikan pengiriman ulang `pq_ct` (epoch 1 tetap tanpa forward secrecy PQ), serta sesi per `peer_user_id` dengan `room_id` hanya di AAD anti *cross-room replay* (`gate3_transcript_binding_cross_binding_rollback_and_dual_room_aad`, `proptest_tampered_header_or_ciphertext_always_rejected`).
  4. **Gerbang 4 (*Two-Phase Staging* anti-message-loss) — STATUS: LULUS (prototipe Fase 0B, 20 Des 2026):** `commit_decrypt_and_stage` menulis update ratchet + `v2_staging[message_id]` dalam 1 transaksi `redb`; simulasi crash (tutup & buka ulang DB sebelum `ack_message_persisted`) terbukti idempoten tanpa memajukan ratchet (`gate4_two_phase_staging_crash_before_ack_is_idempotent_and_no_message_loss`, `proptest_dual_room_messages_and_staging_retries`).
  5. **Gerbang 5 (Linker & ukuran biner) — STATUS: LULUS SEBAGIAN (20 Des 2026):** Uji asap `vodozemac 0.12.0` + `libcrux-ml-kem 0.0.13` + `redb 5.0.1` lulus `cargo test` paralel di host Windows dan *cross-check* Android (`aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android`). **Benturan linker iOS (`staticlib` vs `sqflite_sqlcipher`) belum terbukti sampai ada build iOS nyata**, sehingga Gerbang 5 belum dinyatakan tuntas.
  6. **Gerbang 6 (Kompatibilitas Storage & Legal Hold) — STATUS: LULUS (prototipe Fase 0C, 20 Des 2026):** `rust/src/protocol_v2/media_v2.rs` mengimplementasikan `MKST` v2 streaming (chunk 64 KiB, padding blok 16 KiB pada chunk terakhir termasuk berkas 0 B, serta SHA-256 *streaming* `ciphertext_hash` *fail-closed* yang menghapus berkas output parsial bila hash/MAC/padding/batas stream gagal) dan memvalidasi kontrak `messages.media_url` (`matches_migration_128_rls`) sesuai predikat RLS Migrasi `128` (`strpos(media_url, '/chat-media/' || object_name) > 0`) untuk kompatibilitas Migrasi `123`/`124`/`128`/`152` (`gate6_mkst_v2_streaming_16kb_padding_sha256_and_media_url_rls_contract`, `proptest_mkst_v2_arbitrary_lengths_preserve_16kb_bucket_and_roundtrip`).
  7. **Gerbang 7 (Single-device & *append-only*) — STATUS: LULUS (prototipe Fase 0C, 20 Des 2026):** `rust/src/protocol_v2/contracts.rs` dan tabel `v2_self_keys` di `store.rs` mengunci jalur `v2-self` (*Pesan Tersimpan* AEAD simetris lokal terikat AAD `user_id` + `room_id`), enum `V2PayloadEnvelope`/`V2Payload` (*append-only* untuk `Text`, `Media`, `Reaction`, `Edit`, dan `LiveLocationUpdate` tanpa *in-place overwrite* melewati `VodozemacPqEngine`), serta `DeviceEpochRegistry` (penegakan *single-active-device* dengan `device_epoch` monotonik dan *auto-revoke* perangkat lama) (`gate7_self_device_aead_append_only_events_and_single_device_epoch`).
* **Fase 1 — *Thick Rust* core (`4–5 minggu`):** Integrasi `vodozemac` + `libcrux-ml-kem` di balik *trait* `ProtocolEngine`, porting *Sender Keys* Mekaar (5 state), jalur `v2-self`, `MKST` v2, DB kripto atomik + *Two-Phase Staging*, penghapusan derivasi ganda `DatabaseKeyService`, konsolidasi ke `shredder.rs`, `proptest` + *fuzz*.
* **Fase 2 — Server Supabase (`2 minggu` + *probe live*):** Tabel *prekey bundle* (50–100 PQ OPK), RPC ambil/isi ulang dengan RLS + *rate limit* per `(caller_id, target_id)`, penegakan `device_epoch` (single-device), `group_epoch`, perluasan trigger enkripsi v2 ke 1:1 & grup, filter event kontrol di `get_user_inbox` & push webhook.
* **Fase 3 — *Thin Dart* klien 1:1 (`2–3 minggu`):** Integrasi FFI, *Single Decryption Coordinator* serial per `peer_user_id` (1:1) / `group_id` (grup), gerbang `SessionVisibilityGate` sebelum dekripsi di `MessageNotificationListener`, audit `encVersion == 1`, negosiasi/migrasi room, UI chip/banner/*safety number*, `reply_to_id` lokal terindeks.
* **Fase 4 — Grup, Brankas & Media (`2–3 minggu`):** SKDM lewat sesi v2, rotasi keanggotaan + `group_epoch`, reaksi/edit/live-location *append-only*, auto-rekey brankas 19 MiB → 64 MiB + penyatuan direktori brankas, bekukan v0.
* **Fase 5 — Koeksistensi, uji dua ponsel nyata, benchmark perangkat kelas bawah, tinjauan eksternal, rilis bertahap (`3–4 minggu`).**
* **Total:** ±3,5–4,5 bulan kalender paruh-waktu (atau sekitar 6–8 minggu bila fokus penuh).

## 16. Risiko & *blind spot*

* **Split-brain 2-DB (Rust crypto store vs `mekaar_local_messages.db` Dart):** Tanpa *Two-Phase Staging*, crash tepat sesudah commit ratchet Rust mengakibatkan pesan hilang selamanya.
* **Dekripsi paralel / multijalur & kebocoran ratchet mode Guest:** Wajib ditutup oleh *Single Decryption Coordinator* serial per room dan gerbang `SessionVisibilityGate` di pintu masuk `handleInsert`.
* **Regresi Storage & Legal Hold:** Menghapus `messages.media_url` akan mematahkan Migrasi `123`, `124`, `128`, dan `152` secara diam-diam.
* **Konflik linker `Double SQLCipher` di iOS:** Risiko nyata pada `staticlib` Rust + `sqflite_sqlcipher`; dimitigasi dengan memprioritaskan `redb` pure Rust + AEAD per-entry.
* **Split-brain v1 yang sudah aktif (`e2ee_key_backup`):** Menulis backup PIN 6-digit saat `ensureIdentity()` sudah *device-only* memberi risiko *brute-force* tanpa manfaat pemulihan.
* **Multi-device tak tertegakkan (`user_devices`):** Tanpa `device_epoch` + *auto-revoke* di server, login perangkat kedua akan merusak sesi Olm.
* **In-place overwrite `editMessage` / live location:** Tanpa event *append-only*, akan memicu penumpukan *skipped keys* yatim.
* **Batas *deniability* DB UI vs DB kripto:** Selama `mekaar_local_messages.db` + FTS5 + cache media + antrean buram memakai satu kunci Keystore tunggal, mode Guest hanya memberikan *casual/UI deniability*.
* **Desinkronisasi *PQ epoch* atau sesi Olm:** Ditekan lewat transaksi atomik dan *acknowledged PQ epoch*, tetapi tetap butuh mekanisme *re-handshake* terotentikasi yang tak bisa dipalsukan operator untuk *downgrade*.
* **Utang HNDL backup lama:** Menghapus backup v1 di server tidak menarik kembali salinan yang mungkin sudah dipanen sebelumnya; komunikasi jujur ke pengguna lebih penting daripada janji bersih.

## 17. Keputusan Terkunci (`D-1` sampai `D-16`, 20 Des 2026)

Seluruh keputusan berikut telah **dikunci** untuk menjalankan Fase 0 di branch `feat/protocol-v2-phase0` (berbasis `development` HEAD `c65d31b`). Perubahan apa pun wajib melalui revisi dokumen.

* **D-1 = A (TERKUNCI):** Double Ratchet penuh di Rust via `vodozemac`.
* **D-2 = A (TERKUNCI):** *Hybrid outer layer* `libcrux-ml-kem` (satu kunci AEAD tetap per `pq_epoch` + jendela `(epoch, epoch-1)`) pada *handshake* + rotasi *acknowledged PQ epoch* berkala di atas Olm.
* **D-3 = A (TERKUNCI):** Parameter `ML-KEM-768`.
* **D-4 = A (TERKUNCI):** Tunda `ML-DSA`, siapkan slot format + *cross-binding* `IK_Ed25519`.
* **D-5 = A1 (TERKUNCI, faktual di `v2.16.0`):** *Device-only identity* tanpa backup *private key* di server (diwujudkan via `e26363a` + Migrasi `165_retire_e2ee_key_backup.sql`).
* **D-6 = A (TERKUNCI):** Grup v0 dibekukan hanya-baca sesudah semua anggota aktif berada di v2.
* **D-7 = A (TERKUNCI):** Reaksi terenkripsi (tutup KG-08) & event *append-only* untuk edit/live-location di v2.
* **D-8 = A (TERKUNCI):** Tidak pernah *downgrade* diam-diam ke klien v1; pengirim diberi pilihan jujur berlabel atau batal.
* **D-9 = A (TERKUNCI):** Tetap satu perangkat aktif per akun di v2 (ditegakkan via `device_epoch` + *auto-revoke* di `user_devices`).
* **D-10 = B + Quick Win (TERKUNCI):** Kunci media panggilan tetap terpisah di v2 (pengikatan ke ratchet ditunda ke v2.1), **namun** tanda tangani SDP DTLS fingerprint dengan `IK_Ed25519` sejak v2.
* **D-11 = `libcrux-ml-kem` (TERKUNCI mika 17 Des 2026):** `libcrux-ml-kem 0.0.13` (Apache-2.0, fitur `mlkem768` + `std`) di belakang *trait* internal.
* **D-12 = A (TERKUNCI):** Gerbang stabil selesai (`v2.16.0`); eksekusi dimulai dari **Fase 0 (7 Gerbang)**, belum masuk Fase 1 sebelum 7 Gerbang lulus.
* **D-13 = A (TERKUNCI):** *Thick Rust* (`redb 5.0.1` pure Rust + AEAD per-entry + *Two-Phase Staging* + penghapusan derivasi ganda `DatabaseKeyService`).
* **D-14 = `vodozemac` + `libcrux-ml-kem` (TERKUNCI mika 17 Des 2026):** `vodozemac 0.12.0` (Apache-2.0, tanpa `libolm-compat`/`low-level-api`) + lapisan *hybrid* `libcrux-ml-kem` di belakang *trait* `ProtocolEngine`.
* **D-15 = A (TERKUNCI 20 Des 2026):** Target *deniability* mode Guest jujur sebagai ***casual/UI deniability*** (konsisten prinsip privasi bukan keamanan semu; tetap wajib blokir dekripsi Vault saat Guest aktif, hapus derivasi kunci ganda, & satukan folder brankas; *tidak* mengklaim *forensic disk deniability* selama `mekaar_local_messages.db` + FTS5 + cache media + antrean buram memakai satu kunci Keystore tunggal).
* **D-16 = B (TERKUNCI 20 Des 2026):** Sesi Olm+PQ per pasangan `user_id` dengan `room_id` hanya di AAD amplop — dual-room (`normal` vs `guardian`) tidak menggandakan *handshake* dan klaim *prekey* (syarat wajib di Fase 0 Gerbang 3: lock serial dekripsi per `peer_user_id`, anti *cross-room replay* via AAD, dan *burn_on_exit*/*scheduled_wipe* satu room tidak mereset sesi pasangan).

## Sumber

* Kode sumber repositori `tholeteplok/Mekaar_chat` (HEAD `7a1e516`):
  * Kripto & penyimpanan Dart: `lib/data/services/e2ee_service.dart`, `lib/data/services/group_e2ee_service.dart`, `lib/data/services/group_sender_key_store.dart`, `lib/data/services/group_key_distribution_service.dart`, `lib/data/services/e2ee_key_trust_service.dart`, `lib/data/services/local_message_database.dart`, `lib/data/services/local_vault_database.dart`, `lib/data/services/database_key_service.dart`, `lib/data/services/opaque_notification_queue_service.dart`, `lib/data/services/media_upload_service.dart`, `lib/data/services/webrtc_signaling_service.dart`, `lib/core/utils/call_e2ee_helper.dart`, `lib/core/storage/mekaar_secure_storage.dart`, `lib/core/services/session_visibility_gate.dart`.
  * Orkestrasi & fitur: `lib/data/repositories/chat_repository.dart`, `lib/data/repositories/device_repository.dart`, `lib/data/repositories/private_contact_repository.dart`, `lib/features/chat/providers/message_notification_listener.dart`, `lib/features/auth/providers/auth_provider.dart`, `lib/features/auth/services/session_reset_service.dart`.
  * Rust & build: `rust/Cargo.toml`, `rust/src/api/mod.rs`, `rust/src/api/memory_guard.rs`, `rust/src/api/stream_cipher.rs`, `rust/src/api/shredder.rs`, `rust/src/api/safety_signature.rs`, `pubspec.yaml`, `LICENSE`.
  * Migrasi Supabase: `23_e2ee_schema.sql`, `117_add_group_e2ee_and_identity_signatures.sql`, `119_harden_group_e2ee_and_inbox_control_filter.sql`, `123_strict_media_retention_and_batch_guard.sql`, `124_immediate_media_purge_and_deleted_message_scrub.sql`, `128_private_chat_media_bucket.sql`, `140_p0_security_delta_and_group_revocation.sql`, `141_enforce_group_v1_encryption.sql`, `152_harden_legal_hold_locks_reactions_and_media_paths.sql`, `161_retire_user_contacts_is_vaulted.sql`, `162_session_reset_room_marker_rpc.sql`.
* FIPS 203/204 ukuran parameter (ML-KEM-768 1.184/1.088 B; ML-DSA-65 1.952/3.309 B).
* Audit `vodozemac` (Matrix): Least Authority Final Audit Report (Mar 2022) & dokumentasi `vodozemac` `v0.12.0` (Des 2026).
* Verifikasi formal `libcrux-ml-kem`: Cryspen/pereq `hax`/F\* verification (2024), pemakaian produksi pada Signal SPQR (Okt 2025 / ACM CCS 2026), dan pembuktian FIPS 203 dengan Aristotle (Des 2026).

## Catatan pembaruan rev4 (20 Des 2026)

- Basis kode diperbarui dari `579c4b1` ke `development` HEAD `7a1e516` (pasca-persiapan v2.15.0).
- **Koreksi 5 fakta Bagian 1A:** (1) *split-brain* `e2ee_key_backup` aktif di v1, (2) `getDecoyRooms()` adalah *dead code* & Guest menyaring stream live Supabase, (3) `DatabaseKeyService.shredFile()` Dart masih dipakai di jalur legacy/rekey, (4) state grup sebenarnya 5 tabel (`+group_membership_tracker`, `+group_skdm_distributed`), (5) `OpaqueNotificationQueueService` sudah ada tetapi belum memblokir dekripsi Guest di `MessageNotificationListener`.
- **Penutupan 7 blind spot arsitektur:** kompatibilitas `messages.media_url` (Migrasi `123`/`124`/`128`/`152`) + `MKST` v2, *Single Decryption Coordinator* + *Two-Phase Staging* anti-message-loss, evaluasi `redb` pure Rust vs *double SQLCipher* iOS, penegakan *single-active-device* (`device_epoch`), jalur `v2-self` & event *append-only* edit/live-location, desain 1 kunci AEAD tetap per `pq_epoch` + ruang lingkup dual-room `room_id`, serta audit `encVersion == 1` & perluasan trigger enkripsi ke 1:1.
- Gerbang kelulusan prototipe Fase 0 diperluas dari 3 menjadi **7 Gerbang**.
- D-11 dan D-14 tetap terkunci oleh mika (17 Des 2026). **Pembaruan 20 Des 2026:** **D-15 terkunci = A** (*deniability* jujur *casual/UI*, konsisten dengan prinsip privasi bukan keamanan semu); **D-16 condong B** (sesi Olm+PQ per pasangan pengguna dengan `room_id` hanya di AAD amplop agar dual-room tidak menggandakan *handshake* dan klaim *prekey*, dikonfirmasi di Fase 0 Gerbang 3). D-1..D-10, D-12, dan D-13 masih rekomendasi/terbuka dan belum terkunci.

## Catatan pembaruan rev5 (20 Des 2026)

- Basis kode diperbarui dari `7a1e516` ke `development` HEAD **`c65d31b`** (rilis `v2.16.0` hijau di CI dan terpasang di perangkat uji).
- Seluruh 4 perbaikan pra-v2 tercatat selesai: pensiun `e2ee_key_backup` + `needsRestore` + `chat_e2ee_restore_sheet` (`e26363a`) + Migrasi `165_retire_e2ee_key_backup.sql`, gerbang Guest pra-dekripsi (`32fb003`), cek `encVersion >= 1` (`32fb003`), dan konsolidasi `DatabaseKeyService.shredFile()` ke `AegisShredderService` (`32fb003`).
- Seluruh keputusan **`D-1..D-16` dikunci** di branch `feat/protocol-v2-phase0`.
- Infrastruktur Rust Fase 0A ditambahkan: `rust/Cargo.lock` di-pin (dicabut dari `rust/.gitignore`), race `TEST_REGISTRY_LOCK` pada `cargo test` paralel diperbaiki (`memory_guard.rs` & `stream_cipher.rs`), langkah `cargo test --manifest-path rust/Cargo.toml` ditambahkan ke `.github/workflows/release.yml`, dan uji asap `vodozemac 0.12.0` + `libcrux-ml-kem 0.0.13` + `redb 5.0.1` ditambahkan di `rust/src/protocol_v2/mod.rs`.
- **Status jujur Gerbang 5:** **LULUS SEBAGIAN** (host Windows + cross-check Android `aarch64`/`armv7`/`x86_64`). Benturan linker iOS (`staticlib` vs `sqflite_sqlcipher`) belum terbukti sampai ada build iOS nyata.
- **Pembaruan Fase 0B (20 Des 2026):** Prototipe pure Rust `pq_layer.rs`, `store.rs`, dan `engine.rs` ditambahkan (belum diekspos ke Dart/FRB). **Gerbang 1–4 LULUS** dengan `cargo test` paralel (**23/23**, termasuk 2 `proptest`). Temuan nyata `proptest`: dalam Olm, pengirim terus mengirim `OlmMessage::PreKey` sampai menerima balasan pertama sehingga penerima wajib mencoba `active_session.decrypt()` terlebih dulu sebelum jatuh ke jalur *glare* `create_inbound_session()`.
- **Pembaruan Fase 0C (20 Des 2026):** Prototipe pure Rust `media_v2.rs`, `contracts.rs`, dan tabel `v2_self_keys` di `store.rs` ditambahkan (tanpa dependensi baru dan belum diekspos ke Dart/FRB). **Gerbang 6 & Gerbang 7 LULUS** dengan `cargo test` paralel (**26/26**, 0 warning, termasuk `proptest` `MKST` v2). Ringkasan status akhir Fase 0: **Gerbang 1–4, 6, 7 = LULUS**; **Gerbang 5 = LULUS SEBAGIAN** (host Windows + cross-check Android bersih; build linker iOS nyata masih tertunda).
- **Pembaruan Fase 1 (20 Des 2026, branch `feat/protocol-v2-phase1`):** Seluruh sub-tahap *Thick Rust* core selesai dengan 1 commit per sub-tahap:
  - **1A (`6d11629`):** Porting *Sender Keys* grup 5-state atomik di `redb` (`group_sender_keys.rs` + 5 tabel AEAD di `store.rs` + *Two-Phase Staging* grup + `proptest`).
  - **1B (`90d5a76`):** Quick Win **D-10** tanda tangan SDP DTLS `IK_Ed25519`, *Safety Number* simetris 60 digit, `refill_prekeys` (pool 50–100 kunci), `list_staged_message_ids`, konsistensi deterministik FIPS 203 ML-KEM-768 + *implicit rejection*, dan `proptest` *fuzz-style* parser amplop.
  - **1C (`fd34041`):** Permukaan FFI tipis `rust/src/api/protocol_v2_api.rs` (registry `Mutex` terisolasi di Rust tanpa membocorkan raw secret ke Dart GC) + regenerasi binding `flutter_rust_bridge`.
  - **1D (`186fd6b`):** Eliminasi derivasi ganda Argon2id Dart di `DatabaseKeyService` dengan memindahkan derivasi transisi 19 MiB ke `rust/src/api/memory_guard.rs` (`derive_legacy_vault_key_hex_19m`), menjaga kompatibilitas penuh brankas SQLCipher lama hingga auto-rekey Fase 4.
- **Pembaruan Fase 2 (21 Des 2026, branch `feat/protocol-v2-phase2`):** Migrasi backend Supabase `166`–`169` & filter push webhook ditambahkan (1 commit per sub-tahap, belum dijalankan ke server live):
  - **2A (`1e0675b`):** Migrasi `166` — `v2_identity_bundles`, `v2_one_time_prekeys` (`FOR UPDATE SKIP LOCKED`, maks 100/jenis), `v2_prekey_claim_rate_limits` (maks **10 klaim / 10 menit** per `(caller_id, target_id)`), dan RPC `publish_v2_prekey_bundle`, `claim_v2_prekey_bundle`, `get_my_v2_prekey_counts`.
  - **2B (`e4a4377`):** Migrasi `167` — `device_epoch` / `is_active` / `revoked_at` di `user_devices`, `active_device_id` / `active_device_epoch` di `profiles`, `assert_active_v2_device`, `register_device_v2`, wrapper `register_device` (kompatibel v2.16.0), dan pengikatan ke `publish_v2_prekey_bundle`.
  - **2C (`d7d7658`):** Migrasi `168` — `group_epoch`, `messages.encryption_version`, `messages.is_control_event`, trigger anti-plaintext & anti-downgrade `enforce_room_encryption_v2`, serta RPC `upgrade_room_encryption_v2` & `bump_group_epoch`.
  - **2D (`0898c0f`):** Migrasi `169` (`get_user_inbox` filter `is_control_event` + `groupEpoch`), pembaruan `send-push-notification/index.ts` (skip `is_control_event` & `.eq("is_active", true)`), dan uji kontrak statis `test/protocol_v2_phase2_migrations_test.dart`.
- **Pembaruan Fase 3 (21 Des 2026, branch `feat/protocol-v2-phase3`):** Integrasi *Thin Dart* 1:1 di balik *feature flag* `ENABLE_PROTOCOL_V2` (default `false`):
  - **3A (`d113b93`):** `ProtocolV2Service` (pembungkus tipis FFI + refill prekey otomatis `< 20`), `ProtocolV2DecryptionCoordinator` (serial per `peer:<peer_user_id>` / `group:<group_id>` + *Two-Phase Staging*), dan dukungan `register_device_v2` (`device_epoch`) di `DeviceRepository`.
  - **3B (`9dbf780`):** `Message.encryptionVersion` & `isControlEvent`, migrasi `LocalMessageDatabase` v10 (indeks `idx_local_messages_reply_to_id`), filter `is_control_event` di `MessageNotificationListener`, dan guard anti-downgrade `ProtocolV2DowngradeBlockedException` di `ChatRepository`.
  - **3C (`13cceb1`):** Status `E2eeRoomStatus.v2Ready` & `v2DowngradeBlocked` (D-8 A) di `e2ee_room_status_provider.dart` + dukungan komposer di `chat_bottom_area.dart` & chip di `e2ee_security_chip.dart`.
  - **3D (`3a69602`):** Komponen UI terpusat `SafetyNumberSheet` (60 digit + dialog pilihan jujur D-8 A), widget test UI, dan verifikasi `design_system_guardrail_test.dart`.
- **Pembaruan Fase 4 (21 Des 2026, branch `feat/protocol-v2-phase4`):**
  - **4A (`5d21fa4`):** `ProtocolV2GroupService` (distribusi SKDM terenkripsi di atas sesi 1:1 v2, rotasi + `bump_group_epoch` saat *membership shrink*, *Two-Phase Staging* grup, dan pembekuan grup v0 **D-6 A**).
  - **4B (`c1ac040`):** `V2AppendOnlyEnvelope` (paritas 5 varian `V2Payload` Rust) + *reducer* lokal idempoten untuk `edit`, `reaction`, dan `live_location_update` (**D-7 A**).
  - **4C (`78e86c3`):** Media streaming `MKST` v2 (`uploadEncryptedChatMediaMkstV2` & `decryptDownloadedMediaMkstV2`) di `MediaUploadService` dengan path anonim `blobs/<uuid>.bin` dan pemusnahan berkas temp.
  - **4D (`c94cac5`):** `derive_vault_key_hex_64m` di Rust (`memory_guard.rs`) + regen FRB, *auto-rekey* brankas `19 MiB → 64 MiB` (`upgradeVaultKdf19mTo64mIfNeeded`) berpenanda migrasi per `(space, userId)`, dan penyatuan direktori brankas legacy (`unifyLegacyVaultDirectories`).
- **Pembaruan Fase 5A–5C (21 Des 2026, branch `feat/protocol-v2-phase5`, berhenti sebelum 5D rilis):**
  - **5A (`6d987ac`):** Pengkabelan `bootstrapSession` (no-op saat flag `false`, init + refill prekey + drain staging saat `true`), Quick Win **D-10** `signCallSdp` / `verifyCallSdp` (`IK_Ed25519`), dan suite `test/protocol_v2_phase5_coexistence_test.dart`.
  - **5B:** Microbenchmark Rust `--release` (`phase5b_benchmark_pqc_ratchet_mkst_v2_and_argon2`: ML-KEM-768 `37.1/37.1/34.6 µs`, Olm+PQ RT `4.66 ms`, `MKST` v2 1 MiB `16.35/16.79 ms`, Argon2id `19 MiB = 33.81 ms`, `64 MiB = 173.72 ms`), `cargo test` **36/36 passed** (`1 ignored`), suite Flutter Protokol v2 + guardrail **36/36 passed**, dan build rilis Android `--split-per-abi --dart-define=ENABLE_PROTOCOL_V2=true` lulus penuh (`armeabi-v7a = 56.90 MB`, `arm64-v8a = 67.51 MB`, `x86_64 = 75.61 MB`).
  - **5C:** Checklist uji lapangan 2 ponsel Android nyata di `docs/PROTOCOL_V2_PHASE5_FIELD_TEST_CHECKLIST.md`. **Fase 5D (merge/rilis)** ditahan sampai uji lapangan lulus.

## Catatan pembaruan rev6 (22 Des 2026)

- **Gelombang 1 (`04d083c` & `5b25648`) + Addendum Gelombang 1 (`1B + 2A + 3A`)** menutup temuan audit eksternal Protokol v2:
  - **F-1 & F-2:** Tanda tangan `SignedPrekeyBundle` dipisah dari tanda tangan per-OTK (`OTK_DOMAIN`); `key_id` nyata dari `vodozemac`; `mark_prekeys_published` dipanggil hanya sesudah RPC publish sukses.
  - **F-3 & Blind Spot #1–#3:** `device_epoch` dinamis dari server (`register_device_v2`); anti-rollback pasangan leksikografis `(device_epoch, bundle_serial)`; klaim & cleanup OTK terikat `device_id`; kolom `user_devices.protocol_v2_active` menangkal *downgrade* APK v2→v1.
  - **F-4 & F-13:** RLS `v2_identity_bundles` dan `claim_v2_prekey_bundle` dibatasi `can_access_v2_peer_bundle` (diri sendiri, `user_contacts` non-blokir, sesama `room_participants` aktif, atau `chat_requests` `pending`/`accepted`; blokir dua arah `user_blocks` selalu menolak); gerbang server `upgrade_room_encryption_v2` mewajibkan seluruh peserta aktif punya bundle cocok dengan `active_device_id`, `active_device_epoch`, `is_active = TRUE`, dan `protocol_v2_active = TRUE`.
  - **F-5A & F-9A (koreksi klaim jujur):** ML-KEM-768 statis di epoch 1 (HNDL aktif sejak pesan pertama; FS PQ mulai epoch ≥ 2); master key `redb` disimpan via `flutter_secure_storage`, dikirim lewat `AegisMemoryGuardService`, dan buffer `Uint8List` Dart di-zeroize sesudah FFI (*at-rest*, bukan kompromi RAM proses Dart).
  - **F-8 (`1B`):** Pembekuan pengiriman penuh khusus kontak `verified` yang berubah kuncinya (`PEER_IDENTITY_CHANGED` di Rust + `ProtocolV2IdentityFreezeException` + `E2eeRoomStatus.v2IdentityFrozen` mengunci komposer sampai ditinjau & disetujui). Kontak TOFU `unverified` tetap menampilkan banner peringatan non-blocking.
  - **Last-resort Olm fallback key (`2A`):** Memanfaatkan `vodozemac::olm::Account::generate_fallback_key()` bertanda tangan `IK_Ed25519` + kolom fallback di `v2_identity_bundles` + flag `used_fallback` dari `claim_v2_prekey_bundle` + chip jujur `Terenkripsi PQC + Ratchet (v2 • Kunci Cadangan)` (`E2eeRoomStatus.v2ReadyFallback`).
  - **UI kegagalan bootstrap:** `bootstrapStateNotifier` (`idle`/`running`/`ready`/`failed`) + `retryBootstrap()` terhubung ke `MekaarBanner` di `ChatListScreen` dan `E2eeRoomStatus.v2BootstrapFailed` di `E2eeSecurityChip`.
  - **Uji 120 claim & interleaving + Probe SQL:** `test_120_claims_exhaust_pool_refill_and_fallback_last_resort`, `test_interleaving_glare_refill_epoch_change_and_identity_freeze`, serta skenario `08_120_claims_pool_exhaustion_and_fallback` di `supabase/probes/probe_protocol_v2_wave1.sql`.
  - **Koreksi final Gelombang 1 (`1A + 2A + 3A`):** relokasi migrasi `166..169` → **`172..175`** (sesudah `170`–`171` live) + panduan Supabase CLI (`migration list` → `repair` per versi → `db push`), isolasi `KeyTrustNamespace.v1`/`v2` di `E2eeKeyTrustService`/`ChatScreen`/`ContactSettingsScreen`, pemisahan `FALLBACK_OTK_DOMAIN` + rotasi fallback otomatis pasca-terpakai (via FFI & `ProtocolV2DecryptionCoordinator`), `v2_reset_peer_session` untuk pemulihan pesan masuk identitas baru, serta probe SQL skenario `09` (rate limit fallback), `10` (race upgrade vs downgrade/epoch switch), dan `11` (sisa OTK=1 → fallback tanpa duplikasi).
