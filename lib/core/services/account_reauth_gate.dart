import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/providers/auth_provider.dart';
import '../constants/colors.dart';
import '../widgets/mekaar_dialog.dart';

class AccountReauthResult {
  final bool verified;
  final bool cancelled;
  final String? password;
  final String? googleIdToken;
  final String? errorMessage;

  const AccountReauthResult({
    required this.verified,
    this.cancelled = false,
    this.password,
    this.googleIdToken,
    this.errorMessage,
  });
}

/// Gerbang reautentikasi akun (3A) terpusat untuk aksi destruktif:
/// - Akun email/kata sandi: meminta kata sandi akun dan memverifikasinya.
/// - Akun Google-only: meminta konfirmasi lalu menjalankan reautentikasi Google.
///
/// Berperilaku identik di kedua sesi (Master & Guest).
class AccountReauthGate {
  AccountReauthGate._();

  static Future<AccountReauthResult> verify(
    BuildContext context,
    WidgetRef ref, {
    required String title,
    required String passwordMessage,
    required String googleMessage,
    String confirmLabel = 'Lanjutkan',
  }) async {
    final authNotifier = ref.read(authProvider.notifier);

    if (authNotifier.isGoogleOnlyAccount) {
      final confirmGoogle = await MekaarDialog.showConfirmation<bool>(
        context: context,
        title: title,
        message: googleMessage,
        isDestructive: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(confirmLabel),
          ),
        ],
      );
      if (confirmGoogle != true || !context.mounted) {
        return const AccountReauthResult(verified: false, cancelled: true);
      }
      try {
        final token = await authNotifier.reauthenticateWithGoogle();
        if (token == null || token.isEmpty) {
          return const AccountReauthResult(
            verified: false,
            errorMessage: 'Verifikasi akun Google dibatalkan.',
          );
        }
        return AccountReauthResult(verified: true, googleIdToken: token);
      } catch (e) {
        return AccountReauthResult(
          verified: false,
          errorMessage: 'Verifikasi akun Google gagal: $e',
        );
      }
    }

    final password = await MekaarDialog.showPasswordPrompt(
      context: context,
      title: title,
      message: passwordMessage,
      confirmLabel: confirmLabel,
      isDestructive: true,
    );
    if (password == null || password.isEmpty || !context.mounted) {
      return const AccountReauthResult(verified: false, cancelled: true);
    }

    try {
      final ok = await authNotifier.verifyAccountPassword(password);
      if (!ok) {
        return const AccountReauthResult(
          verified: false,
          errorMessage: 'Kata sandi akun salah.',
        );
      }
      return AccountReauthResult(verified: true, password: password);
    } catch (e) {
      return AccountReauthResult(
        verified: false,
        errorMessage: 'Verifikasi kata sandi gagal: $e',
      );
    }
  }
}
