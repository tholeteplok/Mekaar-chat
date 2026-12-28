/// MekaarPublicUrls — Sumber tunggal seluruh tautan situs publik GitHub Pages,
/// repositori sumber terbuka, dan kontak dukungan resmi Mekaar Chat.
///
/// Seluruh URL disiapkan dwibahasa (`english: false` = Indonesia bawaan)
/// agar siap disambungkan dengan pengaturan bahasa aplikasi di tahap berikutnya.
class MekaarPublicUrls {
  MekaarPublicUrls._();

  static const String siteBase = 'https://tholeteplok.github.io/Mekaar-chat';
  static const String githubRepo = 'https://github.com/tholeteplok/Mekaar-chat';
  static const String githubReleases = '$githubRepo/releases';
  static const String bugReportIssueTemplate = 'laporan_bug.md';
  static const String githubNewIssueBase = '$githubRepo/issues/new';
  static const String supportEmail = 'mekaar.chat@gmail.com';

  /// Versi dokumen publik Syarat Layanan dan Kebijakan Privasi yang berlaku saat ini
  /// (berlaku 27 Desember 2026, sesuai halaman publik).
  /// WAJIB menaikkan konstanta ini pada rilis yang sama saat versi dokumen publik dinaikkan.
  static const String currentTermsVersion = '1.0';
  static const String currentPrivacyVersion = '1.0';

  static Uri bugReportGithubIssue({
    required String title,
    required String body,
  }) =>
      Uri.parse(githubNewIssueBase).replace(
        queryParameters: {
          'template': bugReportIssueTemplate,
          'title': title,
          'body': body,
        },
      );

  static Uri home({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/' : '$siteBase/');

  static Uri architecture({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/architecture/' : '$siteBase/arsitektur/');

  static Uri download({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/download/' : '$siteBase/unduh/');

  static Uri support({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/support/' : '$siteBase/dukungan/');

  static Uri legal({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/legal/' : '$siteBase/legal/');

  static Uri privacy({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/privacy/' : '$siteBase/privasi/');

  static Uri permissions({bool english = false}) => Uri.parse(
        english
            ? '$siteBase/en/privacy/#permissions'
            : '$siteBase/privasi/#perizinan',
      );

  static Uri diagnosticsPolicy({bool english = false}) => Uri.parse(
        english
            ? '$siteBase/en/privacy/#diagnostics'
            : '$siteBase/privasi/#diagnostik',
      );

  static Uri privacyLimits({bool english = false}) => Uri.parse(
        english
            ? '$siteBase/en/privacy/#limits'
            : '$siteBase/privasi/#batas',
      );

  static Uri terms({bool english = false}) =>
      Uri.parse(english ? '$siteBase/en/terms/' : '$siteBase/syarat/');

  static Uri deleteAccountGuide({bool english = false}) => Uri.parse(
        english
            ? '$siteBase/en/delete-account/'
            : '$siteBase/hapus-akun/',
      );

  static Uri supportMailto({
    required String subject,
    String? body,
  }) =>
      Uri(
        scheme: 'mailto',
        path: supportEmail,
        queryParameters: {
          'subject': subject,
          'body': ?body,
        },
      );
}
