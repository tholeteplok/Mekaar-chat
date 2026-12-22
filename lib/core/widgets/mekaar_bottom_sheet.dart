import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';

/// MekaarBottomSheet — Bottom sheet terpusat bergaya MEKAAR.
///
/// Semua bottom sheet dalam aplikasi WAJIB menggunakan helper ini atau
/// [MekaarBottomSheet.show] agar tampilan drag-handle, radius, padding, dan
/// warna permukaan selalu konsisten.
class MekaarBottomSheet extends StatelessWidget {
  static const Key dragHandleKey = Key('mekaar_bottom_sheet_drag_handle');

  final Widget child;
  final String? title;
  final Widget? leading;
  final bool showDragHandle;
  final bool showCloseButton;
  final bool isScrollControlled;
  final EdgeInsetsGeometry? padding;
  final Color? backgroundColor;

  const MekaarBottomSheet({
    super.key,
    required this.child,
    this.title,
    this.leading,
    this.showDragHandle = true,
    this.showCloseButton = true,
    this.isScrollControlled = true,
    this.padding,
    this.backgroundColor,
  });

  /// Buka bottom sheet terpusat. Mengembalikan [T?] dari [Navigator.pop].
  ///
  /// [builder] menerima [BuildContext] dan mengembalikan konten sheet.
  /// [isScrollControlled] = true agar bottom sheet terdorong mulus saat keyboard aktif.
  static Future<T?> show<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    String? title,
    Widget? leading,
    bool showDragHandle = true,
    bool? showCloseButton,
    bool isScrollControlled = true,
    bool isDismissible = true,
    bool enableDrag = true,
    EdgeInsetsGeometry? padding,
    Color? backgroundColor,
    ShapeBorder? shape,
  }) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      isDismissible: isDismissible,
      enableDrag: enableDrag,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final built = builder(ctx);
        if (built is MekaarBottomSheet) return built;
        return MekaarBottomSheet(
          title: title,
          leading: leading,
          showDragHandle: showDragHandle,
          showCloseButton: showCloseButton ?? isDismissible,
          isScrollControlled: isScrollControlled,
          padding: padding,
          backgroundColor: backgroundColor,
          child: built,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final effectiveBg = backgroundColor ?? MekaarColors.surfaceOf(context);

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Material(
        color: effectiveBg,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(MekaarRadius.xl),
        ),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: double.infinity,
          child: SafeArea(
          top: false,
          child: Padding(
            padding: padding ??
                const EdgeInsets.fromLTRB(
                  MekaarSpacing.xl,
                  MekaarSpacing.md,
                  MekaarSpacing.xl,
                  MekaarSpacing.xl,
                ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Drag handle terpusat di dalam container
                if (showDragHandle) ...[
                  Center(
                    child: Container(
                      key: dragHandleKey,
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white24
                            : MekaarColors.border,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                // Header (atau tombol tutup 48dp meskipun sheet tanpa judul)
                if (title != null || leading != null || showCloseButton) ...[
                  Row(
                    children: [
                      if (leading != null) ...[
                        leading!,
                        const SizedBox(width: MekaarSpacing.sm),
                      ],
                      if (title != null || leading != null)
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              title ?? '',
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        )
                      else
                        const Spacer(),
                      if (showCloseButton)
                        IconButton(
                          icon: Icon(
                            MekaarIcons.close,
                            size: 20,
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                          tooltip: 'Tutup',
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                    ],
                  ),
                  const SizedBox(height: MekaarSpacing.md),
                ],
                // Konten sheet
                Flexible(
                  child: SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    child: child,
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
    );
  }
}
