import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';

/// Dua varian perataan resmi header [MekaarBottomSheet].
enum MekaarSheetHeaderAlignment {
  /// Judul & subjudul rata kiri di samping chip ikon / [MekaarBottomSheet.leading].
  start,

  /// Judul & subjudul rata tengah dengan tombol tutup tetap di kanan sebaris.
  center,
}

/// MekaarBottomSheet — Bottom sheet terpusat bergaya MEKAAR.
///
/// Semua bottom sheet dalam aplikasi WAJIB menggunakan helper ini atau
/// [MekaarBottomSheet.show] agar tampilan drag-handle, radius, padding, dan
/// warna permukaan selalu konsisten.
class MekaarBottomSheet extends StatelessWidget {
  static const Key dragHandleKey = Key('mekaar_bottom_sheet_drag_handle');
  static const Key headerKey = Key('mekaar_bottom_sheet_header');
  static const Key headerDividerKey = Key('mekaar_bottom_sheet_header_divider');
  static const Key headerIconChipKey =
      Key('mekaar_bottom_sheet_header_icon_chip');
  static const Key closeButtonKey = Key('mekaar_bottom_sheet_close_button');

  final Widget child;
  final String? title;
  final String? subtitle;
  final IconData? icon;
  final Color? iconColor;
  final Widget? badge;
  final Widget? leading;
  final MekaarSheetHeaderAlignment headerAlignment;
  final bool showDragHandle;
  final bool showCloseButton;
  final bool isScrollControlled;
  final bool scrollableBody;
  final ValueListenable<bool>? dismissLockedListenable;
  final EdgeInsetsGeometry? padding;
  final Color? backgroundColor;

  const MekaarBottomSheet({
    super.key,
    required this.child,
    this.title,
    this.subtitle,
    this.icon,
    this.iconColor,
    this.badge,
    this.leading,
    this.headerAlignment = MekaarSheetHeaderAlignment.center,
    this.showDragHandle = true,
    this.showCloseButton = true,
    this.isScrollControlled = true,
    this.scrollableBody = true,
    this.dismissLockedListenable,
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
    String? subtitle,
    IconData? icon,
    Color? iconColor,
    Widget? badge,
    Widget? leading,
    MekaarSheetHeaderAlignment headerAlignment =
        MekaarSheetHeaderAlignment.center,
    bool showDragHandle = true,
    bool? showCloseButton,
    bool isScrollControlled = true,
    bool isDismissible = true,
    bool enableDrag = true,
    bool scrollableBody = true,
    ValueListenable<bool>? dismissLockedListenable,
    EdgeInsetsGeometry? padding,
    Color? backgroundColor,
    ShapeBorder? shape,
    bool rawSheet = false,
  }) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      isDismissible: isDismissible,
      enableDrag: enableDrag,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final built = builder(ctx);
        if (rawSheet || built is MekaarBottomSheet) return built;
        return MekaarBottomSheet(
          title: title,
          subtitle: subtitle,
          icon: icon,
          iconColor: iconColor,
          badge: badge,
          leading: leading,
          headerAlignment: headerAlignment,
          showDragHandle: showDragHandle,
          showCloseButton: showCloseButton ?? isDismissible,
          isScrollControlled: isScrollControlled,
          scrollableBody: scrollableBody,
          dismissLockedListenable: dismissLockedListenable,
          padding: padding,
          backgroundColor: backgroundColor,
          child: built,
        );
      },
    );
  }

  bool get _hasTitle => title != null && title!.isNotEmpty;

  bool get _hasSubtitle => subtitle != null && subtitle!.isNotEmpty;

  bool get _hasHeaderContent =>
      _hasTitle || _hasSubtitle || icon != null || leading != null;

  Widget _buildIconChip(BuildContext context) {
    final accent = iconColor ?? MekaarColors.blue;
    return Container(
      key: headerIconChipKey,
      padding: const EdgeInsets.all(MekaarRadius.sub),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(MekaarRadius.base),
      ),
      child: Icon(
        icon,
        size: MekaarSizes.iconMd,
        color: accent,
      ),
    );
  }

  Widget _buildTitleBlock(BuildContext context) {
    final isCentered = headerAlignment == MekaarSheetHeaderAlignment.center;
    final titleStyle = MekaarTypography.headingSM.copyWith(
      color: MekaarColors.textPrimaryOf(context),
    );
    final subtitleStyle = MekaarTypography.bodySM.copyWith(
      color: MekaarColors.textSecondaryOf(context),
    );

    final titleWidget = _hasTitle
        ? Semantics(
            header: true,
            child: badge == null
                ? Text(
                    title!,
                    textAlign: isCentered ? TextAlign.center : TextAlign.start,
                    style: titleStyle,
                  )
                : Wrap(
                    alignment:
                        isCentered ? WrapAlignment.center : WrapAlignment.start,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: MekaarSpacing.sm,
                    runSpacing: MekaarSpacing.xs,
                    children: [
                      Text(
                        title!,
                        textAlign:
                            isCentered ? TextAlign.center : TextAlign.start,
                        style: titleStyle,
                      ),
                      badge!,
                    ],
                  ),
          )
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment:
          isCentered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [
        ?titleWidget,
        if (_hasSubtitle) ...[
          if (titleWidget != null) const SizedBox(height: MekaarSpacing.xxs),
          Text(
            subtitle!,
            textAlign: isCentered ? TextAlign.center : TextAlign.start,
            style: subtitleStyle,
          ),
        ],
      ],
    );
  }

  Widget _buildCloseButton(BuildContext context) {
    Widget buildButton(BuildContext ctx, bool locked) {
      return IconButton(
        key: closeButtonKey,
        icon: Icon(
          MekaarIcons.close,
          size: MekaarSizes.iconMd,
          color: locked
              ? MekaarColors.textMutedOf(ctx)
              : MekaarColors.textSecondaryOf(ctx),
        ),
        tooltip: 'Tutup',
        constraints: const BoxConstraints(
          minWidth: MekaarSizes.touchTargetMin,
          minHeight: MekaarSizes.touchTargetMin,
        ),
        onPressed: locked ? null : () => Navigator.of(ctx).maybePop(),
      );
    }

    if (dismissLockedListenable == null) {
      return buildButton(context, false);
    }
    return ValueListenableBuilder<bool>(
      valueListenable: dismissLockedListenable!,
      builder: (ctx, locked, _) => buildButton(ctx, locked),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final isCentered = headerAlignment == MekaarSheetHeaderAlignment.center;

    if (!_hasHeaderContent) {
      return Row(
        key: headerKey,
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          if (showCloseButton) _buildCloseButton(context),
        ],
      );
    }

    if (isCentered) {
      return Row(
        key: headerKey,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (showCloseButton)
            const SizedBox(width: MekaarSizes.touchTargetMin),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (leading != null) ...[
                  leading!,
                  const SizedBox(height: MekaarSpacing.xs),
                ] else if (icon != null) ...[
                  _buildIconChip(context),
                  const SizedBox(height: MekaarSpacing.xs),
                ],
                _buildTitleBlock(context),
              ],
            ),
          ),
          if (showCloseButton) _buildCloseButton(context),
        ],
      );
    }

    return Row(
      key: headerKey,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (leading != null) ...[
          leading!,
          const SizedBox(width: MekaarSpacing.md),
        ] else if (icon != null) ...[
          _buildIconChip(context),
          const SizedBox(width: MekaarSpacing.md),
        ],
        Expanded(child: _buildTitleBlock(context)),
        if (showCloseButton) ...[
          const SizedBox(width: MekaarSpacing.xs),
          _buildCloseButton(context),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final effectiveBg = backgroundColor ?? MekaarColors.surfaceOf(context);
    final isDark = MekaarColors.isDarkContext(context);

    final sheetBody = Padding(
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
                        height: MekaarSpacing.xs,
                        decoration: BoxDecoration(
                          color: isDark ? Colors.white24 : MekaarColors.border,
                          borderRadius: BorderRadius.circular(MekaarRadius.xxs),
                        ),
                      ),
                    ),
                    const SizedBox(height: MekaarSpacing.md),
                  ],
                  // Header satu baris (atau hanya tombol tutup 48dp tanpa baris kosong)
                  if (_hasHeaderContent || showCloseButton) ...[
                    _buildHeader(context),
                    if (_hasTitle) ...[
                      const SizedBox(height: MekaarSpacing.sm),
                      Divider(
                        key: headerDividerKey,
                        height: 1,
                        thickness: 1,
                        color: MekaarColors.dividerOf(context)
                            .withValues(alpha: 0.5),
                      ),
                      const SizedBox(height: MekaarSpacing.md),
                    ] else if (_hasHeaderContent) ...[
                      const SizedBox(height: MekaarSpacing.md),
                    ],
                  ],
                  // Konten sheet
                  Flexible(
                    child: scrollableBody
                        ? SingleChildScrollView(
                            physics: const ClampingScrollPhysics(),
                            child: child,
                          )
                        : child,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (dismissLockedListenable == null) {
      return sheetBody;
    }

    return ValueListenableBuilder<bool>(
      valueListenable: dismissLockedListenable!,
      builder: (ctx, locked, body) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragStart: locked ? (_) {} : null,
        onVerticalDragUpdate: locked ? (_) {} : null,
        onVerticalDragEnd: locked ? (_) {} : null,
        child: body,
      ),
      child: sheetBody,
    );
  }
}
