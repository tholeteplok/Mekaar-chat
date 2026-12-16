/// Fungsi pengenal bersama (klien + CLI publikasi) untuk menyaring kartu
/// catatan GitHub dari feed "Apa yang Baru".
///
/// Aturan terkunci: baris judul caption (baris pertama `caption_id` atau
/// `caption_en`, di-trim, case-insensitive) yang mengandung kata `"github"`
/// dikenali sebagai kartu catatan GitHub dan tidak boleh tampil di feed.
bool isWhatsNewGithubNotesCard({
  required String captionId,
  required String captionEn,
}) {
  return _firstLineContainsGithub(captionId) ||
      _firstLineContainsGithub(captionEn);
}

bool _firstLineContainsGithub(String rawCaption) {
  final trimmed = rawCaption.trim();
  if (trimmed.isEmpty) return false;
  final firstLine = trimmed.split('\n').first.trim().toLowerCase();
  return firstLine.contains('github');
}
