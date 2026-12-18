<div align="center">

# MEKAAR 2.0

**Aplikasi Perpesanan Pribadi & Keselamatan Personal — Dapat Dikelola Sendiri (*Self-Hosted*)**  
*Private Messaging & Personal Safety App — Self-Hostable Template*

Template aplikasi perpesanan berbasis Flutter, Rust, dan Supabase yang dapat Anda pasang dan kelola sendiri untuk keluarga, pasangan, atau lingkaran dekat.  
*A Flutter, Rust, and Supabase messaging template that you can deploy and manage yourself for family, partners, or close circles.*

<p align="center">
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-3.x%20(Dart%203.11%2B)-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter 3.x" /></a>
  <a href="https://www.rust-lang.org"><img src="https://img.shields.io/badge/Rust-Native%20Security%20Core-DEA584?style=flat-square&logo=rust&logoColor=white" alt="Rust Native Security Core" /></a>
  <a href="https://supabase.com"><img src="https://img.shields.io/badge/Supabase-Backend-3ECF8E?style=flat-square&logo=supabase&logoColor=white" alt="Supabase" /></a>
  <a href="https://webrtc.org"><img src="https://img.shields.io/badge/WebRTC-DTLS--SRTP%20%2B%20SAS-333333?style=flat-square&logo=webrtc&logoColor=white" alt="WebRTC DTLS-SRTP + SAS" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg?style=flat-square" alt="License MIT" /></a>
</p>

**[🇮🇩 Bahasa Indonesia](#bahasa-indonesia)** • **[🇬🇧 English](#english)**

</div>

## Bahasa Indonesia

[Tampilan & Desain](#tampilan--desain) • [Fitur](#fitur) • [Keamanan & Batasan](#keamanan-kriptografi--batasan) • [Tech Stack](#arsitektur--tech-stack) • [Struktur Folder](#struktur-folder) • [Cara Pasang](#cara-pasang-sendiri) • [Kontak & Lisensi](#kontak-dukungan--lisensi)

### Tampilan & Desain

<div align="center">
  <img src="docs/screenshots/mockup_banner.png" alt="Mekaar App Mockup" width="100%" />
</div>

| Daftar Obrolan | Ruang Chat & Tema | Kabar Perjalanan (Guardian) | Pengaturan & Privasi |
| :---: | :---: | :---: | :---: |
| <img src="docs/screenshots/01_chat_list_mockup.png" alt="Daftar Obrolan" width="100%" /> | <img src="docs/screenshots/02_chat_room_mockup.png" alt="Ruang Chat & Tema" width="100%" /> | <img src="docs/screenshots/03_guardian_mockup.png" alt="Kabar Perjalanan" width="100%" /> | <img src="docs/screenshots/04_settings_mockup.png" alt="Pengaturan & Privasi" width="100%" /> |

* **Mode Tampilan:** Mendukung mode **Otomatis** (mengikuti jam perangkat), **Terang (*Light*)**, dan **Gelap (*Dark*)**.
* **Tema Ruang Chat Kustom:** Pilihan warna gelembung, gradien, dan bentuk sudut yang dapat disesuaikan per ruang obrolan.
* **Tata Letak Bersih:** Menggunakan tipografi **Plus Jakarta Sans** dan **Baloo 2** tanpa iklan maupun pelacak analitik pihak ketiga.

### Fitur

#### Istilah Kunci
* **Guardian:** Kontak tepercaya pilihan pengguna yang menerima kabar perjalanan (*Quick Trip*) atau sinyal darurat (*SOS*).
* **Vault:** Ruang penyimpanan lokal terenkripsi (`SQLCipher`) di perangkat untuk menyimpan berkas dan catatan pribadi secara terpisah.
* **Dua PIN (Master/Guest):** PIN utama membuka semua kontak termasuk *Vault*, sedangkan PIN kedua membuka permukaan dan menu yang sama tanpa kontak *Vault*.

#### Obrolan & Media
* **Pesan Harian Lengkap:** Mendukung teks, foto, video, dokumen, lokasi, dan pesan suara (*voice note*) dengan pengatur kecepatan putar (`1x`, `1.5x`, `2x`).
* **Interaksi Cepat:** Geser untuk membalas (*swipe-to-reply*), reaksi emoji pada pesan, pencarian pesan, draf lokal otomatis, dan arsip obrolan.
* **Media Sekali Lihat (*View-Once*):** Foto, video, atau pesan suara yang dirancang untuk dihapus setelah dibuka satu kali oleh penerima.
* **Pesan Menghilang & *Burn on Exit*:** Timer penghapusan pesan otomatis (menit, jam, atau hari) serta opsi membersihkan riwayat saat meninggalkan ruangan ini.

#### Panggilan Suara & Video
* **Panggilan WebRTC:** Panggilan suara dan video dua arah menggunakan WebRTC (langsung *peer-to-peer* jika jaringan mendukung, atau melalui server relay **TURN** bila diperlukan).
* **Kode Verifikasi Panggilan (SAS):** Menampilkan 4 emoji yang diturunkan dari fingerprint sertifikat DTLS kedua pihak untuk dicocokkan secara lisan guna membantu mendeteksi penyadapan *Man-in-the-Middle* (MITM).

#### Privasi, Guardian & Darurat (SOS)
* **Kunci Dua PIN:** Penguncian aplikasi dengan PIN 6 digit (Master/Guest, dibuat saat registrasi, kunci otomatis wajib maks. 15 menit), kontak *Vault* hanya tampil di sesi Master, serta ruang *Vault* lokal terenkripsi.
* **Batasi Tangkapan Layar:** Memanfaatkan `FLAG_SECURE` di Android untuk memblokir tangkapan layar sistem dan menyamarkan pratinjau di *App Switcher*.
* **Berbagi Rute (*Quick Trip*) & Teman di Sekitar (*Nearby Friends*):** Berbagi rute perjalanan dan perkiraan waktu tiba (*ETA*) secara sadar kepada *Guardian*, serta fitur opsional berbasis izin untuk melihat kontak di sekitar.
* **Sinyal Darurat (*SOS*) & Pencari HP:** Tombol darurat dengan hitung mundur pembatalan untuk mengirim lokasi (*OpenStreetMap*) serta siaran audio/video WebRTC ke *Guardian*, ditambah nada dering keras (*device_lost*) untuk membantu mencari ponsel yang terselip.

### Keamanan, Kriptografi & Batasan

Proyek ini berstatus **sumber terbuka (*open-source*) dan belum menjalani audit kriptografi komersial pihak ketiga**. Berikut spesifikasi aktual beserta batasan teknisnya di kode saat ini:

| Komponen | Implementasi Aktual | Catatan & Batasan |
|---|---|---|
| Enkripsi Pesan 1:1 | `X25519` + `HKDF-SHA256` + `XChaCha20-Poly1305` (Dart `cryptography`) | **Kunci identitas statis tanpa *forward secrecy*:** kompromi kunci privat perangkat yang tersimpan dapat membuka riwayat pesan pada sesi tersebut. |
| Enkripsi Grup | *Sender Keys* (`XChaCha20-Poly1305` + `Ed25519`, `encryption_version = 1`) | **Grup `v0` masih *plaintext*:** ruang grup lama (`encryption_version = 0`) mengirim pesan tanpa enkripsi isi hingga ditingkatkan ke `v1`. |
| Autentisitas Kunci | Direktori kunci publik di server (`profiles.e2ee_public_key`) | **Kepercayaan pada operator:** verifikasi kunci bergantung pada server operator kecuali pengguna memverifikasi kunci secara langsung di luar aplikasi. |
| Cadangan Kunci Server | `Argon2id` (`19 MiB` / `19456 KiB`, `t=2`, `p=1`) dari PIN 6 digit | **Ketahanan setara entropi PIN:** jika database server bocor, ketahanan cadangan terhadap *brute-force offline* bergantung pada kekuatan PIN pengguna. |
| Reaksi & Metadata | RPC `toggle_reaction` & kolom routing PostgreSQL | **Tidak terenkripsi:** reaksi emoji dan metadata pengiriman (pengirim, waktu, ID ruang) terbaca oleh server untuk perutean. |
| Panggilan (WebRTC) | Transport `DTLS-SRTP` + 4-emoji SAS fingerprint | Membantu verifikasi MITM secara manual; signaling SDP dan lalu lintas relay TURN (jika terpakai) tetap melewati infrastruktur jaringan/server. |
| PIN Lokal & Lockout | `Argon2id` (`12.000 KiB` / ~11,7 MiB, `t=2`, `p=1`) + lockout | 5x salah input memicu penguncian otomatis 30 menit. |
| Proteksi Memori & Shredder | Modul native Rust (`rust/src/api/`): `Zeroizing` & shredder 2-pass | *Memory guard* melindungi kunci *Vault*, SOS, dan DB lokal (kunci pesan 1:1 dikelola runtime Dart). Pada memori *flash* (SSD/UFS/eMMC), penimpaan berkas tidak menjamin penghapusan fisik instan karena *wear-leveling*; perlindungan utama mengandalkan *crypto-erase* kunci `SQLCipher`. |
| Anti-Screenshot, Pencari HP & *Legal Hold* | `FLAG_SECURE` Android, alarm aplikasi, & status *legal hold* server | `FLAG_SECURE` tidak mencegah pemotretan layar memakai kamera lain; pencari HP hanya berbunyi saat aplikasi aktif (bukan kunci tingkat OS); dan *legal hold* dapat menahan penghapusan riwayat di server saat *Burn on Exit* atau hapus akun sesuai kebutuhan hukum. |

```mermaid
sequenceDiagram
    autonumber
    actor Alice as Pengguna (Alice)
    participant App as Klien Flutter (Dart + Rust Core)
    participant Server as Supabase / TURN Relay
    actor Bob as Lawan Bicara / Guardian (Bob)

    Note over Alice,Bob: 1. Inisialisasi Identitas & Penyimpanan Lokal
    Alice->>App: Buat X25519/Ed25519 (Dart) & lindungi kunci lokal/Vault (Rust + Secure Storage)
    App->>Server: Publikasikan Public Key ke direktori operator

    Note over Alice,Bob: 2. Pesan 1:1 (XChaCha20-Poly1305) & Grup v1 (Sender Keys)
    Alice->>App: Enkripsi isi pesan (metadata & reaksi tetap plaintext)
    App->>Server: Kirim ciphertext + metadata routing
    Server->>Bob: Teruskan pesan ke penerima
    Bob->>Bob: Dekripsi isi pesan dengan kunci lokal

    Note over Alice,Bob: 3. Panggilan WebRTC (DTLS-SRTP + SAS)
    Alice->>Server: Tukar SDP & ICE via Supabase Signaling
    Alice-->>Bob: Media terenkripsi DTLS-SRTP (P2P atau via TURN)
    Note over Alice,Bob: Kedua pihak mencocokkan 4 emoji SAS dari fingerprint DTLS
```

### Arsitektur & Tech Stack

* **Klien:** Flutter 3.x (Dart SDK `^3.11.5`) + Riverpod.
* **Modul Native Rust:** `rust/` (`flutter_rust_bridge`) untuk *memory guard*, *file shredder*, *stream cipher* media, dan *safety signature*.
* **Backend & Relai:** Supabase (PostgreSQL, Row Level Security, Realtime WebSockets, Edge Functions) — mendukung Supabase Cloud maupun *self-hosted*.
* **Penyimpanan Lokal:** `SQLCipher` (`sqflite_sqlcipher`) & `flutter_secure_storage`.
* **Panggilan & Peta:** `flutter_webrtc`, `record`, `audioplayers`, dan OpenStreetMap (`flutter_map`).

### Struktur Folder

```text
Mekaar_chat/
├── .github/               # Workflow CI & template Issue (laporan bug & usulan fitur)
├── android/               # Konfigurasi Android, FLAG_SECURE, notifikasi & layanan panggilan
├── assets/                # Font, ikon, audio dering, dan ilustrasi
├── docs/                  # Dokumentasi publik, screenshot, & katalog sistem desain
├── lib/
│   ├── core/              # Design tokens, rute, tema, & widget terpusat
│   ├── data/              # Model data, repositori Supabase, E2EE, SQLCipher, & WebRTC
│   └── features/          # Fitur auth, chat, guardian, map, settings, & sos
├── rust/                  # Modul native Rust (memory guard, shredder, stream cipher, signature)
├── supabase/
│   ├── functions/         # Supabase Edge Functions
│   └── migrations/        # Skrip migrasi skema & RLS PostgreSQL (01 s.d. 156)
├── test/                  # Pengujian otomatis (unit, widget, & guardrail arsitektur)
├── CONTRIBUTING.md        # Panduan kontribusi & standar desain sistem
└── SECURITY.md            # Kebijakan pelaporan kerentanan keamanan privat
```

### Cara Pasang Sendiri

1. **Prasyarat:** Flutter SDK (dengan dukungan Dart `^3.11.5`), Rust toolchain (`cargo` & `rustc`), serta proyek Supabase (Cloud atau *self-hosted*).
2. **Siapkan Database:** Jalankan seluruh skrip di `supabase/migrations/` secara berurutan numerik (`01` → `156`) melalui SQL Editor Supabase.
3. **Siapkan Berkas `.env`:** Buat berkas `.env` di akar proyek (jangan di-commit ke Git):
   ```env
   SUPABASE_URL=https://id-proyek-kamu.supabase.co
   SUPABASE_ANON_KEY=anon-key-supabase-kamu
   ```
4. **Uji & Jalankan:** Aplikasi membaca konfigurasi lewat `--dart-define` (lihat `lib/main.dart`), sehingga wajib dijalankan dengan `--dart-define-from-file=.env`:
   ```bash
   flutter pub get
   cd rust && cargo test && cd ..
   flutter test
   flutter run --dart-define-from-file=.env
   ```
5. **Opsional — Build APK Produksi dengan Server TURN:**
   ```bash
   flutter build apk \
     --dart-define-from-file=.env \
     --dart-define=TURN_URL=turn:turn-server-kamu.com:3478 \
     --dart-define=TURN_USERNAME=username_kamu \
     --dart-define=TURN_CREDENTIAL=password_kamu
   ```

### Kontak, Dukungan & Lisensi

* **Kontribusi & Keamanan:** Lihat **[CONTRIBUTING.md](CONTRIBUTING.md)** untuk panduan kontribusi dan **[SECURITY.md](SECURITY.md)** untuk pelaporan kerentanan secara privat.
* **Kontak Pengembangan:** [mekaar.chat@gmail.com](mailto:mekaar.chat@gmail.com)
* **Lisensi:** Didistribusikan di bawah **[MIT License](LICENSE)** (`Copyright (c) 2026 thole teplok`).
* **Dukungan Sukarela (Opsional):**
  * **Solana (SOL & SPL):** `8NygxsjfWmcDMMTVuBS2VSAq7b6MnfGTqsPutCfLobyk`
  * **EVM (ETH, Base, Arbitrum, Polygon, BNB):** `0x49a2013dcbb322079e18136e25e39ab940a74c5e`
  * **TRON (TRX & USDT-TRC20):** `TBQf6zEfjhsBbcAAyam626JED3ordfX6Y1`
  * **Bitcoin (BTC):** `bc1pywldcavnzq7ztmsqvm8unq3rkrlzafvenzhgmsvz7t32ysq0lcvqmcwfvw`

## English

[Preview & Design](#preview--design) • [Features](#features) • [Security & Limitations](#security-cryptography--limitations) • [Tech Stack](#architecture--tech-stack) • [Folder Structure](#folder-structure) • [Quick Start](#self-hosting-quick-start) • [Contact & License](#contact-support--license)

### Preview & Design

<div align="center">
  <img src="docs/screenshots/mockup_banner.png" alt="Mekaar App Mockup" width="100%" />
</div>

| Chat List | Chat Room & Themes | Trip Sharing (Guardian) | Settings & Privacy |
| :---: | :---: | :---: | :---: |
| <img src="docs/screenshots/01_chat_list_mockup.png" alt="Chat List" width="100%" /> | <img src="docs/screenshots/02_chat_room_mockup.png" alt="Chat Room & Themes" width="100%" /> | <img src="docs/screenshots/03_guardian_mockup.png" alt="Trip Sharing" width="100%" /> | <img src="docs/screenshots/04_settings_mockup.png" alt="Settings & Privacy" width="100%" /> |

* **Appearance Modes:** Supports **Auto** (time-of-day based), **Light**, and **Dark** themes.
* **Custom Room Themes:** Per-conversation bubble colors, gradients, and corner styles.
* **Clean Layout:** Built with **Plus Jakarta Sans** and **Baloo 2** typography, free of ads and third-party analytics trackers.

### Features

#### Key Terms
* **Guardian:** A user-selected trusted contact who can receive trip updates (*Quick Trip*) or emergency broadcasts (*SOS*).
* **Vault:** An encrypted local storage space (`SQLCipher`) on the device for keeping private files and notes separate.
* **Dual PIN (Master/Guest):** The primary PIN unlocks all contacts including *Vault* contacts, while the secondary PIN opens the same surface and menus without *Vault* contacts.

#### Messaging & Media
* **Daily Messaging:** Supports text, photos, videos, documents, locations, and voice notes with playback speed control (`1x`, `1.5x`, `2x`).
* **Quick Interactions:** Swipe-to-reply, emoji reactions, in-chat message search, automatic local drafts, and chat archiving.
* **View-Once Media:** Photos, videos, or voice notes designed to be removed after being opened once by the recipient.
* **Disappearing Messages & Burn on Exit:** Configurable auto-delete timers (minutes, hours, or days) and an option to clear conversation history when leaving a room.

#### Voice & Video Calls
* **WebRTC Calling:** Two-way audio and video calls powered by WebRTC (direct peer-to-peer when network topology allows, or via a **TURN** relay server when needed).
* **Call Verification Code (SAS):** Displays 4 emojis derived from both peers' DTLS certificate fingerprints so participants can verbally compare them to help detect Man-in-the-Middle (MITM) interception.

#### Privacy, Guardian & Emergency (SOS)
* **Dual PIN Lock:** 6-digit PIN app lock (Master/Guest, configured during registration, mandatory auto-lock max 15 minutes), *Vault* contacts visible only in Master sessions, and encrypted local *Vault* spaces.
* **Screen Capture Restriction:** Uses Android `FLAG_SECURE` to block system screenshots and mask previews in the App Switcher.
* **Quick Trip & Nearby Friends:** Consent-based trip route and ETA sharing with *Guardians*, plus an optional permission-based nearby contacts view.
* **SOS Signal & Lost Device Alert:** Emergency trigger with a cancellation countdown that shares location (`OpenStreetMap`) and starts WebRTC audio/video broadcast to *Guardians*, plus a loud in-app alert tone (`device_lost`) to help locate a misplaced phone.

### Security, Cryptography & Limitations

This project is **open-source and has not undergone a commercial third-party cryptographic audit**. Below are the verified specifications and current technical limitations:

| Component | Actual Implementation | Notes & Limitations |
|---|---|---|
| 1:1 Message Encryption | `X25519` + `HKDF-SHA256` + `XChaCha20-Poly1305` (Dart `cryptography`) | **Static identity keys without forward secrecy:** compromising a stored device private key can decrypt past messages stored on that session. |
| Group Encryption | Sender Keys (`XChaCha20-Poly1305` + `Ed25519`, `encryption_version = 1`) | **v0 groups remain plaintext:** legacy group rooms (`encryption_version = 0`) send plaintext payloads until upgraded to `v1`. |
| Key Authenticity | Operator-hosted public key directory (`profiles.e2ee_public_key`) | **Relies on the operator:** key distribution follows a trust-on-first-use directory model unless verified out-of-band between users. |
| Server Key Backup | `Argon2id` (`19 MiB` / `19456 KiB`, `t=2`, `p=1`) derived from 6-digit PIN | **Bounded by PIN entropy:** if the server database leaks, offline brute-force resistance equals the entropy of the user's PIN. |
| Reactions & Metadata | `toggle_reaction` RPC & PostgreSQL routing columns | **Not encrypted:** emoji reactions and delivery metadata (sender, timestamp, room ID) remain readable by the server for routing. |
| Calls (WebRTC) | Standard `DTLS-SRTP` transport + 4-emoji DTLS SAS verification | Helps users manually check for MITM; SDP signaling and TURN relay traffic (when used) still traverse server/network infrastructure. |
| Local PIN & Lockout | `Argon2id` (`12,000 KiB` / ~11.7 MiB, `t=2`, `p=1`) + lockout | 5 failed attempts trigger an automatic 30-minute lockout. |
| Memory Guard & Shredder | Rust native module (`rust/src/api/`): `Zeroizing` & 2-pass shredder | Memory guard isolates *Vault*, SOS, and local DB keys (1:1 message keys live in the Dart runtime). On flash storage (SSD/UFS/eMMC), wear-leveling prevents instant physical erasure guarantees, so primary protection relies on `SQLCipher` key crypto-erase. |
| Anti-Screenshot, Lost Device & Legal Hold | Android `FLAG_SECURE`, in-app alarm, & server legal hold | `FLAG_SECURE` cannot stop someone from photographing the screen with another camera; lost-device alerts only ring while the app is active (not an OS device-admin lock); and server-side *legal hold* can preserve history during *Burn on Exit* or account deletion when legally required. |

```mermaid
sequenceDiagram
    autonumber
    actor Alice as User (Alice)
    participant App as Flutter Client (Dart + Rust Core)
    participant Server as Supabase / TURN Relay
    actor Bob as Peer / Guardian (Bob)

    Note over Alice,Bob: 1. Identity Initialization & Local Storage
    Alice->>App: Generate X25519/Ed25519 (Dart) & guard local/Vault keys (Rust + Secure Storage)
    App->>Server: Publish Public Key to operator directory

    Note over Alice,Bob: 2. 1:1 Messages (XChaCha20-Poly1305) & Group v1 (Sender Keys)
    Alice->>App: Encrypt message payload (metadata & reactions stay plaintext)
    App->>Server: Send ciphertext + routing metadata
    Server->>Bob: Relay payload to recipient
    Bob->>Bob: Decrypt payload with local keys

    Note over Alice,Bob: 3. WebRTC Calls (DTLS-SRTP + SAS)
    Alice->>Server: Exchange SDP & ICE via Supabase Signaling
    Alice-->>Bob: DTLS-SRTP encrypted media (P2P or via TURN)
    Note over Alice,Bob: Both peers compare 4 DTLS fingerprint SAS emojis
```

### Architecture & Tech Stack

* **Client:** Flutter 3.x (Dart SDK `^3.11.5`) + Riverpod.
* **Rust Native Module:** `rust/` (`flutter_rust_bridge`) for memory guard, file shredder, media stream cipher, and safety signatures.
* **Backend & Relay:** Supabase (PostgreSQL, Row Level Security, Realtime WebSockets, Edge Functions) — supports Supabase Cloud or self-hosted instances.
* **Local Storage:** `SQLCipher` (`sqflite_sqlcipher`) & `flutter_secure_storage`.
* **Calls & Maps:** `flutter_webrtc`, `record`, `audioplayers`, and OpenStreetMap (`flutter_map`).

### Folder Structure

```text
Mekaar_chat/
├── .github/               # CI workflows & issue templates (bug report & feature request)
├── android/               # Android config, FLAG_SECURE, notifications & call services
├── assets/                # Fonts, icons, ringtones, and illustrations
├── docs/                  # Public docs, screenshots, & design system catalog
├── lib/
│   ├── core/              # Design tokens, routes, themes, & centralized widgets
│   ├── data/              # Models, Supabase repositories, E2EE, SQLCipher, & WebRTC
│   └── features/          # Auth, chat, guardian, map, settings, & sos screens
├── rust/                  # Rust native code (memory guard, shredder, stream cipher, signature)
├── supabase/
│   ├── functions/         # Supabase Edge Functions
│   └── migrations/        # PostgreSQL schema & RLS migrations (01 through 156)
├── test/                  # Automated tests (unit, widget, & architecture guardrails)
├── CONTRIBUTING.md        # Contribution guidelines & design system rules
└── SECURITY.md            # Private vulnerability reporting policy
```

### Self-Hosting Quick Start

1. **Prerequisites:** Flutter SDK (with Dart `^3.11.5`), Rust toolchain (`cargo` & `rustc`), and a Supabase project (Cloud or self-hosted).
2. **Database Setup:** Run all SQL scripts in `supabase/migrations/` in numeric order (`01` → `156`) inside the Supabase SQL Editor.
3. **Create `.env`:** Place a `.env` file in the repository root (never commit it to Git):
   ```env
   SUPABASE_URL=https://your-project-id.supabase.co
   SUPABASE_ANON_KEY=your-supabase-anon-key
   ```
4. **Test & Run:** The app reads configuration via `--dart-define` (`lib/main.dart`), so pass `--dart-define-from-file=.env`:
   ```bash
   flutter pub get
   cd rust && cargo test && cd ..
   flutter test
   flutter run --dart-define-from-file=.env
   ```
5. **Optional — Production APK Build with TURN Server:**
   ```bash
   flutter build apk \
     --dart-define-from-file=.env \
     --dart-define=TURN_URL=turn:your-turn-server.com:3478 \
     --dart-define=TURN_USERNAME=your_username \
     --dart-define=TURN_CREDENTIAL=your_password
   ```

### Contact, Support & License

* **Contributing & Security:** See **[CONTRIBUTING.md](CONTRIBUTING.md)** for contribution guidelines and **[SECURITY.md](SECURITY.md)** for private vulnerability reporting.
* **Development Contact:** [mekaar.chat@gmail.com](mailto:mekaar.chat@gmail.com)
* **License:** Distributed under the **[MIT License](LICENSE)** (`Copyright (c) 2026 thole teplok`).
* **Voluntary Support (Optional):**
  * **Solana (SOL & SPL):** `8NygxsjfWmcDMMTVuBS2VSAq7b6MnfGTqsPutCfLobyk`
  * **EVM (ETH, Base, Arbitrum, Polygon, BNB):** `0x49a2013dcbb322079e18136e25e39ab940a74c5e`
  * **TRON (TRX & USDT-TRC20):** `TBQf6zEfjhsBbcAAyam626JED3ordfX6Y1`
  * **Bitcoin (BTC):** `bc1pywldcavnzq7ztmsqvm8unq3rkrlzafvenzhgmsvz7t32ysq0lcvqmcwfvw`
