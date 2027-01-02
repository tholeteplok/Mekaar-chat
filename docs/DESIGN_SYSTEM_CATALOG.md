# 📘 MEKAAR 2.0 — Design System Catalog & Agent Governance

> **Buku Pegangan Utama Agen AI & Pengembang:**
> Dokumen ini adalah Single Source of Truth (SSOT) teknis yang mengatur implementasi antarmuka (UI) pada aplikasi MEKAAR 2.0.
> **ATURAN MUTLAK:** Tidak ada pembuatan widget UI ad-hoc atau hardcoded styling di `lib/features/`. Seluruh komponen dan token WAJIB merujuk ke pustaka sentral `lib/core/`.

---

## 1. Protokol Gatekeeper: Aturan Penambahan / Perubahan Fitur

Sebelum menulis satu baris kode pun di `lib/features/`, setiap pengembang dan agen AI **WAJIB** mengikuti alur kerja (*State Machine*) berikut:

```
[Permintaan Fitur Baru]
         │
         ▼
[1. Audit Komponen & Token] ──(Apakah komponen / warna yang dibutuhkan sudah ada?)
         │
    ┌────┴───────────────────────────┐
   Ya                               Tidak
    │                                │
    │                                ▼
    │                     [2. PROTOKOL DESAIN SISTEM]
    │                     a. Perbarui `docs/DESIGN_SYSTEM_CATALOG.md`.
    │                     b. Buat token baru di `lib/core/constants/` ATAU
    │                        perluas widget sentral di `lib/core/widgets/`.
    │                     c. Ajukan Implementation Plan & minta persetujuan user.
    │                     d. Eksekusi pembaruan sentral setelah disetujui.
    │                                │
    └────────────────────────────────┘
                     │
                     ▼
[3. Implementasi Fitur di `lib/features/`]
   * Hanya merangkai komponen sentral dari `lib/core/`.
   * Zero hardcoding (tanpa `Color(0x...)`, tanpa raw `Scaffold`, `AppBar`, `Card`, dsb).
                     │
                     ▼
[4. Verifikasi Mekanis]
   * Jalankan `flutter test test/architecture/design_system_guardrail_test.dart`
   * Jalankan `flutter analyze`
   * Jalankan `flutter test`
```

---

## 2. Tabel Substitusi Komponen (Do & Don't)

Dilarang keras menggunakan widget bawaan Flutter jika padanan sentralnya sudah tersedia.

| Kebutuhan Antarmuka | ❌ DILARANG KERAS | ✅ WAJIB DIGUNAKAN | Path Impor Sentral |
|---|---|---|---|
| **Root Layar / Halaman** | `Scaffold(...)` | `MekaarScaffold(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';` |
| **Header Layar / Top Bar** | `AppBar(...)` | `CustomAppBar(...)` atau `MekaarTopBar(...)` | `import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';`<br>`import 'package:mekaar_chat/core/widgets/mekaar_top_bar.dart';` |
| **Header Tab / Sub-seksi** | Header teks biasa | `MekaarTabHeader(...)` atau `MekaarSectionHeader(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_tab_header.dart';`<br>`import 'package:mekaar_chat/core/widgets/mekaar_section_header.dart';` |
| **Header Seleksi Massal (Multi-Select)** | AppBar/Row aksi ad-hoc | `MekaarSelectionHeader(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_selection_header.dart';` |
| **Indikator & Avatar Seleksi** | Badge centang & sorotan warna lokal | `MekaarSelectionAvatar(...)` & `MekaarSelectionColors` | `import 'package:mekaar_chat/core/widgets/mekaar_selection_indicator.dart';` |
| **Kartu / Kontainer Konten** | `Card(...)`, `Container(decoration: ...)` | `CustomCard(...)` | `import 'package:mekaar_chat/core/widgets/custom_card.dart';` |
| **Divider Kartu / Seksi** | `Divider(...)` mentah | `MekaarCardDivider(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_card_divider.dart';` |
| **Tile Info / Pengaturan** | `ListTile(...)` acak | `MekaarInfoTile(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_info_tile.dart';` |
| **Modal / Dialog Konfirmasi** | `AlertDialog(...)`, `showDialog(...)` | `MekaarDialog.showConfirmation(...)` / `MekaarDialog.showDeleteContactConfirmation(...)` (satu kotak centang: `selfOnly` bawaan atau `bothSides` opt-in dengan perlindungan grup & Guardian aktif) | `import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';` |
| **Lembar Bawah / Bottom Sheet** | `showModalBottomSheet(...)`, header sheet buatan sendiri di `child`, atau baris `✕` ganda | `MekaarBottomSheet.show(...)` (header satu baris `[chip/leading] [judul+subjudul+lencana] [✕ 48dp]`, dua varian resmi `MekaarSheetHeaderAlignment.start` & `center`, garis pemisah tipis di bawah header bila berjudul) | `import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';` |
| **Notifikasi Snackbar / Toast** | `ScaffoldMessenger.showSnackBar(...)` | `MekaarSnackBar.show(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_snackbar.dart';` |
| **In-App Banner Notifikasi** | Banner overlay ad-hoc | `MekaarInAppNotificationBanner(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_in_app_notification_banner.dart';` |
| **Badge / Label Status** | Kontainer warna manual | `MekaarBadge(...)` atau `MekaarIconBadge(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_badge.dart';`<br>`import 'package:mekaar_chat/core/widgets/mekaar_icon_badge.dart';` |
| **Dot Indikator Belum Dibaca** | Titik merah/biru ad-hoc | `MekaarNotificationDot(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_notification_dot.dart';` |
| **Banner Peringatan / Info** | Kontainer peringatan ad-hoc | `MekaarBanner(...)` (gunakan `isSolid: true` + `MekaarColors.sosDeep` untuk banner darurat kontras tinggi teks putih WCAG AA; mendukung `onTap` badan banner terpisah dari `action`) | `import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';` |
| **Keypad Numerik PIN** | Grid tombol angka PIN ad-hoc | `MekaarPinKeypad(...)` (target lebar penuh `>=56dp`, `PressableScale(0.92)`, backspace `SolarIconsOutline.backspace`) | `import 'package:mekaar_chat/core/widgets/mekaar_pin_keypad.dart';` |
| **Live Safety / Trip Pill** | Pill floating buatan lokal | `MekaarLiveSafetyPill(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_live_safety_pill.dart';` |
| **Tombol Aksi Kritis / SOS** | Tombol standar tanpa proteksi | `HoldToConfirmButton(...)` atau `SOSButton(...)` | `import 'package:mekaar_chat/core/widgets/hold_to_confirm_button.dart';`<br>`import 'package:mekaar_chat/core/widgets/sos_button.dart';` |
| **Tombol Scroll ke Bawah** | Floating button ad-hoc | `ScrollToBottomButton(...)` | `import 'package:mekaar_chat/core/widgets/scroll_to_bottom_button.dart';` |
| **Avatar Pengguna / Kontak** | `CircleAvatar(...)` | `AvatarWidget(...)` | `import 'package:mekaar_chat/core/widgets/avatar.dart';` |
| **Field Pencarian** | `TextField` mentah dengan ikon search | `MekaarSearchField(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_search_field.dart';` |
| **Input Inline Tanpa Border** | `InputDecoration(border: InputBorder.none)` mentah | `MekaarTheme.borderlessInputDecoration(...)` | `import 'package:mekaar_chat/core/constants/themes.dart';` |
| **Album Kolase Foto Jamak** | Deretan bubble gambar terpisah ad-hoc | `MediaAlbumBubble(...)` | `import 'package:mekaar_chat/core/widgets/bubbles/media_album_bubble.dart';` |
| **Kartu Preview Lokasi & Live** | Kotak teks koordinat/pin ad-hoc | `LocationBubbleCard(...)` | `import 'package:mekaar_chat/core/widgets/bubbles/location_bubble_card.dart';` |
| **Banner Pinned Lokasi Live** | Banner status live ad-hoc di bawah header | `MekaarLiveLocationBanner(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_live_location_banner.dart';` |
| **Tombol Pencarian Header** | `IconButton` pencarian acak | `MekaarHeaderSearchButton(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_header_search_button.dart';` |
| **Segmented Switcher / Tab Pill** | TabBar biasa | `MekaarSlidingSegmentBar(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_sliding_segment_bar.dart';` |
| **Loading Skeleton** | `CircularProgressIndicator` acak | `MekaarSkeleton(...)` | `import 'package:mekaar_chat/core/widgets/skeletons.dart';` |
| **Empty / Error / Loading State**| Teks kosong manual di tengah layar | `MekaarStateView(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_state_view.dart';` |
| **Maskot / Ilustrasi Kontekstual**| Aset gambar acak | `MikaIllustration(...)` atau `MikaAnimated(...)` | `import 'package:mekaar_chat/core/widgets/mika_illustration.dart';` |
| **Kode QR (Profil / Undangan)** | `QrImageView(...)` ad-hoc | `MekaarQrCode(...)` | `import 'package:mekaar_chat/core/widgets/mekaar_qr_code.dart';` |
| **Komponen Tema Comic v2** | Dekorasi/bingkai komik ad-hoc di fitur | `ComicPanelDecoration`, `ComicPortraitFrame`, `ComicNarrationBox`, `ComicFlashbackQuote`, `ComicStarburstBadge`, `ComicThoughtCloud`, `ComicNameplate` | `import 'package:mekaar_chat/core/widgets/comic_theme_widgets.dart';` |
| **Permukaan Kaca Buram (Frosted Glass)** | `BackdropFilter` + alpha ad-hoc per komponen | `MekaarGlassBlurContainer(...)` & `MekaarFrostedActionButton(...)` menggunakan token `MekaarColors.frostedSurfaceOf` (`0.80` alpha, `frostedBlurSigma = 10.0`) | `import 'package:mekaar_chat/core/widgets/mekaar_glass_blur_container.dart';`<br>`import 'package:mekaar_chat/core/widgets/mekaar_frosted_action_button.dart';` |
| **Bar Pesan Disematkan Grup** | Banner pin ad-hoc di screen | `MekaarPinnedMessageBar(...)` (E2EE murni, gerbang `history_cleared_at`, kontrol unpin khusus owner/admin) | `import 'package:mekaar_chat/core/widgets/mekaar_pinned_message_bar.dart';` |
| **Seksi Tentang / Bio Expandable** | Blok teks bio/deskripsi ad-hoc | `MekaarAboutSection(...)` (default collapse, `Salin`, `Ubah` khusus pemilik izin) | `import 'package:mekaar_chat/core/widgets/mekaar_about_section.dart';` |
| **Undangan Grup dengan Persetujuan** | Tambah partisipan langsung tanpa persetujuan | Sheet `"Undangan Chat"` dwifungsi (`chatInvitationModeProvider` & `groupInvitationModeProvider`), RPC `add_group_members`/`accept_group_invitation`/`reject_group_invitation` (migrasi `187`), notifikasi generik tanpa nama grup | `lib/features/chat/screens/chat_requests_screen.dart` |
| **Syarat Layanan & Diagnostik Opt-In** | Duplikasi syarat layanan / SDK telemetri | `MekaarTermsSheet.show(...)`, `MekaarDiagnosticSampleSheet.show(...)`, `OptInDiagnosticsService` (migrasi `193`, default mati, 3B-Penuh, hanya Master PIN terbuka, bebas vault/decoy/guest) | `lib/core/services/opt_in_diagnostics_service.dart` |
| **Bilah Aksi Detail Lengket** | Duplikasi `_buildActionHubItem` lokal di layar detail | `MekaarDetailStickyActionBar(...)` & `MekaarDetailStickyActionDelegate(...)` (frosted glass token P1, target `>=48dp`, lengket di bawah header) | `import 'package:mekaar_chat/core/widgets/mekaar_detail_sticky_action_bar.dart';` |
| **Header Tarik Avatar Detail (1:1)** | Header profil detail statis tanpa tarik 1:1 | `MekaarDetailPullAvatarScaffold(...)` (tarik ke bawah memperbesar avatar 1:1 lebar layar + scrim gelap + tombol kaca adaptif + bilah aksi lengket) | `import 'package:mekaar_chat/core/widgets/mekaar_detail_pull_avatar_header.dart';` |
| **Media Gambar Kartu "Apa yang Baru"** | `Image.file(...)` ad-hoc tanpa ketuk/semantik | `WhatsNewCardImage(...)` (membuka `FullScreenImageViewer` dengan `FileImage` berkas cache yang sama, `Semantics` tombol dwibahasa, target seluruh area gambar, aman untuk gambar rusak/hilang) | `import 'package:mekaar_chat/core/widgets/whats_new_card_image.dart';` |
| **Mockup Ponsel Pratinjau Tema** | Bingkai ponsel/viewport ad-hoc di layar fitur | `MekaarPhoneMockup(...)` (murni tampilan `IgnorePointer`, skala dasar internal `300 dp` → viewport `126 dp` / bingkai `136×276 dp`, skala `0.42`, status bar statis, viewport terpotong radius, mendukung `isDark` & transform kamera `MekaarPreviewCameraMode`) | `import 'package:mekaar_chat/core/widgets/mekaar_phone_mockup.dart';` |
| **Dialog Verifikasi & Konflik Identitas E2EE** | Dialog `showDialog` + kontainer sidik jari lokal ad-hoc di screen | `SafetyNumberSheet.show(...)`, `SafetyNumberSheet.showV1FingerprintVerificationDialog(...)`, `SafetyNumberSheet.showV1IdentityConflictDialog(...)` (dipakai seragam di `ChatScreen` & `ContactSettingsScreen`), status `E2eeSecurityChip` (`v1IdentityConflict`, `v1PublishPending`, `v1IdentityUnconfirmed`, `v1StorageUnavailable`, `v2IdentityFrozen`, aksen `frostedWarnOf` + tombol `Coba Lagi`/`Tinjau`), serta blokir *fail-closed* sementara error baca penyimpanan identitas pra-onboarding berbasis `MekaarDialog.showConfirmation` / `MekaarStateView` dengan aksi `Coba Lagi` | `import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';`<br>`import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';` |
| **Bingkai Garis Tepi Media Obrolan** | `ClipRRect` media polos tanpa garis tepi / border ad-hoc | `MekaarMediaOutlineFrame(...)` (garis tepi tipis `MekaarSizes.mediaOutlineWidth` = `1.0` dengan `MekaarColors.mediaOutlineOf(context)` pada `DecorationPosition.foreground`, adaptif terang/gelap & wallpaper, non-Sticker & non-Comic) | `import 'package:mekaar_chat/core/widgets/bubbles/media_outline_frame.dart';` |
| **Label Waktu Frameless** | Pill waktu berbeda-beda atau teks polos tanpa container pada emoji-only/stiker/foto frameless | `FramelessTimestampPill(...)` (memakai token `MekaarColors.framelessTimestampBg` & `framelessTimestampInk`, memuat ikon pesan menghilang, `'diedit '`, jam, dan centang baca utuh di dalam pill) | `import 'package:mekaar_chat/core/widgets/bubbles/frameless_timestamp_pill.dart';` |
| **Overlay Reaksi Menempel Bubble** | Strip reaksi terpisah di bawah bubble | `BubbleReactionOverlayLayout(...)` + `ReactionsStrip(...)` (menempel sudut bawah bubble kiri/kanan, wrap terikat lebar bubble, target sentuh 48×48dp, `showCount`: angka tampil hanya pada chat grup, tanpa angka pada chat privat 1:1) | `import 'package:mekaar_chat/core/widgets/bubbles/reactions_strip.dart';` |
| **Ukuran Pratinjau Media Adaptif** | Dimensi tetap horizontal `width/height` + `BoxFit.cover` paksa | `resolveChatMediaPreviewSize(...)` & `probeImageFileDimensions(...)` (mempertahankan rasio asli dalam clamp `0.56..1.85`, batas `chatMediaMaxWidth` 272dp × `chatMediaMaxHeight` 340dp, `min` 160×120dp, lebar caption terkunci selebar media) | `import 'package:mekaar_chat/core/widgets/bubbles/media_preview_size_resolver.dart';` |

---

## 3. Kamus Design Tokens (Zero Hardcoding Policy)

### 3.1. Warna (`MekaarColors` & `AppColors`)
Path: `import 'package:mekaar_chat/core/constants/colors.dart';`

* **Brand Core (Sumber Tunggal):**
  * Biru Utama Brand: `AppColors.blue` / `MekaarColors.blue` (`#136CFC`).
  * Biru Tua Kanvas/Teks: `AppColors.darkBlue` (`#111E34`).
  * Hijau Terang Aksen: `AppColors.green` (`#2EF77A`).
  * Putih Kanvas Terang: `AppColors.lightBlue` (`#FAF9F6`).
* **Protective Semantics:**
  * Coral Peringatan / Bahaya: `MekaarColors.sosCoral` (`#FF5D5D`).
  * Merah Darurat Kritis: `MekaarColors.sosDeep` (`#D92632`).
  * Teal Aman / Terlindungi: `MekaarColors.safeTeal` (`#2DD4BF`).
* **Frosted Glass Tokens:**
  * `MekaarColors.frostedSurfaceAlpha` (`0.80`), `MekaarColors.frostedBlurSigma` (`10.0`).
  * Permukaan terpadu: `MekaarColors.frostedSurfaceOf(context)` (`#CCFFFFFF` terang / `#CC0B1220` gelap) dan `MekaarColors.frostedBorderOf(context)`.
  * Amber Perhatian: `MekaarColors.warnAmber` (`#FBBF24`).
* **Aksesibilitas Kontras (Accessible Contrast Inks):**
  * `MekaarColors.safeTealInk` (`#0C6B60`): Tinta gelap teal untuk teks dan ikon di atas permukaan putih/terang (karena `#2DD4BF` hanya ≈1.8:1 di atas putih).
  * `MekaarColors.textOnTeal` (`#04302A`): Tinta gelap untuk teks di atas latar permukaan teal (putih di atas teal ≈1.9:1).
  * `MekaarColors.successInk` (`#047857`): Tinta hijau kontras untuk teks status aktif/online di atas permukaan terang (`successTextOf(context)`).
  * `MekaarColors.readReceiptGreen` (`#25D366`): Status bukti baca (centang ganda pesan terbaca ala WhatsApp).
  * `MekaarColors.groupSenderColorFor(senderId, isDark: ...)`: Palet 6 warna deterministik kontras aman (`groupSenderPaletteLight` / `groupSenderPaletteDark`) untuk nama pengirim pada obrolan grup.
* **Kanvas & Permukaan Dinamis (Adaptif Dark / Light Mode & ForceDarkScope):**
  * `MekaarColors.surfaceOf(context)`: Permukaan kartu / kontainer (`cardLight` putih / `cardDark` `#1E304F`).
  * `MekaarColors.surface2Of(context)`: Permukaan sekunder bersarang (`#E8F4FC` / `#25395B`).
  * `MekaarColors.surface3Of(context)`: Permukaan tersier bersarang (`#DCE7F5` / `#1E304F`).
  * `MekaarColors.backgroundOf(context)`: Latar belakang layar (`#FAF9F6` / `#111E34`).
  * `MekaarColors.borderOf(context)`: Border adaptif (`borderLight` `#DCE7F5` / `borderDark` `#25395B`).
  * `MekaarColors.mediaOutlineOf(context)`: Garis tepi tipis adaptif untuk bingkai media gambar/video/album (`mediaOutlineLight` `0x1F111E34` / `mediaOutlineDark` `0x24FFFFFF`).
  * `MekaarColors.framelessTimestampBg` (`0xAD0B1220`) & `MekaarColors.framelessTimestampInk` (`Colors.white`): Latar dan tinta kontras tinggi untuk `FramelessTimestampPill` pada pesan frameless.
  * `MekaarColors.dividerOf(context)`: Pemisah adaptif.
  * `MekaarColors.isDarkContext(context)`: Helper pendeteksi mode gelap sistem atau subtree `ForceDarkScope` (layar darurat / SOS).
  * *Dilarang menggunakan pengecekan manual seperti `Theme.of(context).brightness == Brightness.dark`.*
* **Palet Taktis & Darurat (Stealth OLED):**
  * `stealthBg` (`#000000` - OLED Pure Black, zero glow), `stealthSurface` (`#0F172A`), `stealthCard` (`#1E293B`), `stealthText` (`#F8FAFC`).
* **Palet & Metrik Tema Comic v2 (`MekaarComicPalette` & `MekaarComicMetrics`):**
  * Path: `import 'package:mekaar_chat/core/constants/comic_theme_tokens.dart';`
  * Resolusi adaptif: `MekaarComicPalette.of(context)` (menggunakan `MekaarColors.isDarkContext(context)`) atau `MekaarComicPalette.fromBrightness(isDark: ...)`.
  * Mencakup palet terkunci Light & Dark untuk kertas halftone, panel masuk/keluar, hard offset shadow (`(4, 4)` blur `0`, border `2.5px`), kotak narasi tanggal, banner sistem/E2EE, kutipan kilas balik, centang baca komik, starburst reaksi, awan mengetik, masthead, serta helper deterministik 6 warna `nameplateColorsFor(...)` untuk pengirim grup.

### 3.2. Jarak, Margin, Padding & Radius (`MekaarSpacing`, `MekaarRadius`, `MekaarSizes`)
Path: `import 'package:mekaar_chat/core/constants/dimensions.dart';`

* **Spasi Baku (`MekaarSpacing`):**
  * `xxs` (2px), `xs` (4px), `sm` (8px), `md` (12px), `lg` (16px), `xl` (20px), `xxl` (24px), `xxxl` (32px), `section` (32px).
  * Insets Baku:
    * Layar: `MekaarSpacing.screen` (`EdgeInsets.symmetric(horizontal: 20)`).
    * Kartu: `MekaarSpacing.card` (`EdgeInsets.all(16)`).
    * Dialog: `MekaarSpacing.dialog` (`EdgeInsets.fromLTRB(20, 16, 20, 12)`).
* **Border Radius (`MekaarRadius`):**
  * `xxs` (2px) — Bar waveform, garis progres mikro.
  * `xs` (4px) — Progress bar, indikator status kecil.
  * `sm` (8px) — Chip dalam gelembung pesan, thumbnail balasan.
  * `sub` (10px) — Overlay badge media, durasi voice note.
  * `base` (12px) — Chip, badge standar.
  * `card` (16px) — Standar baku kartu Mekaar (tetap & presisi).
  * `md` (18px) — Bubble pesan obrolan, input bar komposer.
  * `lg` (24px) — Kartu daftar chat, bottom sheet container.
  * `xl` (32px) — Extra rounded container.
  * `pill` (999px) — Tombol aksi, FAB, search bar, avatar.
  * *Dilarang menulis angka acak seperti `BorderRadius.circular(15.5)`.*
* **Ukuran Elemen & Target Sentuh (`MekaarSizes`):**
  * `touchTargetMin` (48px) — Target sentuh minimal WCAG 2.2 SC 2.5.8 & Material Design 3 (48×48 dp).
  * `composerButton` (48px) — Target sentuh tombol aksi komposer pesan obrolan.
  * `avatarMd` (38px), `avatarLg` (48px).
  * `iconSm` (18px), `iconMd` (20px), `iconLg` (24px).
  * `iconBadge` (44px) — Kontainer ikon pada tile/list.
  * `fab` (60px) — Ukuran FAB sentral (biru solid).
  * `sos` (72px) — Tombol darurat utama SOS.
  * `mediaOutlineWidth` (1.0px) — Ketebalan garis tepi tipis bingkai media gambar/video/album.
  * `chatMediaMaxWidth` (272px), `chatMediaMaxHeight` (340px), `chatMediaMinWidth` (160px), `chatMediaMinHeight` (120px) — Batas pratinjau media foto/video adaptif di ruang obrolan.
  * `chatMediaMinAspectRatio` (0.56), `chatMediaMaxAspectRatio` (1.85), `chatMediaDefaultAspectRatio` (4/3) — Rentang clamp rasio pratinjau media foto/video (~9:16 portrait hingga ~16:9 landscape).

### 3.3. Tipografi (`MekaarTypography`)
Path: `import 'package:mekaar_chat/core/constants/typography.dart';`

* Font Primer UI: `Plus Jakarta Sans`.
* Font Brand & Hero: `Baloo 2`.
* *Dilarang membuat `TextStyle(fontSize: ..., fontWeight: ...)` mentah.*
* **Hirarki Teks Terstandarisasi:**
  * **Brand & Wordmark:**
    * `MekaarTypography.wordmark` (Baloo 2, 38px, w700, #136CFC).
    * `MekaarTypography.brandDisplay(...)` & `brandHeading(...)`.
    * `MekaarTypography.comicDisplay(...)` (`Baloo2` ExtraBold aset lokal, `letterSpacing: 1.0`, `fontFamilyFallback: MekaarTypography.brandFontFallbacks` untuk judul/label Tema Comic v2).
    * `MekaarTypography.profileInitial(...)` (Baloo 2 untuk avatar inisial).
  * **Display (Judul Halaman):**
    * `MekaarTypography.displayXL` (Baloo 2, 36px, w800).
    * `MekaarTypography.displayLG` (Baloo 2, 32px, w800).
    * `MekaarTypography.tabHeader` (32px, w800, putih).
  * **Heading (Sub-judul & Seksi):**
    * `MekaarTypography.headingLG` (Baloo 2, 24px, w700).
    * `MekaarTypography.headingMD` (Plus Jakarta Sans, 20px, w700).
    * `MekaarTypography.headingSM` (Plus Jakarta Sans, 18px, w700).
    * `MekaarTypography.sectionHeader` (14.5px, w700, letterSpacing: -0.2).
  * **Body (Konten Obrolan & UI):**
    * `MekaarTypography.bodyLG` (18px, w400, height: 1.6).
    * `MekaarTypography.bodyMD` (16px, w400, height: 1.5).
    * `MekaarTypography.bodySM` (14px, w400, height: 1.4).
  * **Label, Badge, Subtitle & Caption:**
    * `MekaarTypography.subtitle` (12.5px, w400, height: 1.35, letterSpacing: 0.1 — subjudul tipis terpusat untuk tile pengaturan, kartu, top bar & daftar).
    * `MekaarTypography.labelLG` (14px, w600).
    * `MekaarTypography.labelMD` (11px, w600, letterSpacing: 0.2).
    * `MekaarTypography.labelSM` (11px, w700, letterSpacing: 0.2).
    * `MekaarTypography.caption` (11px, w700, tabular figures untuk timestamp).
    * `MekaarTypography.badge` (11px, w800, putih).

### 3.4. Animasi, Durasi & Kurva Gerak (`MekaarMotion`)
Path: `import 'package:mekaar_chat/core/constants/motion.dart';`

* MEKAAR menganut prinsip gerakan interaktif responsif dengan penghormatan penuh terhadap preferensi aksesibilitas pengguna.
* **Token Durasi:**
  * `micro` (120ms), `fast` (150ms), `normal` (250ms), `pop` (280ms), `counter` (300ms), `slow` (400ms), `playful` (500ms), `cinematic` (800ms), `idle` (1500ms).
  * Indikator Berulang: `loop` (1000ms).
  * Staggered List: `staggerStep` (40ms), `staggerMax` (240ms).
* **Token Kurva Gerak:**
  * `standard`: `Curves.easeOutCubic`.
  * `emphasized`: `Curves.easeInOutCubic`.
  * `bounce`: `Curves.easeOutBack`.
* **Aksesibilitas (Reduce Motion Policy):**
  * Semua animasi dan transisi WAJIB menghormati preferensi sistem dengan ekstensi `BuildContext`:
    * `context.reduceMotion`: Mengembalikan `true` bila pengguna mematikan animasi di pengaturan sistem OS.
    * `context.motion(d)`: Mengembalikan `Duration.zero` bila reduce motion aktif, atau durasi normal `d` jika tidak aktif.

---

## 4. Panduan Ekstensi Komponen Sentral & Guardrail Testing

Jika sebuah fitur baru membutuhkan tampilan yang belum didukung oleh komponen yang ada:
1. **DILARANG:** Menambahkan logic visual ad-hoc langsung di file `lib/features/.../xxx_screen.dart`.
2. **WAJIB:** Buka komponen sentral yang bersangkutan di `lib/core/widgets/` (misalnya `custom_card.dart` atau `custom_app_bar.dart`).
3. Tambahkan parameter opsional atau varian enum baru yang terabstraksi bersih.
   - Ikon arah riwayat panggilan kanonis (`MekaarIcons.callIncoming`, `callOutgoing`, `callMissed`, `callDeclined`) dan presenter terpusat `CallHistoryPresenter` (`lib/core/utils/call_history_presenter.dart`) digunakan seragam untuk kartu riwayat panggilan dalam bubble (`BubbleTailType.none`), pencarian/daftar riwayat, dan notifikasi panggilan tak terjawab.
4. Buat / perbarui unit test di `test/` untuk menguji varian baru tersebut.
5. Jalankan `flutter test test/architecture/design_system_guardrail_test.dart` untuk memastikan tidak ada pelanggaran arsitektur baru.
6. Jalankan `flutter analyze` dan pastikan 0 error/warning.
7. Baru impor dan gunakan varian baru tersebut di layar fitur Anda.

### 4.1. Standar Header Bottom Sheet (`MekaarBottomSheet`)

- **Dua varian resmi saja:** `MekaarSheetHeaderAlignment.center` (default) dan `MekaarSheetHeaderAlignment.start`.
- **Struktur satu baris:** `[icon chip / leading] [judul + lencana + subjudul] [✕ 48dp]`.
- **Opsi Layout & Kunci Dinamis:** Parameter `scrollableBody` (default `true`) dapat diset `false` bila sheet memiliki daftar gulir + footer tetap di bawah; `dismissLockedListenable` (`ValueListenable<bool>?`) menonaktifkan tombol tutup `✕` serta menahan drag vertikal saat operasi kritis (mis. pengiriman multi-tujuan) berlangsung.
- **Sheet Pemulihan Kunci Grup (`GroupKeyRecoverySheet`):** Menggunakan `MekaarBottomSheet.show` (tanpa pembungkus ganda), menampilkan sidik jari X25519 & Ed25519 di dalam `CustomCard`, tombol utama 48dp `"Sudah cocok — verifikasi & pulihkan"`, dan tombol sekunder 48dp `"Nanti"`.
  - `icon` (`IconData?`) dirender di dalam chip standar (padding `10`, radius `MekaarRadius.base`, aksen alpha `0.12`).
  - `leading` (`Widget?`) digunakan untuk header identitas/avatar.
  - `badge` (`Widget?`) dirender sebaris di samping judul (`Wrap`/baris ringkas).
  - Judul memakai `MekaarTypography.headingSM` + `MekaarColors.textPrimaryOf(context)` di dalam `Semantics(header: true)`.
  - Subjudul memakai `MekaarTypography.bodySM` + `MekaarColors.textSecondaryOf(context)`.
  - Tombol tutup selalu `MekaarSizes.touchTargetMin` (48dp) di sisi kanan dengan tooltip `'Tutup'`.
  - Varian `center`: judul + subjudul rata tengah, tombol tutup tetap di kanan sebaris.
  - Bila ada judul, tampilkan garis pemisah tipis (`Divider`) di bawah header.
  - Sheet tanpa judul (mis. menu aksi) hanya menampilkan tombol `✕` di kanan tanpa baris judul kosong atau garis pemisah.
- **Pengecualian bernama:** `add_group_members_sheet.dart` (sheet pencarian anggota grup) diperbolehkan memakai `showCloseButton: false` tanpa header bersama.

### 4.2. Standar Pengelompokan Layar Pengaturan & Tema

- Label bagian kecil di luar kartu memakai `MekaarSectionHeader` (melalui `SettingsSectionHeader`).
- Semua baris dalam satu bagian dikelompokkan ke dalam satu `CustomCard` (bukan kartu per baris).
- Pemisah antarbaris di dalam kartu memakai `MekaarCardDivider` (inset `56`/`16`, atau `16`/`16` bila tanpa ikon).
- Ikon baris hanya ditampilkan bila membantu membedakan fungsi antarbaris.
- Target sentuh minimum tetap `>= MekaarSizes.touchTargetMin` (48dp).

### 4.3. Standar Pratinjau Mockup Ponsel Tema (`MekaarPhoneMockup`)

- **Kontrak Skala Dasar (Wajib Sentral):**
  - Kanvas internal dirender pada lebar setara layar ponsel asli `MekaarPhoneMockup.defaultInternalWidth = 300.0 dp`.
  - Lebar viewport `MekaarPhoneMockup.defaultViewportWidth = 126.0 dp`, bingkai `defaultFrameWidth = 136.0 dp × defaultFrameHeight = 276.0 dp` (bezel `MekaarSpacing.xs` + border `1.0` = `5.0 dp` per sisi).
  - Faktor skala dasar `viewportWidth / internalWidth = 0.42` diterapkan di dalam `MekaarPhoneMockup` lewat transform skala (`scaledCanvasKey` / `internalCanvasKey`). Pemanggil **dilarang** mengecilkan font atau ukuran isi mockup secara manual untuk meniru bingkai sempit.
  - Mockup tetap murni tampilan (`IgnorePointer`), tanpa jaringan, tanpa membaca data pengguna asli.
- **Transform Kamera Tambahan (`MekaarPreviewCameraTransform`):**
  - Mode `bubbleZoom` adalah transform skala tambahan **di atas** skala dasar (bukan keadaan bawaan), memakai token gerak `MekaarMotion` dan menghormati `context.motion(...)` (reduce-motion).
  - Pada layar **Tema & Wallpaper Chat**, `MekaarPreviewCameraTransform(clipToBounds: false)` membungkus seluruh `MekaarPhoneMockup` di dalam slot `ClipRect` dengan tinggi tetap dan lebar adaptif sehingga bagian atas/bawah bingkai boleh terpotong rapi saat zoom, sedangkan tepi kiri/kanan ponsel dan seluruh bubble tetap utuh tanpa terpotong horizontal.
  - Tidak mengubah ukuran bubble asli di ruang obrolan maupun preferensi pengguna.
- **Panel Info Preset & Chip Komposisi (Tema & Wallpaper Chat):**
  - Kolom info menampilkan nama preset aktif (atau `'Kustom'`) beserta 4 chip resep aktif (bentuk, warna, font, wallpaper, ditambah skala teks bila ≠ 100%). Saat mode `Kustom`, aspek yang dikustom disorot agar pengguna langsung melihat bagian yang diubah tanpa kehilangan ringkasan resep lengkap.
- **Visual Kamera Tanpa Chip Harfiah:**
  - Keadaan layar penuh vs zoom bubble cukup ditunjukkan secara visual oleh mockup ponsel dan kalimat penjelasan singkat yang informatif; tidak menampilkan chip mode kamera harfiah (`'Layar Penuh'`, `'Fokus Gelembung'`, atau `'Zoom Gelembung'`).
  - Literal `'Zoom Gelembung'` dilarang di seluruh `lib/`.
- **Tata Letak Responsif (`9118267a`):**
  - Ponsel (`< 600 dp`): kartu pratinjau di atas (info kiri + mockup ponsel kanan) dengan panel kontrol selebar layar penuh di bawah.
  - Layar lebar (`>= 600 dp`): dua kolom (kontrol kiri `flex: 3`, kartu pratinjau kanan `flex: 2`).

