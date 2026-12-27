import 'package:flutter/widgets.dart';

/// Registry terpusat untuk menyimpan GlobalKey setiap pesan pada layar obrolan.
/// Menjamin identitas referensi key (pointer memori) identik 100% antara
/// saat bubble dirender (KeyedSubtree) dan saat pengguna mengetuk kutipan balas (jump to message).
class ChatKeyRegistry {
  static final Map<String, GlobalKey> _keys = {};
  static final Map<Object, Map<String, GlobalKey>> _scopedKeys = {};

  /// Mendapatkan atau membuat GlobalKey unik untuk ID pesan tertentu (ruang lingkup global).
  static GlobalKey getKey(String messageId) {
    return _keys.putIfAbsent(
      messageId,
      () => GlobalKey(debugLabel: 'msg_$messageId'),
    );
  }

  /// Mendapatkan atau membuat GlobalKey terisolasi per instance [ChatScreen]
  /// agar `dispose()` layar lama selama transisi rute tidak menghapus key layar baru.
  static GlobalKey getKeyForScope(Object scope, String messageId) {
    final bucket = _scopedKeys.putIfAbsent(scope, () => <String, GlobalKey>{});
    return bucket.putIfAbsent(
      messageId,
      () => GlobalKey(debugLabel: 'msg_$messageId'),
    );
  }

  /// Membersihkan seluruh key milik satu instance [ChatScreen] saat dispose.
  static void clearScope(Object scope) {
    _scopedKeys.remove(scope);
  }

  /// Membersihkan registry global saat room ditutup/berpindah untuk mencegah kebocoran memori.
  static void clear() {
    _keys.clear();
  }
}
