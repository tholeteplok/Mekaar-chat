// lib/core/constants/strings.dart
//
// Sistem Copywriting Terpusat Mekaar Chat (Enterprise UX Writing & Honest Threat Modeling).
// Mengacu pada prinsip "Security by Default, Quiet by Design" (Signal, WhatsApp, Apple iMessage):
// 1. Menggunakan bahasa sehari-hari yang ramah, jelas, dan mudah dipahami (tanpa jargon algoritma
//    kriptografi teknis dan tanpa klaim keamanan berlebihan seperti "100% Aman" atau "Aegis Protocol").
// 2. Menyertakan batasan praktis secara jujur agar tidak menimbulkan rasa aman semu.
// 3. Menggunakan penamaan netral/tersamar (Plausible Deniability) pada fitur anti-pemaksaan fisik.

import 'media_attachment_limits.dart';

abstract final class MekaarCopy {
  // ===========================================================================
  // 1. IDENTITAS APLIKASI & ONBOARDING (TENANG, RAMAH, & MUDAH DIPAHAMI)
  // ===========================================================================
  static const String appName = 'Mekaar';
  static const String appTagline =
      'Ngobrol lebih tenang, pribadi sejak awal.';
  static const String onboardingSubtitle =
      'Pesan dan panggilan selalu dikunci secara otomatis di perangkat Anda. '
      'Hanya Anda dan lawan bicara yang dapat membacanya.';

  // ===========================================================================
  // 2. DAFTAR OBROLAN & PRATINJAU PESAN (CHAT LIST)
  // ===========================================================================
  static const String chatListTitle = 'Pesan';
  static const String searchChatsHint = 'Cari pesan atau kontak...';

  // Digunakan HANYA ketika pengguna mengaktifkan opsi "Sembunyikan Pratinjau di Daftar"
  // atau pada notifikasi layar kunci OS (tanpa ikon gembok yang menimbulkan kecemasan).
  static const String hiddenPreviewFallback = 'Pesan baru';
  static const String emptyChatPreview = 'Ketuk untuk memulai percakapan';

  // Pratinjau lampiran media yang ramah pemindaian (scannable)
  static const String mediaPhotoPreview = 'Foto';
  static const String mediaVideoPreview = 'Video';
  static const String mediaDocumentPreview = 'Dokumen';
  static const String mediaLocationPreview = 'Lokasi';
  static const String mediaViewOncePreview = 'Media sekali lihat';
  static String mediaVoicePreview(String duration) => 'Pesan suara ($duration)';

  // Aksi Header & Brankas Berkas
  static const String vaultTitle = 'Brankas Berkas';
  static const String vaultVerifyTitle = 'Buka Brankas Berkas';
  static const String vaultVerifySubtitle =
      'Masukkan PIN untuk mengakses berkas rahasia';

  // ===========================================================================
  // 3. RUANG OBROLAN & CATATAN ENKRIPSI (QUIET BY DESIGN)
  // ===========================================================================
  // Ditampilkan satu kali di bagian paling atas riwayat obrolan (bukan sticky banner
  // dan bukan di setiap gelembung pesan).
  static const String e2eeThreadNoticeBody =
      'Pesan dan panggilan di obrolan ini bersifat pribadi. '
      'Tidak seorang pun di luar obrolan ini dapat membaca atau mendengarkannya. ';
  static const String e2eeThreadNoticeAction = 'Pelajari atau verifikasi.';
  static const String e2eeThreadSemanticsLabel =
      'Pesan dan panggilan bersifat pribadi. Ketuk untuk memverifikasi kode keamanan.';

  static const String e2eeInitializingBanner =
      'Menyiapkan ruang obrolan...';
  static const String reconnectingBanner = 'Menghubungkan kembali...';
  static const String callEncryptedSubtitle = 'Panggilan pribadi';

  // ===========================================================================
  // 4. VERIFIKASI KUNCI & PERUBAHAN PERANGKAT (BEBAS JARGON TEKNIS)
  // ===========================================================================
  static const String verifySecurityCodeTitle = 'Cocokkan Kode Keamanan';
  static String verifySecurityCodeDescription(String contactName) =>
      'Untuk memastikan Anda terhubung langsung dengan $contactName, bandingkan '
      'angka di bawah ini atau pindai kode QR di layar ponselnya.';

  static String safetyNumberChangedNotice(String contactName) =>
      'Kode keamanan $contactName diperbarui — wajar bila ganti ponsel/install ulang. Ketuk untuk mencocokkan.';

  static const String keyVerifiedBadgeLabel = 'Kontak telah dicocokkan';
  static const String privacyAssuranceNote =
      'Pesan dikunci langsung di ponsel Anda sebelum dikirim dan hanya terbuka '
      'di ponsel penerima—bahkan server Mekaar tidak dapat membacanya.';

  static const String keyRestoreSheetTitle = 'Pulihkan Riwayat Obrolan';
  static const String keyRestoreSheetBody =
      'Masukkan kode cadangan Anda untuk membuka kembali riwayat pesan '
      'dari perangkat sebelumnya.';

  // ===========================================================================
  // 5. PENGATURAN PRIVASI RUANG OBROLAN (BAHASA SEHARI-HARI & JUJUR)
  // ===========================================================================
  static const String roomPrivacySheetTitle = 'Privasi Obrolan';

  // Menggantikan klaim "Proteksi Layar / Cegah Tangkapan Layar" yang memberi rasa aman semu
  static const String limitScreenshotsTitle = 'Batasi Tangkapan Layar';
  static const String limitScreenshotsSubtitle =
      'Menonaktifkan fitur screenshot di ponsel ini. Ingat bahwa orang lain tetap '
      'bisa memotret layar menggunakan HP atau kamera lain.';

  // Menggantikan istilah hiperbolis "Burn on Exit"
  static const String clearOnCloseTitle = 'Bersihkan Saat Keluar';
  static const String clearOnCloseSubtitle =
      'Hapus riwayat pesan dari ponsel ini secara otomatis setiap kali Anda '
      'menutup ruang obrolan.';

  static const String disappearingMessagesTitle = 'Pesan Menghilang';
  static const String disappearingMessagesSubtitle =
      'Hapus pesan baru secara otomatis setelah waktu yang ditentukan sejak pesan dibaca.';

  static const String scheduledCleanupTitle = 'Pembersihan Berkala';
  static const String scheduledCleanupSubtitle =
      'Jadwalkan penghapusan rutin untuk seluruh foto, suara, dan pesan di ruang ini.';

  static const String viewOnceHelperText =
      'Foto atau video ini akan langsung terhapus dari obrolan setelah dibuka satu kali.';

  // ===========================================================================
  // 6. PENGATURAN KEAMANAN & PENAMAAN TERSAMAR (PLAUSIBLE DENIABILITY)
  // ===========================================================================
  static const String securitySectionHeader = 'Keamanan & Akses';
  static const String encryptionInfoTileTitle = 'Privasi Pesan & Panggilan';
  static const String encryptionInfoTileSubtitle =
      'Semua obrolan dikunci otomatis untuk Anda dan penerima';

  static const String appPinLockTitle = 'PIN Kunci Aplikasi';
  static const String appPinLockSubtitle =
      'Minta kode PIN saat membuka aplikasi Mekaar';

  // Nama tersamar untuk Decoy PIN (membuka ruang kerja/profil kedua yang bersih)
  static const String secondaryWorkspacePinTitle = 'PIN Ruang Kedua';
  static const String secondaryWorkspacePinSubtitle =
      'Atur kode akses terpisah untuk membuka tampilan profil kedua';

  // Nama tersamar untuk Duress PIN (menyembunyikan/mereset data lokal saat terdesak)
  static const String quickResetPinTitle = 'Kode Reset Cepat';
  static const String quickResetPinSubtitle =
      'Menyembunyikan riwayat obrolan lokal secara otomatis saat kode ini dimasukkan';

  // ===========================================================================
  // 7. LAYAR BUKA KUNCI PIN & KESELAMATAN PERJALANAN (GUARDIAN / DARURAT)
  // ===========================================================================
  static const String unlockPinScreenTitle = 'Masukkan PIN Mekaar';
  static const String discreetEmergencyAction = 'Bantuan Darurat (Tahan 2 dtk)';

  static const String guardianHubTitle = 'Pendamping Perjalanan';
  static const String guardianHubSubtitle =
      'Bagikan rute dan kabar perjalanan secara langsung kepada keluarga atau teman dekat.';

  // ===========================================================================
  // 8. PENGATURAN UTAMA (SETTINGS HUB & IA BARU)
  // ===========================================================================
  static const String settingsTitle = 'Pengaturan';

  // Header Seksi
  static const String settingsPrivacySection = 'Privasi';
  static const String settingsSecuritySection = 'Keamanan';
  static const String settingsSafetySection = 'Keselamatan & Guardian';
  static const String settingsNotificationSection = 'Notifikasi & Suara';
  static const String settingsDisplaySection = 'Tampilan';
  static const String settingsAboutSection = 'Tentang & Bantuan';

  // Seksi Privasi
  static const String lastSeenTitle = 'Terakhir Dilihat & Online';
  static const String readReceiptsTitle = 'Bukti Baca Pesan';
  static const String chatInvitationsTitle = 'Undangan Chat';
  static const String nearbyFriendsTitle = 'Teman Sekitar';
  static const String nearbyFriendsEnableTitle = 'Aktifkan Teman Sekitar';
  static const String nearbyFriendsPreviewTitle = 'Preview di Tab Kontak';
  static const String nearbyFriendsContactsOnlyTitle = 'Hanya Kontak Saya';
  static const String nearbyFriendsEveryoneTitle = 'Semua Pengguna di Sekitar';
  static const String blockedListTitle = 'Daftar Blokir';
  static const String relayCallsTitle = 'Sembunyikan Alamat IP Panggilan';
  static const String relayCallsSubtitle =
      'Alihkan panggilan via server relay Mekaar';
  static const String relayCallsUnavailableSubtitle =
      'Belum tersedia — server relay belum aktif';

  // Seksi Keamanan
  static const String pinManagementTitle = 'Manajemen PIN Keamanan';
  static const String pinManagementDecoyTitle = 'PIN Keamanan';
  static const String pinManagementSubtitle =
      'Atur PIN keamanan untuk melindungi aplikasi';
  static const String sessionResetTitle = 'Reset Sesi';
  static const String sessionResetSubtitle =
      'Kosongkan isi obrolan dan berkas sesi ini';
  static const String sessionResetConfirmTitle = 'Reset Sesi?';
  static const String sessionResetConfirmMessage =
      'Isi sesi ini dikosongkan untuk Anda saja; lawan tidak melihat perubahan. '
      'Kontak, grup, dan Guardian tetap. Perlu jaringan + PIN baru.';
  static const String sessionResetVerifyTitle = 'Verifikasi Akun';
  static const String sessionResetNewPinTitle = 'Tetapkan PIN Baru Sesi';
  static const String sessionResetPartialNotice =
      'Sebagian isi tidak dapat dikosongkan dan tetap dipertahankan.';
  static const String sessionResetSuccessNotice =
      'Isi sesi berhasil dikosongkan dan PIN baru telah ditetapkan.';
  static const String customAutoLockMaxSubtitle =
      'Maksimal 30 menit tidak aktif sebelum aplikasi terkunci.';
  static const String twoFactorDisableConfirmTitle =
      'Matikan Verifikasi 2 Langkah?';
  static const String autoLockTitle = 'Kunci Otomatis';
  static const String customAutoLockTitle = 'Kustom Kunci Otomatis';
  static const String customAutoLockSubtitle =
      'Pilih durasi waktu sebelum aplikasi terkunci otomatis';
  static const String autoLockDisableDialogTitle =
      'Nonaktifkan PIN Layar Masuk?';
  static const String autoLockDisableDialogMessage =
      'Tanpa Kunci Otomatis, siapa pun yang memegang perangkat bisa membaca percakapan Anda. SOS tetap tersedia.';
  static const String autoLockDisableKeepActiveAction = 'Tetap Aktif';
  static const String autoLockDisableProceedAction = 'Lanjutkan';
  static const String autoLockDisableDecoyVerifyTitle =
      'Verifikasi PIN Keamanan';
  static const String autoLockDisablePrimaryVerifyTitle =
      'Verifikasi PIN Utama';
  static const String autoLockDisableDecoyVerifySubtitle =
      'Masukkan 6 digit PIN Anda untuk mematikan Kunci Otomatis';
  static const String autoLockDisablePrimaryVerifySubtitle =
      'Masukkan 6 digit PIN Utama untuk mematikan Kunci Otomatis';
  static const String autoLockDisabledSnackbar =
      'Kunci otomatis & PIN layar masuk dinonaktifkan.';
  static const String twoStepVerificationTitle = 'Verifikasi 2 Langkah';
  static const String twoStepDisableDialogTitle =
      'Matikan Verifikasi 2 Langkah';
  static const String connectedDevicesTitle = 'Perangkat Terhubung';
  static const String connectedDevicesSubtitle =
      'Kelola sesi & perangkat tertaut';
  static const String blockScreenshotsTitle = 'Blokir Tangkapan Layar';
  static const String blockScreenshotsSubtitle =
      'Cegah tangkapan layar di seluruh aplikasi';

  // Seksi Keselamatan & Guardian
  static const String sosFeatureTitle = 'Fitur Darurat SOS';
  static const String sosFeatureSubtitle =
      'Aktifkan sirene, rekaman, dan sinyal darurat ke guardian';
  static const String sosDisableDialogTitle =
      'Nonaktifkan Fitur Darurat SOS?';
  static const String sosLogsTitle = 'Riwayat SOS';
  static const String sosLogsSubtitle =
      'Catatan pemicu SOS, latihan & sinyal darurat';
  static const String sosLogsInactiveSubtitle = 'Fitur SOS nonaktif';
  static const String sosDrillTitle = 'Latihan SOS';
  static const String sosDrillSubtitle =
      'Simulasi alur darurat tanpa sinyal nyata';
  static const String guardianAlarmTitle = 'Izin Alarm Guardian';
  static const String guardianAlarmSubtitle =
      'Izinkan suara alarm untuk peringatan guardian';
  static const String tripsTitle = 'Check-In & Perjalanan';
  static const String tripsSubtitle =
      'Pantau perjalanan aman & riwayat check-in';
  static const String safetyWizardTitle = 'Lengkapi Proteksi SOS';
  static const String safetyWizardSubtitle =
      'Fitur SOS telah aktif. Selesaikan konfigurasi agar perlindungan maksimal.';

  // Seksi Notifikasi & Suara
  static const String notificationSoundsTitle = 'Nada Notifikasi';
  static const String notificationSoundsSubtitle =
      'Nada dering pesan, panggilan & sirene';
  static const String stealthChatPreviewTitle = 'Sembunyikan Cuplikan Pesan';
  static const String stealthChatPreviewSubtitle =
      'Sembunyikan preview teks terakhir pada daftar obrolan publik';
  static const String notificationMaskingTitle = 'Samarkan Notifikasi Darurat';
  static const String notificationMaskingSubtitle =
      'Samarkan rincian nama pengirim & pesan saat darurat';
  static const String lockedNotificationsTitle =
      'Notifikasi saat aplikasi terkunci';
  static const String lockedNotificationsSubtitle =
      'Pesan dan panggilan tidak akan muncul saat aplikasi terkunci. Peringatan SOS tetap berbunyi.';
  static const String hapticsTitle = 'Getaran';
  static const String hapticsSubtitle =
      'Getaran pesan masuk & respons sentuhan';

  // Seksi Tampilan
  static const String themeSettingsTitle = 'Tema & Mode Gelap';
  static const String chatThemeTitle = 'Tema Ruang Obrolan';
  static const String chatThemeSubtitle =
      'Gelembung, warna, font & wallpaper obrolan';

  // Seksi Informasi & Akun
  static const String whatsNewTitle = 'Apa yang Baru';
  static const String whatsNewSubtitle = 'Sorotan pembaruan terbaru';
  static const String aboutTitle = 'Tentang Mekaar';
  static const String aboutSubtitle =
      'Versi aplikasi, lisensi & info privasi';
  static const String myQrTooltip = 'Kode QR Saya';

  // Hapus Akun Permanen (L6-5, HA-03, HA-05, Gelombang 5 E1)
  static const String deleteAccountTitle = 'Hapus Akun Permanen';
  static const String deleteAccountSubtitle =
      'Hapus akun di server, kunci enkripsi, brankas, dan seluruh data lokal';
  static const String deleteAccountConfirmTitle = 'Hapus Akun Permanen?';
  static const String deleteAccountConfirmMessage =
      'Pesan yang Anda kirim akan dihapus dari server Mekaar, kecuali pesan '
      'yang sedang ditahan untuk keperluan hukum. Salinan yang sudah diterima '
      'di perangkat lawan bicara tidak dapat ditarik.';
  static const String deleteAccountPinTitle = 'Verifikasi PIN Utama';
  static const String deleteAccountPinSubtitle =
      'Masukkan PIN Utama Anda untuk menghapus akun secara permanen.';
  static const String deleteAccountPasswordTitle = 'Verifikasi Kata Sandi';
  static const String deleteAccountPasswordMessage =
      'Demi keamanan, masukkan kata sandi akun Anda untuk mengonfirmasi penghapusan akun permanen.';
  static const String deleteAccountPasswordHint = 'Kata sandi akun';
  static const String deleteAccountPasswordAction = 'Hapus Akun';
  static const String deleteAccountGoogleTitle = 'Verifikasi Akun Google';
  static const String deleteAccountGoogleMessage =
      'Akun ini masuk menggunakan Google. Silakan verifikasi ulang akun Google '
      'Anda secara segar untuk mengonfirmasi penghapusan akun permanen.';
  static const String deleteAccountGoogleAction = 'Verifikasi & Hapus';

  // Paket 3 Higiene Pengaturan (L6-1, L6-2, L6-3, L6-4)
  static const String avatarPrivacyTitle = 'Foto Profil';
  static const String bioPrivacyTitle = 'Bio & Info Profil';
  static const String defaultDisappearingTitle = 'Pesan Menghilang Default';
  static const String defaultDisappearingSubtitle =
      'Pesan di obrolan dan grup baru yang Anda mulai akan terhapus otomatis setelah durasi yang dipilih.';
  static const String defaultDisappearingSheetNote =
      'Anda tetap dapat mengubahnya untuk tiap obrolan dari info kontak atau grup.';
  static const String storageAndDataTitle = 'Penyimpanan & Data';
  static const String storageAndDataSubtitle =
      'Cache media, basis data & retensi server';
  static const String storageScreenTitle = 'Penyimpanan & Data';
  static const String storageLocalCacheTitle = 'Cache Media Lokal';
  static const String storageLocalCacheSubtitle =
      'Salinan media terdekripsi sementara untuk pratinjau cepat. Membersihkan cache tidak menghapus riwayat pesan maupun Brankas.';
  static const String storageClearCacheAction = 'Bersihkan Cache Media';
  static const String storageClearCacheConfirmTitle = 'Bersihkan Cache Media?';
  static const String storageClearCacheConfirmMessage =
      'Berkas media sementara di perangkat akan dihapus untuk menghemat ruang. Pesan teks terenkripsi dan isi Brankas tetap aman.';
  static const String storageAutoCleanTitle = 'Bersihkan Cache Otomatis';
  static const String storageAutoCleanSubtitle =
      'Hapus berkas media terdekripsi yang lebih lama dari batas waktu ini.';
  static const String storageAppSectionTitle = 'Penyimpanan Aplikasi';
  static const String storageChatDatabaseTitle = 'Basis Data Obrolan';
  static const String storageVaultFilesTitle = 'Brankas Berkas';
  static const String storageTotalTitle = 'Total Penyimpanan';
  static const String storageServerRetentionTitle = 'Media di server: 7 hari';
  static const String storageServerRetentionSubtitle =
      'Simpan yang penting ke Brankas Berkas.';
  static const String storageCallsSectionTitle = 'Panggilan';
  static const String callDataSaverTitle = 'Hemat Data Panggilan';
  static const String callDataSaverSubtitle =
      'Batasi video panggilan hingga 250 kbps dua arah saat sinyal terbatas. Suara tetap prioritas.';
  static const String settingsSearchHint = 'Cari pengaturan...';
  static const String settingsSearchEmptyTitle = 'Pengaturan Tidak Ditemukan';
  static const String settingsSearchEmptyMessage =
      'Coba kata kunci lain seperti privasi, kunci, tema, atau penyimpanan.';

  // Temuan #7: Kode QR Profil
  static const String myQrPermanentNotice =
      'Kode ini permanen untuk akun Anda. Bagikan hanya kepada orang yang Anda percaya — siapa pun yang memindainya dapat mengirim permintaan pertemanan kepada Anda.';

  // Tema Obrolan
  static const String chatThemeUseGradientTitle = 'Gunakan Gradasi 2 Warna';

  // Pengaturan Diagnostik & Judul Sheet Terpusat
  static const String diagnosticsScreenTitle = 'Log Diagnostik';
  static const String diagnosticsSectionTitle = 'Pengumpulan Data';
  static const String diagnosticsToggleTitle = 'Kirim Log Diagnostik';
  static const String diagnosticsToggleSubtitle =
      'Metadata agregat panggilan & chat (opt-in)';
  static const String diagnosticsSampleTitle = 'Lihat contoh data';
  static const String autoLockSheetTitle = 'Kunci Otomatis';
  static const String autoLockSheetSubtitle =
      'Tentukan kapan aplikasi meminta PIN kembali setelah ditinggalkan.';
  static const String nearbySheetTitle = 'Teman Sekitar & Proksimitas';
  static const String lastSeenSheetTitle = 'Terakhir Dilihat & Online';

  // Copy terpusat bersama (menghilangkan duplikasi antar dialog/sheet/consent)
  static const String deleteChatConfirmMessage =
      'Hanya dihapus dari daftar Anda. Rekan tetap melihat percakapan ini.';
  static const String clearHistoryConfirmMessage =
      'Hanya dibersihkan dari tampilan Anda. Rekan tetap melihat riwayatnya.';
  static const String clearHistoryGuardianConfirmMessage =
      'Hanya dibersihkan dari tampilan Anda. Rekan tetap melihat riwayatnya. Log Guardian tetap tersimpan.';
  static const String groupOwnerLeaveBlockedMessage =
      'Alihkan kepemilikan grup di Info Grup sebelum keluar.';
  static String sosSirenConfirmMessage(String name) =>
      'Sirine dibunyikan di perangkat $name untuk menarik perhatian orang sekitar.';
  static const String guardianConsentNotice =
      'Guardian hanya bisa memantau saat SOS Anda aktif — tidak diam-diam. Semua akses tercatat di Riwayat SOS.';
  static const String diagnosticOptInDisclosure =
      'Opsional, mati secara bawaan, bisa dimatikan kapan saja. Laporan tanpa identitas, disimpan 30 hari — penghapusan per pengguna tidak memungkinkan. Vault/Guest tidak dihitung.';
  static const String legalHoldClearHistoryMessage =
      'Belum bisa dibersihkan: peserta dalam penahanan hukum. Pesan tetap di server.';

  /// Daftar 5 syarat layanan & privasi terpusat (tanpa link mati & bebas jargon monetisasi).
  static List<({String title, String desc})> get termsItems => [
    (
      title: 'Enkripsi Ujung ke Ujung (E2EE)',
      desc:
          'Server Mekaar tidak menyimpan kunci privat dan tidak bisa membaca pesan, panggilan, atau media Anda.',
    ),
    (
      title: 'Bebas Iklan & Pelacak',
      desc:
          'Tidak ada iklan, pelacak pihak ketiga, atau penjualan data pribadi Anda.',
    ),
    (
      title: 'Kunci di Perangkat Anda',
      desc: 'Kunci enkripsi disimpan lokal di penyimpanan aman perangkat Anda.',
    ),
    (
      title:
          'Retensi Media ${MediaAttachmentLimits.serverRetentionDays} Hari',
      desc:
          'Media dihapus dari server setelah ${MediaAttachmentLimits.serverRetentionDays} hari. Simpan yang penting ke Brankas Berkas.',
    ),
    (
      title: 'Etika Penggunaan',
      desc:
          'Gunakan Mekaar untuk keselamatan pribadi, bukan aktivitas ilegal atau pelecehan.',
    ),
  ];

  // ── Pintu Laporkan Bug (Sama di Sesi Master & Guest) ──
  static const String bugReportActionLabel = 'Laporkan Bug';
  static const String bugReportSheetTitle = 'Laporkan Bug';
  static const String bugReportSheetSubtitle = 'Pilih saluran laporan Anda';
  static const String bugReportScopeNotice =
      'Bug aplikasi dilaporkan di sini. Masalah akun, server, atau ketersediaan instans ditujukan ke pengelola instans masing-masing.';
  static const String bugReportGithubTitle = 'GitHub Issue';
  static const String bugReportGithubSubtitle =
      'Publik dan terikat akun GitHub Anda.';
  static const String bugReportEmailTitle = 'Email Dukungan';
  static const String bugReportEmailSubtitle =
      'Mengungkap alamat email pengirim Anda.';
  static const String bugReportCopyTitle = 'Salin Teks Laporan';
  static const String bugReportCopySubtitle =
      'Paling privat — tempel ke saluran pilihan Anda.';
  static const String bugReportPrivacyWarning =
      'Jangan sertakan data pribadi atau isi obrolan. Sensor tangkapan layar bila melampirkan sendiri. Celah keamanan jangan dilaporkan di issue publik — gunakan jalur keamanan.';
  static const String bugReportLaunchFailedNotice =
      'Gagal membuka saluran eksternal di perangkat ini. Anda dapat menyalin teks laporan di bawah.';
  static const String bugReportCopiedSuccess =
      'Teks laporan disalin ke clipboard.';
  static const String diagnosticsReportBugTitle =
      'Masih bermasalah? Laporkan bug';
  static const String diagnosticsReportBugSubtitle =
      'Pilih saluran laporan tanpa kirim data otomatis';
}
