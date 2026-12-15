# AGENTS.md

Agent guidance for MEKAAR 2.0, a Flutter personal-safety chat app.

## Commands

```bash
flutter pub get      # Install dependencies
flutter test         # Run all tests (see Testing)
flutter run          # Run app (requires .env + Supabase, see Setup)
```

No custom lint/typecheck/format beyond Flutter defaults (`flutter analyze`, `flutter format`).

## Environment Setup

- `.env` is **gitignored and must not be committed** (contains secrets). It is also loaded as an asset in `pubspec.yaml` (line 118), so it must exist locally for any run.
- Required keys (trimmed whitespace): `SUPABASE_URL` (must end in `.supabase.co`), `SUPABASE_ANON_KEY`.
- On startup `lib/main.dart` validates config and surfaces Indonesian error messages via `SupabaseService`. A failed/missing `.env` leaves the app in a failed-init state rather than crashing.
- `.env` changes require a **full restart** (hot reload does not reload dotenv).
- For fast testing, disable Supabase "Confirm email" in Auth settings so registration is instant.
- **WebRTC / TURN Configuration (Wajib untuk produksi):**
  - Pada build produksi, set `TURN_URL`, `TURN_USERNAME`, `TURN_CREDENTIAL` via `--dart-define` agar panggilan voice/video dapat melewati Symmetric NAT & firewall seluler ketat.
  - Contoh: `flutter build apk --dart-define=TURN_URL=turn:... --dart-define=TURN_USERNAME=... --dart-define=TURN_CREDENTIAL=...`
  - Pada mode debug (`kDebugMode`), aplikasi fallback ke relay publik `openrelay.metered.ca` (DEV ONLY).

## Supabase Backend

- Migrations live in `supabase/migrations/` and **must run in numeric filename order** in the Supabase SQL Editor (no local migration runner). Current set runs `01_initial_schema.sql` → … → `108_fix_room_privacy_protection_permissions.sql`.
- Email auth must be enabled in the Supabase project.

## Architecture

```
lib/
├── core/        # constants (themes, colors), routes (AppRoutes), shared widgets
├── data/        # models, repositories, services (Supabase, WebRTC, location, storage)
└── features/    # auth, chat, guardian, map, settings, sos
```

- Entry: `lib/main.dart` → load dotenv → init Supabase → `MekaarApp` (in `lib/app.dart`) under `ProviderScope`.
- Routing centralized in `core/routes/app_routes.dart`.
- State: Riverpod (`StateNotifierProvider`, `StreamProvider`). Use `WidgetRef` in consumers; avoid raw `StatefulWidget` for business logic.
- Supabase client accessed via `Supabase.instance.client` after the init check.

## Code Conventions

- UI strings and comments are **Indonesian**.
- PIN (6-digit) stored via `flutter_secure_storage`; hashed with `crypto` SHA-256. Auto-lockout after 5 fails (30 min). Never log or echo secrets.

## Design System & UI Centralization Governance (MANDATORY)

- **Zero Hardcoded UI**: Dilarang keras membuat styling ad-hoc, hardcoded hex colors (`Color(0x...)`), arbitrary dimensions/padding, atau menggunakan widget material standar jika sudah ada padanan sentralnya.
- **Kamus Desain**: Wajib baca dan patuhi `docs/DESIGN_SYSTEM_CATALOG.md` sebelum membuat atau mengedit UI di `lib/features/`.
- **Pemetaan Wajib**:
  - Root layar: `MekaarScaffold` (Dilarang `Scaffold`).
  - Top Bar: `CustomAppBar` atau `MekaarTopBar` (Dilarang `AppBar`).
  - Kartu/Kontainer: `CustomCard` (Dilarang `Card` atau `Container(decoration: ...)`).
  - Dialog: `MekaarDialog.showConfirmation` (Dilarang `AlertDialog` / `showDialog`).
  - Bottom Sheet: `MekaarBottomSheet.show` (Dilarang `showModalBottomSheet`).
  - Tokens: Gunakan `MekaarColors`, `MekaarDimensions`, `MekaarTypography`, `MekaarMotion`, `MekaarShadows`.
- **Ikon Solar & Kanonik**: Gunakan konstanta kanonis di `MekaarIcons` (`lib/core/constants/icons.dart`, memetakan `solar_icons` 0.2.0): hapus = `MekaarIcons.delete` (`trashBinMinimalistic`), konfirmasi/sukses utama = `MekaarIcons.checkBold` (`checkCircle` Bold). Permukaan baru DILARANG mereferensikan `SolarIcons` langsung untuk konsep yang sudah punya konstanta kanonis di `MekaarIcons` (pengecualian Material Icons yang disengaja hanya `plus`/`plusBold` dan bukti baca ✓/✓✓). Jika glyph yang dibutuhkan **TIDAK** tersedia di paket `solar_icons` 0.2.0, dilarang menggantinya dengan glyph lain yang sekilas mirip (pelanggaran nyata yang pernah terjadi: `micOff` dipetakan ke `SolarIconsBold.muted` — glyph speaker-X). Ambil SVG resmi dari https://solar-icons.dev/icons (samakan nama ikon dan gaya, utamakan Bold), simpan sebagai aset di `assets/icon/`, dan render dengan `flutter_svg` + `colorFilter`, atau buat widget komposisi terpusat di `MekaarIcons` bila varian tersebut memang tidak tersedia di Solar.
- **Standar Semiotika Ikon Industri (Jakob's Law)**: Setiap ikon yang dipilih, ditambahkan, atau diubah WAJIB dibandingkan dengan konvensi aplikasi sejenis yang umum dipakai pengguna (seperti WhatsApp, Telegram, Signal, Google Meet, atau aplikasi referensi sesuai peruntukan fiturnya). Dilarang memilih glyph literal yang asing dari mental model pengguna (pelanggaran nyata yang pernah terjadi: memakai `SolarIconsBold.speaker` — kotak speaker hi-fi/subwoofer — untuk tombol *loudspeaker* panggilan, padahal standar universal WhatsApp/Telegram/Signal adalah corong suara + gelombang `SolarIconsBold.volumeLoud`).
- **Protokol Perubahan Desain (Design-First Gatekeeper)**:
  - Jika sebuah fitur baru membutuhkan varian atau komponen UI yang belum ada di `lib/core/widgets/` atau `lib/core/constants/`:
    1. **Dilarang** membuat styling lokal langsung di file screen fitur.
    2. Perbarui spesifikasi desain di `docs/DESIGN_SYSTEM_CATALOG.md` (atau rancangan internal di `.docs/design.md`).
    3. Perbarui/tambahkan komponen sentral di `lib/core/widgets/` atau token di `lib/core/constants/`.
    4. Buat Implementation Plan dan minta persetujuan pengguna.
    5. Setelah disetujui, baru gunakan komponen sentral tersebut di `lib/features/`.
- **Enforcement Otomatis**: Pelanggaran aturan sentralisasi UI akan otomatis menggagalkan `flutter test` via pengujian arsitektur di `test/architecture/design_system_guardrail_test.dart`.

## Testing

- Tests in `test/`: `unit_test.dart`, `widget_test.dart`, `webrtc_signaling_test.dart`, `read_receipt_and_wipe_test.dart`, dll.
- Run a single file with `flutter test test/<file>.dart`.
- Run all tests with expanded reporter for CI parity: `flutter test --reporter expanded`.
- No integration/E2E suite configured. `webrtc_signaling_test.dart` covers WebRTC signaling.

### Testing Standards (Timezone & Locale Parity)
- **Timezone Agnostic (UTC vs Host Timezone):**
  - Runner CI GitHub Actions (`ubuntu-latest`) berjalan di zona waktu **UTC (UTC+0)**.
  - Lingkungan pengembang lokal umumnya berjalan di zona waktu **WIB (`Asia/Jakarta`, UTC+7)**.
  - **Dilarang** menggunakan konstruktor implisit `DateTime(y, m, d, h, m)` pada unit test yang menguji komparasi waktu spesifik atau normalisasi UTC, karena konstruktor tersebut mengambil timezone host OS secara implisit.
  - **Wajib** menggunakan format ISO-8601 eksplisit:
    - Untuk waktu UTC: `DateTime.utc(...)` atau `DateTime.parse('2026-11-01T10:00:00Z')`.
    - Untuk waktu lokal bertimestamp spesifik: `DateTime.parse('2026-11-01T17:00:00+07:00')`.
- **Locale Agnostic:**
  - Pastikan pengujian pemformatan tanggal/waktu bahasa Indonesia memanggil `initializeDateFormatting('id_ID', null)` di `setUpAll()` atau menggunakan helper statis internal, agar tidak gagal di mesin yang default locale-nya `en_US`.
- **Verifikasi Sebelum Push:**
  - Jalankan `flutter analyze` (wajib 0 issues).
  - Jalankan `flutter test` (seluruh test wajib lulus di lokal sebelum melakukan commit/push).

## What's New per Rilis (wajib)

Setiap merge ke `main` yang menghasilkan rilis WAJIB menyertakan pembaruan berkas `WHATSNEW.md` di akar repo pada commit yang sama / rangkaian commit rilis yang sama. Isi `WHATSNEW.md` adalah catatan "Apa yang baru" untuk pengguna, ditulis ulang penuh setiap rilis (bukan ditambah di bawah isi lama):
- Bahasa Indonesia, bahasa pengguna — jelaskan perubahan yang terasa oleh pengguna, bukan judul commit, bukan hash, bukan nomor temuan internal.
- Satu baris per perubahan, format bullet `- `, diawali kata kategori yang dikenali aplikasi: `Fitur baru:`, `Perbaikan:`, `Tampilan:`, atau `Kecepatan:`.
- Gunakan pola `- Kategori: Poin ringkas — Penjelasan terperinci.` agar sheet updater menampilkan poin ringkas langsung pada intinya, sedangkan sheet "Apa yang baru" pasca-install menampilkan judul + rincian lengkap.
- Maksimal 6 butir; gabungkan perbaikan kecil sejenis menjadi satu butir.
- Rilis yang hanya berisi perbaikan internal tanpa dampak pengguna tetap menulis minimal satu butir `Perbaikan:` yang jujur (mis. perbaikan stabilitas dengan menyebut area yang terdampak).
Rilis tanpa pembaruan `WHATSNEW.md` dianggap BELUM SELESAI.

### Kartu Feed "Apa yang Baru" per Rilis GitHub CI (wajib)

Selain `WHATSNEW.md`, setiap rilis versi baru yang dipicu oleh merge ke `main` (GitHub Actions `.github/workflows/release.yml`) WAJIB disertai publikasi kartu feed **"Apa yang Baru"** ke Cloudflare R2 + Supabase melalui `tool/publish_whats_new.dart`:
- **Waktu Publikasi & Keselarasan Versi CI:** Publikasi kartu dapat dilakukan **paralel atau bersamaan dengan merge ke `main`** (karena build GitHub CI memerlukan waktu belasan menit sebelum sampai ke pengguna, dan gerbang versi di klien menyembunyikan rilis baru sampai versi terpasang pengguna sudah cocok atau lebih baru), selama `version` (tanpa prefiks `v`) dan `github_url` (`https://github.com/tholeteplok/Mekaar_chat/releases/tag/vX.Y.Z`) mengikuti tag versi aktual hasil perhitungan GitHub CI — bukan versi lokal `pubspec.yaml` dan bukan tag lama. Aturan semver di `.github/workflows/release.yml`: 1–5 commit sejak tag terakhir → bump patch (`+0.0.1`), >= 6 commit → bump minor (`+0.1.0`).
- **Format Media Hybrid & Tanpa Kartu GitHub:** Gunakan video animasi (`.mp4`, H.264 — mis. dibuat dengan HyperFrames atau rekaman layar terkurasi) untuk fitur bergerak/interaktif, dan gambar (`.jpg`/`.png`) untuk perubahan statis/ringkasan. Kartu feed hanya untuk fitur/perubahan perilaku — **dilarang** memasukkan kartu catatan GitHub (judul mengandung `"GitHub"` ditolak oleh `tool/publish_whats_new.dart` dan disaring di klien); `github_url` rilis tetap wajib dan tampil otomatis di halaman detail feed.
- **Dwibahasa & Bahasa Pengguna:** Wajib mengisi `title_id`, `title_en`, serta `caption_id` dan `caption_en` per kartu dengan bahasa pengguna yang ringkas (tanpa judul commit, hash, atau istilah internal).
- **Audience:** Tetapkan `audience: "all"` untuk fitur umum, atau `"master_only"` untuk fitur sensitif/khusus ruang utama.
- **Keamanan & Domain Media:** Publikasi memakai `.env.r2` lokal (gitignored — DILARANG di-commit). Seluruh URL media wajib memakai domain publik `https://media.rhytmu.space/releases/vX.Y.Z/...` (bukan `r2.dev`).
- **Verifikasi Pasca-Publikasi:** Setelah menjalankan `dart run tool/publish_whats_new.dart --manifest <path>`, verifikasi HTTP `200` dan `Content-Length` pada URL media R2 yang terbit sebelum rilis dinyatakan selesai.

## Platform-Specific Notes

- Linux dependency override `record_linux: 1.3.1` (pubspec.yaml line 147) — keep it; removing breaks Linux audio record.
- WebRTC and native permissions are configured for Android/iOS; check platform dirs for native config.
- Maps use OpenStreetMap via `flutter_map` (not Google Maps).
- Use `MekaarColors.surfaceOf(context)`, `surface2Of(context)`, `backgroundOf(context)` helpers instead of raw `Theme.of(context).brightness` checks for surface/background colors.
