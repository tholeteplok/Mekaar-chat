import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/providers/auth_provider.dart';

/// Pembantu sementara untuk pemeriksaan sesi terbatas sebelum disatukan di Tugas 7.
class GuestSessionGuard {
  const GuestSessionGuard._();

  /// Mengembalikan `true` bila sesi aktif saat ini adalah Mode Tamu atau Mode Darurat.
  static bool isRestrictedSession(WidgetRef ref) =>
      ref.read(authProvider).isDecoyActive;
}
