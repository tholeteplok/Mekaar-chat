# Panduan Kontribusi — Mekaar Chat

Terima kasih telah tertarik berkontribusi pada **Mekaar Chat**. Proyek ini adalah aplikasi perpesanan pribadi dan keselamatan personal (*self-hosted*, *open-source*, tanpa iklan, dan tanpa pelacak pihak ketiga). Panduan ini membantu menjaga kualitas kode, ergonomi antarmuka, dan konsistensi keamanan di seluruh kontribusi.

## Ruang Lingkup Arsitektur

Repositori ini terdiri dari empat lapisan utama:

| Direktori | Teknologi | Tanggung Jawab |
| :--- | :--- | :--- |
| `lib/` | Flutter 3.x / Dart (`^3.11.5`) + Riverpod | Aplikasi lintas platform, UI/UX, navigasi, layanan lokal (`sqflite_sqlcipher`), dan klien Supabase. |
| `rust/` | Rust (`mekaar_aegis_core` via `flutter_rust_bridge`) | Isolasi kunci memori native (`memory_guard.rs`), enkripsi *streaming* berkas `.aegis` (`stream_cipher.rs`), penghancuran berkas (`shredder.rs`), dan tanda tangan keselamatan (`safety_signature.rs`). |
| `supabase/` | PostgreSQL RLS, *migrations*, Edge Functions | Skema basis data, kebijakan keamanan baris (*Row-Level Security*), dan RPC *backend*. |
| `admin_portal/` | Next.js + Tailwind CSS | Portal web moderasi laporan dan pemantauan sesi SOS aktif. |

## Aturan Desain Sistem & Ergonomi UI

Seluruh perubahan antarmuka di `lib/features/` wajib mematuhi kebijakan **Zero Hardcoding** yang terdokumentasi di `docs/DESIGN_SYSTEM_CATALOG.md`:

1. **Gunakan token & komponen sentral (`lib/core/`):** Jangan menulis nilai warna, radius, spasi, atau komponen mentah (`Scaffold`, `AppBar`, `Card`, `AlertDialog`) secara langsung di `lib/features/`. Gunakan komponen baku seperti `MekaarScaffold`, `CustomAppBar`, `CustomCard`, `MekaarDialog`, dan `MekaarBottomSheet`.
2. **Jangan menambah `legacyAllowlist`:** Pengujian `test/architecture/design_system_guardrail_test.dart` mengawasi kepatuhan sistem desain secara otomatis. PR baru tidak boleh menambah berkas ke dalam `legacyAllowlist`.
3. **Target sentuh & aksesibilitas:** Pastikan kontrol interaktif memenuhi target sentuh minimal `48×48 dp` (`MekaarSizes.touchTargetMin`), membungkus interaksi gestur dengan `MekaarFocusable` / `Semantics` sesuai `docs/GESTURE_DETECTOR_ACCESSIBILITY_AUDIT.md`, menghormati `MediaQuery.disableAnimationsOf(context)`, serta aman pada skala teks sistem (`textScaler`) hingga `2.0x` tanpa *overflow*.

## Catatan Glosarium Internal Kode

Agar kontributor baru tidak keliru saat membaca kode sumber lama:

* **Dua PIN (Master / Guest):** Pada antarmuka dan dokumentasi publik (`README.md`), Mekaar menggunakan model **Dua PIN (Master/Guest)** dengan kunci otomatis wajib maksimal 15 menit (`lib/features/auth/providers/auto_lock_provider.dart`). Mode **Duress** lama sudah dihapus (`destroyLegacyDuressArtifacts()` dan `destroyLegacyDecoyMessageDb()`).
* **Pengenal internal `'decoy'`:** Beberapa berkas internal (`lib/data/repositories/auth_repository.dart`, `lib/core/services/pin_verifier_service.dart`, dan `lib/data/services/local_message_database.dart`) masih memakai pengenal seperti `'decoy'`, `validateDecoyPIN()`, dan `getDecoyRooms()` untuk merujuk ke sesi **Guest**. Jangan mengganti nama kunci `FlutterSecureStorage` atau preferensi lokal tersebut tanpa jalur migrasi yang teruji karena dapat memutus data pengguna lama.

## Perubahan Kriptografi & Keamanan

* **Jangan melaporkan kerentanan di Issue publik.** Lihat `SECURITY.md` untuk saluran pelaporan privat.
* Perubahan pada `e2ee_service.dart`, `group_e2ee_service.dart`, `database_key_service.dart`, `rust/src/api/`, atau kebijakan RLS di `supabase/migrations/` wajib didiskusikan terlebih dahulu lewat Issue/diskusi desain sebelum mengirim PR besar.
* Hindari menambahkan penyimpanan atau derivasi kunci sensitif baru di *heap* Dart; tempatkan operasi kunci sensitif di `rust/src/api/memory_guard.rs` (`Zeroizing`).

## Alur Pengembangan & Pull Request

1. **Fork & buat cabang baru** dari cabang pengembangan aktif (`git checkout -b fix/nama-perbaikan` atau `feat/nama-fitur`).
2. **Jalankan verifikasi lokal** sebelum membuka PR:
   ```bash
   flutter analyze
   flutter test
   ```
   Jika menyentuh kode Rust:
   ```bash
   cd rust && cargo test
   ```
   Jika menyentuh portal admin:
   ```bash
   cd admin_portal && npm run lint && npm run build
   ```
3. **Tulis PR yang terfokus:** Satu PR sebaiknya menyelesaikan satu masalah atau fitur. Sertakan ringkasan perubahan, alasan teknis, serta tangkapan layar sebelum/sesudah bila mengubah UI.
4. **Bahasa:** Issue, komentar kode, dan deskripsi PR diterima dalam Bahasa Indonesia maupun Bahasa Inggris.

## Lisensi

Dengan mengirimkan kontribusi ke repositori ini, Anda menyetujui bahwa kontribusi Anda dilisensikan di bawah lisensi **MIT** yang sama dengan proyek ini.
