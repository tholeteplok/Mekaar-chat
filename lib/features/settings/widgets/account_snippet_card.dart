import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/avatar.dart';
import '../../auth/providers/auth_provider.dart';

/// Cuplikan profil singkat untuk section Akun di halaman Pengaturan.
///
/// Menampilkan: avatar + nama + email (read-only).
/// Tap kartu → buka [ProfileScreen] yang lengkap.
///
/// Tidak menduplikasi form edit atau logika lengkap [ProfileScreen].
class AccountSnippetCard extends ConsumerWidget {
  const AccountSnippetCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authState = ref.watch(authProvider);
    final profile = authState.profile;
    final user = authState.user;

    final displayName = ProfileNameResolver.resolve(
      displayName: profile?.displayName,
      fullName: profile?.fullName,
      username: profile?.username,
      fallback: 'Pengguna',
    );
    final username = profile?.username;
    final handleText = (username != null && username.isNotEmpty)
        ? '@$username'
        : (user?.email?.isNotEmpty == true
            ? user!.email!
            : 'Info Profil & Akun');

    return InkWell(
      onTap: () {
        Navigator.pushNamed(context, AppRoutes.profile);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        child: Row(
          children: [
            // Avatar
            Avatar(
              initial: displayName,
              imageUrl: profile?.avatarUrl,
              size: 56,
            ),
            const SizedBox(width: 14),
            // Nama & @username
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    displayName,
                    style: MekaarTypography.bodyMD.copyWith(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: MekaarColors.textPrimaryOf(context),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    handleText,
                    style: MekaarTypography.subtitle.copyWith(
                      fontSize: 13,
                      color: MekaarColors.textSecondaryOf(context),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: Icon(
                SolarIconsOutline.qrCode,
                size: 22,
                color: MekaarColors.primaryOf(context),
              ),
              tooltip: MekaarCopy.myQrTooltip,
              onPressed: () {
                Navigator.pushNamed(context, AppRoutes.myQr);
              },
            ),
            // Chevron arrow
            Icon(
              SolarIconsOutline.altArrowRight,
              size: 18,
              color: MekaarColors.textMutedOf(context),
            ),
          ],
        ),
      ),
    );
  }
}
