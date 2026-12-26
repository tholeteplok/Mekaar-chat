import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';

/// Pilihan aksi saat pengguna menghentikan berbagi Lokasi Live (LK-06).
enum StopLiveLocationAction { stopOnly, stopAndDelete }

/// Pilihan eksplisit perlakuan riwayat obrolan privat saat menghapus kontak.
enum ContactHistoryDeleteMode {
  keep('keep'),
  selfOnly('self_only'),
  bothSides('both_sides');

  final String rpcValue;
  const ContactHistoryDeleteMode(this.rpcValue);
}

class MekaarDialog extends StatelessWidget {
  final Widget? icon;
  final String title;
  final String? message;
  final Widget? customContent;
  final List<Widget> actions;
  final bool isDestructive;

  const MekaarDialog({
    super.key,
    this.icon,
    required this.title,
    this.message,
    this.customContent,
    required this.actions,
    this.isDestructive = false,
  });

  static Future<T?> showConfirmation<T>({
    required BuildContext context,
    required String title,
    String? message,
    Widget? customContent,
    required List<Widget> actions,
    Widget? icon,
    bool barrierDismissible = true,
    bool isDestructive = false,
  }) {
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (_) => MekaarDialog(
        icon: icon,
        title: title,
        message: message,
        customContent: customContent,
        actions: actions,
        isDestructive: isDestructive,
      ),
    );
  }

  /// Menampilkan dialog terpusat untuk meminta kata sandi akun pada aksi
  /// berisiko tinggi (mis. penghapusan akun permanen, HA-03).
  static Future<String?> showPasswordPrompt({
    required BuildContext context,
    required String title,
    required String message,
    String hintText = 'Kata sandi akun',
    String confirmLabel = 'Konfirmasi',
    String cancelLabel = 'Batal',
    bool isDestructive = true,
  }) {
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MekaarPasswordPromptDialog(
        title: title,
        message: message,
        hintText: hintText,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        isDestructive: isDestructive,
      ),
    );
  }

  /// Menampilkan dialog konfirmasi destruktif yang mewajibkan pengguna mengetik
  /// frasa verifikasi tertentu sebelum melanjutkan (mis. `RESET ENKRIPSI`, PM-05).
  static Future<bool> showTypedConfirmation({
    required BuildContext context,
    required String title,
    required String message,
    required String requiredPhrase,
    String confirmLabel = 'Konfirmasi',
    String cancelLabel = 'Batal',
    bool isDestructive = true,
  }) async {
    final res = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MekaarTypedConfirmDialog(
        title: title,
        message: message,
        requiredPhrase: requiredPhrase,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        isDestructive: isDestructive,
      ),
    );
    return res ?? false;
  }

  /// Menormalkan override [confirmColor] agar selalu memenuhi kontras WCAG AA
  /// (>= 4.5:1) di atas permukaan dialog tema aktif (AK-13).
  static Color resolveSafeConfirmColor(
    BuildContext context, {
    Color? confirmColor,
    required bool isDestructive,
  }) {
    final surface = Theme.of(context).colorScheme.surface;
    if (confirmColor != null &&
        MekaarColors.contrastRatio(confirmColor, surface) >= 4.5) {
      return confirmColor;
    }
    return isDestructive
        ? MekaarColors.errorTextOf(context)
        : MekaarColors.accentTextOf(context);
  }

  /// Dialog konfirmasi sederhana: judul + body + tombol konfirmasi.
  ///
  /// [confirmLabel] default "OK", [confirmColor] untuk warna tombol konfirmasi.
  /// [onConfirm] dipanggil setelah dialog tertutup jika user tekan konfirmasi.
  static Future<void> show({
    required BuildContext context,
    required String title,
    required String body,
    String confirmLabel = 'OK',
    Color? confirmColor,
    VoidCallback? onConfirm,
    bool barrierDismissible = true,
    bool isDestructive = false,
  }) async {
    final safeConfirmColor = resolveSafeConfirmColor(
      context,
      confirmColor: confirmColor,
      isDestructive: isDestructive,
    );
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (_) => AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MekaarRadius.lg),
        ),
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Batal'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              confirmLabel,
              style: TextStyle(
                color: safeConfirmColor,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
    if (result == true) onConfirm?.call();
  }

  static Future<bool> showNoActiveGuardianWarning({
    required BuildContext context,
  }) async {
    final shouldContinue = await showConfirmation<bool>(
      context: context,
      barrierDismissible: false,
      isDestructive: true,
      icon: Icon(
        MekaarIcons.shieldOutline,
        color: Theme.of(context).colorScheme.error,
      ),
      title: 'Belum Ada Guardian Aktif',
      message:
          'Tidak ada Guardian aktif yang akan menerima notifikasi SOS Anda. '
          'Anda tetap dapat mengaktifkan SOS untuk merekam sesi dan lokasi darurat.',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Tetap Aktifkan SOS'),
        ),
      ],
    );
    return shouldContinue ?? false;
  }

  /// Dialog peringatan 1-tap saat izin lokasi ditolak permanen pada pemicuan SOS
  static Future<bool> showLocationPermissionDeniedWarning({
    required BuildContext context,
  }) async {
    final shouldContinue = await showConfirmation<bool>(
      context: context,
      barrierDismissible: false,
      isDestructive: true,
      icon: Icon(
        MekaarIcons.locationPin,
        color: Theme.of(context).colorScheme.error,
      ),
      title: 'Izin Lokasi Tidak Aktif',
      message:
          'Izin lokasi dinonaktifkan di perangkat ini sehingga koordinat GPS tidak dapat dilacak secara langsung oleh wali darurat Anda. '
          'Perekaman audio darurat dan status SOS akan tetap berjalan.',
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Mengerti & Lanjutkan SOS'),
        ),
      ],
    );
    return shouldContinue ?? true;
  }

  /// Dialog konfirmasi terpusat saat pengguna menghentikan berbagi Lokasi Live (LK-06).
  static Future<StopLiveLocationAction?> showStopLiveLocationDialog({
    required BuildContext context,
  }) {
    return showConfirmation<StopLiveLocationAction>(
      context: context,
      barrierDismissible: true,
      icon: const Icon(
        SolarIconsOutline.stopCircle,
        color: MekaarColors.sosCoral,
      ),
      title: 'Hentikan Berbagi Lokasi Live?',
      message:
          'Berbagi lokasi akan dihentikan. Titik lokasi terakhir Anda tetap '
          'tersimpan di riwayat chat kecuali Anda memilih menghapus pesan '
          'lokasi ini untuk semua orang.',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: const Text('Batal'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.pop(context, StopLiveLocationAction.stopAndDelete),
          child: Text(
            'Hentikan & Hapus',
            style: TextStyle(color: MekaarColors.errorTextOf(context)),
          ),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, StopLiveLocationAction.stopOnly),
          child: const Text('Berhenti Saja'),
        ),
      ],
    );
  }

  /// Dialog mitigasi sentralisasi untuk mengarahkan pengguna ke Pengaturan HP saat izin lokasi ditolak permanen
  static Future<bool> showLocationPermissionRequiredDialog({
    required BuildContext context,
    String title = 'Izin Lokasi Diperlukan',
    String message =
        'Fitur Teman Sekitar membutuhkan akses lokasi untuk mendeteksi jarak kasar secara aman (nama & foto profil Anda tampil; posisi persis Anda tidak dibagikan). '
        'Karena izin sebelumnya dinonaktifkan di perangkat ini, silakan aktifkan izin lokasi di Pengaturan Aplikasi.',
    String confirmLabel = 'Buka Pengaturan',
    String cancelLabel = 'Nanti Saja',
  }) async {
    final confirmed = await showConfirmation<bool>(
      context: context,
      barrierDismissible: true,
      icon: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: MekaarColors.safeTextOf(context).withValues(alpha: 0.12),
          shape: BoxShape.circle,
        ),
        child: Icon(
          SolarIconsOutline.mapPointWave,
          color: MekaarColors.safeTextOf(context),
          size: 28,
        ),
      ),
      title: title,
      message: message,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            cancelLabel,
            style: TextStyle(
              color: MekaarColors.textSecondaryOf(context),
            ),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: MekaarColors.guardianTeal,
            foregroundColor: MekaarColors.textOnTeal,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel),
        ),
      ],
    );
    return confirmed ?? false;
  }

  /// Menampilkan dialog terpusat hapus kontak dengan pilihan eksplisit riwayat privat
  /// (`keep`, `selfOnly`, `bothSides`), menjaga grup & ruang Guardian aktif.
  static Future<ContactHistoryDeleteMode?> showDeleteContactConfirmation({
    required BuildContext context,
    required String title,
    String? contactName,
    bool isBulk = false,
    bool isActiveGuardian = false,
  }) {
    return showDialog<ContactHistoryDeleteMode>(
      context: context,
      barrierDismissible: true,
      builder: (_) => _MekaarDeleteContactDialog(
        title: title,
        contactName: contactName,
        isBulk: isBulk,
        isActiveGuardian: isActiveGuardian,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final accentColor = isDestructive
        ? MekaarColors.errorTextOf(context)
        : MekaarColors.accentTextOf(context);

    return AlertDialog(
      backgroundColor: colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MekaarRadius.lg),
      ),
      titlePadding: MekaarSpacing.dialog,
      contentPadding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.xl),
      actionsPadding: const EdgeInsets.fromLTRB(
        MekaarSpacing.lg,
        MekaarSpacing.md,
        MekaarSpacing.lg,
        MekaarSpacing.lg,
      ),
      title: Row(
        children: [
          icon ??
              Icon(
                isDestructive
                    ? MekaarIcons.warningAmberRounded
                    : MekaarIcons.infoOutline,
                color: accentColor,
              ),
          const SizedBox(width: MekaarSpacing.sm),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontWeight: FontWeight.w800,
                fontSize: 18,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
      content: customContent ??
          (message != null
              ? Text(
                  message!,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.45,
                    color: colorScheme.onSurfaceVariant,
                  ),
                )
              : null),
      actions: actions,
    );
  }
}

class _MekaarPasswordPromptDialog extends StatefulWidget {
  final String title;
  final String message;
  final String hintText;
  final String confirmLabel;
  final String cancelLabel;
  final bool isDestructive;

  const _MekaarPasswordPromptDialog({
    required this.title,
    required this.message,
    required this.hintText,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.isDestructive,
  });

  @override
  State<_MekaarPasswordPromptDialog> createState() =>
      _MekaarPasswordPromptDialogState();
}

class _MekaarPasswordPromptDialogState
    extends State<_MekaarPasswordPromptDialog> {
  late final TextEditingController _controller;
  bool _obscure = true;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _controller.text;
    if (raw.trim().isEmpty) {
      setState(() => _errorText = 'Kata sandi wajib diisi.');
      return;
    }
    Navigator.pop(context, raw);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return MekaarDialog(
      icon: Icon(
        MekaarIcons.lockOutline,
        color: widget.isDestructive ? colorScheme.error : colorScheme.primary,
      ),
      title: widget.title,
      isDestructive: widget.isDestructive,
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.message,
            style: TextStyle(
              fontSize: 14,
              height: 1.45,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: MekaarSpacing.md),
          TextField(
            controller: _controller,
            obscureText: _obscure,
            autofocus: true,
            decoration: InputDecoration(
              labelText: widget.hintText,
              errorText: _errorText,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(_obscure ? MekaarIcons.eye : MekaarIcons.eyeOff),
                tooltip: _obscure
                    ? 'Tampilkan kata sandi'
                    : 'Sembunyikan kata sandi',
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(widget.cancelLabel),
        ),
        FilledButton(
          style: widget.isDestructive
              ? FilledButton.styleFrom(
                  backgroundColor: MekaarColors.sosDeep,
                  foregroundColor: Colors.white,
                )
              : null,
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

class _MekaarTypedConfirmDialog extends StatefulWidget {
  final String title;
  final String message;
  final String requiredPhrase;
  final String confirmLabel;
  final String cancelLabel;
  final bool isDestructive;

  const _MekaarTypedConfirmDialog({
    required this.title,
    required this.message,
    required this.requiredPhrase,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.isDestructive,
  });

  @override
  State<_MekaarTypedConfirmDialog> createState() =>
      _MekaarTypedConfirmDialogState();
}

class _MekaarTypedConfirmDialogState
    extends State<_MekaarTypedConfirmDialog> {
  late final TextEditingController _controller;
  bool _matches = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _controller.addListener(_onChanged);
  }

  void _onChanged() {
    final nextMatches = _controller.text.trim() == widget.requiredPhrase;
    if (nextMatches != _matches) {
      setState(() => _matches = nextMatches);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return MekaarDialog(
      icon: Icon(
        MekaarIcons.warningAmberRounded,
        color: widget.isDestructive ? colorScheme.error : colorScheme.primary,
      ),
      title: widget.title,
      isDestructive: widget.isDestructive,
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.message,
            style: TextStyle(
              fontSize: 14,
              height: 1.45,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: MekaarSpacing.md),
          Text(
            'Ketik "${widget.requiredPhrase}" untuk melanjutkan:',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: MekaarSpacing.sm),
          TextField(
            controller: _controller,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              hintText: widget.requiredPhrase,
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) {
              if (_matches) {
                Navigator.pop(context, true);
              }
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(widget.cancelLabel),
        ),
        FilledButton(
          style: widget.isDestructive
              ? FilledButton.styleFrom(
                  backgroundColor: MekaarColors.sosDeep,
                  foregroundColor: Colors.white,
                )
              : null,
          onPressed: _matches ? () => Navigator.pop(context, true) : null,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

class _MekaarDeleteContactDialog extends StatefulWidget {
  final String title;
  final String? contactName;
  final bool isBulk;
  final bool isActiveGuardian;

  const _MekaarDeleteContactDialog({
    required this.title,
    this.contactName,
    required this.isBulk,
    required this.isActiveGuardian,
  });

  @override
  State<_MekaarDeleteContactDialog> createState() =>
      _MekaarDeleteContactDialogState();
}

class _MekaarDeleteContactDialogState
    extends State<_MekaarDeleteContactDialog> {
  bool _clearSelfHistory = true;
  bool _deleteBothSides = false;

  ContactHistoryDeleteMode get _selectedMode {
    if (!_clearSelfHistory) return ContactHistoryDeleteMode.keep;
    return _deleteBothSides
        ? ContactHistoryDeleteMode.bothSides
        : ContactHistoryDeleteMode.selfOnly;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final trimmedName = widget.contactName?.trim();
    final targetLabel = widget.isBulk
        ? 'mereka'
        : ((trimmedName != null && trimmedName.isNotEmpty)
            ? trimmedName
            : 'lawan');
    final guardianNote = widget.isActiveGuardian
        ? ' Ruang Guardian aktif tetap dipertahankan.'
        : ' Ruang Guardian yang masih aktif tetap dipertahankan.';

    return MekaarDialog(
      title: widget.title,
      isDestructive: true,
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Kontak dan undangan akan dihapus dari kedua daftar. '
            'Percakapan grup bersama tidak terpengaruh.$guardianNote',
            style: TextStyle(
              fontSize: 14,
              height: 1.45,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: MekaarSpacing.sm),
          CheckboxListTile(
            key: const Key('delete_contact_clear_self_checkbox'),
            value: _clearSelfHistory,
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            dense: true,
            activeColor: MekaarColors.sosDeep,
            title: Text(
              'Hapus riwayat obrolan privat di perangkat saya',
              style: TextStyle(
                fontSize: 13,
                color: colorScheme.onSurface,
              ),
            ),
            onChanged: (value) {
              setState(() {
                _clearSelfHistory = value ?? false;
                if (!_clearSelfHistory) {
                  _deleteBothSides = false;
                }
              });
            },
          ),
          CheckboxListTile(
            key: const Key('delete_contact_both_sides_checkbox'),
            value: _deleteBothSides,
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            dense: true,
            activeColor: MekaarColors.sosDeep,
            title: Text(
              'Hapus juga riwayat privat untuk $targetLabel',
              style: TextStyle(
                fontSize: 13,
                color: _clearSelfHistory
                    ? colorScheme.onSurface
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            subtitle: Text(
              'Permanen di kedua perangkat',
              style: TextStyle(
                fontSize: 12,
                color: _clearSelfHistory
                    ? MekaarColors.errorTextOf(context)
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            onChanged: _clearSelfHistory
                ? (value) {
                    setState(() {
                      _deleteBothSides = value ?? false;
                    });
                  }
                : null,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: const Text('Batal'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: MekaarColors.sosDeep,
            foregroundColor: Colors.white,
          ),
          onPressed: () => Navigator.pop(context, _selectedMode),
          child: Text(
            _clearSelfHistory ? 'Hapus Kontak & Chat' : 'Hapus Kontak',
          ),
        ),
      ],
    );
  }
}
