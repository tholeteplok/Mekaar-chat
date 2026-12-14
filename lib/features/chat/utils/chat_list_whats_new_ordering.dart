import '../../../data/models/whats_new_feed_model.dart';

/// Entri terurut dalam daftar obrolan: ruang chat biasa atau kontak resmi "Apa yang Baru".
sealed class ChatListEntry {
  const ChatListEntry();
}

final class ChatRoomEntry extends ChatListEntry {
  final Map<String, dynamic> room;
  const ChatRoomEntry(this.room);
}

final class WhatsNewContactEntry extends ChatListEntry {
  final WhatsNewRelease release;
  const WhatsNewContactEntry(this.release);
}

DateTime? _parseRoomTimestampUtc(Map<String, dynamic> room) {
  final raw = room['timestamp'] ?? room['lastMessageAt'] ?? room['updated_at'];
  if (raw is DateTime) return raw.toUtc();
  if (raw is String && raw.isNotEmpty) {
    return DateTime.tryParse(raw)?.toUtc();
  }
  return null;
}

String _extractRoomId(Map<String, dynamic> room) {
  return (room['id'] ?? room['room_id'] ?? '').toString();
}

/// Menyisipkan kontak resmi "Apa yang Baru" ke daftar obrolan berdasarkan
/// urutan waktu (`publishedAt`) selayaknya kontak WhatsApp:
/// - Ruang yang disematkan (`pinnedRoomIds`) tetap berada di atas dalam urutan semula.
/// - Di antara ruang non-semat, baris "Apa yang Baru" naik ke atas saat rilis
///   baru terbit dan turun tertimpa obrolan yang memiliki pesan lebih baru.
List<ChatListEntry> mergeChatRoomsWithWhatsNew({
  required List<Map<String, dynamic>> orderedRooms,
  required Set<String> pinnedRoomIds,
  required WhatsNewRelease? whatsNewRelease,
  required bool includeWhatsNew,
}) {
  final pinnedEntries = <ChatListEntry>[];
  final unpinnedRooms = <Map<String, dynamic>>[];

  for (final room in orderedRooms) {
    final roomId = _extractRoomId(room);
    if (pinnedRoomIds.contains(roomId)) {
      pinnedEntries.add(ChatRoomEntry(room));
    } else {
      unpinnedRooms.add(room);
    }
  }

  if (!includeWhatsNew || whatsNewRelease == null) {
    return [
      ...pinnedEntries,
      ...unpinnedRooms.map(ChatRoomEntry.new),
    ];
  }

  final releaseUtc = whatsNewRelease.publishedAt.toUtc();
  final unpinnedEntries = <ChatListEntry>[];
  var inserted = false;

  for (final room in unpinnedRooms) {
    if (!inserted) {
      final roomUtc = _parseRoomTimestampUtc(room);
      if (roomUtc == null || !roomUtc.isAfter(releaseUtc)) {
        unpinnedEntries.add(WhatsNewContactEntry(whatsNewRelease));
        inserted = true;
      }
    }
    unpinnedEntries.add(ChatRoomEntry(room));
  }

  if (!inserted) {
    unpinnedEntries.add(WhatsNewContactEntry(whatsNewRelease));
  }

  return [...pinnedEntries, ...unpinnedEntries];
}

/// Menentukan apakah baris kontak resmi "Apa yang Baru" / "What's New"
/// cocok dengan [query] pencarian daftar chat.
///
/// Mencocokkan nama aktif sesuai bahasa maupun alias lintas bahasa
/// (`"apa yang baru"`, `"what's new"`, `"whats new"`).
bool matchesWhatsNewSearchQuery({
  required String query,
  required bool isEnglish,
}) {
  final normalized = query.trim().toLowerCase();
  if (normalized.isEmpty) return true;
  final activeName = isEnglish ? "what's new" : 'apa yang baru';
  if (activeName.contains(normalized)) return true;
  const aliases = <String>['apa yang baru', "what's new", 'whats new'];
  return aliases.any((alias) => alias.contains(normalized));
}
