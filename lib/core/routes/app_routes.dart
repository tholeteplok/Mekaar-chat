import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mekaar_chat/features/auth/screens/forgot_password_screen.dart';
import 'package:mekaar_chat/features/auth/screens/new_password_screen.dart';
import 'package:mekaar_chat/features/auth/screens/set_username_screen.dart';
import 'package:mekaar_chat/features/auth/screens/login_screen.dart';
import 'package:mekaar_chat/features/auth/screens/onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/screens/welcome_animation_screen.dart';
import 'package:mekaar_chat/features/auth/screens/pin_screen.dart';
import 'package:mekaar_chat/features/auth/screens/guest_pin_setup_gate_screen.dart';
import 'package:mekaar_chat/features/auth/screens/new_device_onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/screens/splash_screen.dart';
import 'package:mekaar_chat/features/auth/screens/account_suspended_screen.dart';
import 'package:mekaar_chat/features/chat/screens/main_navigation_screen.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/screens/emoji_store_screen.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_list_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/add_guardian_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_detail_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/swap_guardian_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_tracking_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/sos_viewer_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/qr_invite_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/qr_scan_screen.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/features/settings/screens/settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/theme_settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/chat_theme_settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/security_logs_screen.dart';
import 'package:mekaar_chat/features/settings/screens/pin_management_screen.dart';
import 'package:mekaar_chat/features/settings/screens/profile_screen.dart';
import 'package:mekaar_chat/features/settings/screens/sound_picker_screen.dart';
import 'package:mekaar_chat/features/settings/screens/blocked_list_screen.dart';
import 'package:mekaar_chat/features/settings/screens/two_factor_setup_screen.dart';
import 'package:mekaar_chat/features/settings/screens/trip_list_screen.dart';
import 'package:mekaar_chat/features/settings/screens/add_trip_screen.dart';
import 'package:mekaar_chat/features/settings/screens/trip_arrival_confirm_screen.dart';
import 'package:mekaar_chat/features/settings/screens/about_mekaar_screen.dart';
import 'package:mekaar_chat/features/settings/screens/connected_devices_screen.dart';
import 'package:mekaar_chat/features/map/screens/location_picker_screen.dart';
import 'package:mekaar_chat/features/auth/screens/two_factor_screen.dart';
import 'package:mekaar_chat/features/sos/screens/sos_active_screen.dart';
import 'package:mekaar_chat/features/sos/screens/sos_drill_screen.dart';
import 'package:mekaar_chat/features/sos/screens/video_emergency_screen.dart';
import 'package:mekaar_chat/features/map/screens/location_map_screen.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/screens/my_qr_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_qr_scan_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_settings_screen.dart';
import 'package:mekaar_chat/features/chat/screens/new_chat_screen.dart';
import 'package:mekaar_chat/features/chat/screens/create_group_select_members_screen.dart';
import 'package:mekaar_chat/features/chat/screens/create_group_details_screen.dart';
import 'package:mekaar_chat/features/chat/screens/group_details_screen.dart';
import 'package:mekaar_chat/features/chat/screens/vault_screen.dart';
import 'package:mekaar_chat/features/chat/screens/archived_chats_screen.dart';
import 'package:mekaar_chat/features/chat/screens/message_search_screen.dart';
import 'package:mekaar_chat/features/chat/screens/whats_new_timeline_screen.dart';
import 'package:mekaar_chat/features/chat/screens/whats_new_contact_detail_screen.dart';
import 'package:mekaar_chat/features/settings/screens/diagnostics_settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/storage_settings_screen.dart';
import '../constants/motion.dart';

/// MekaarPageRoute — Transisi halaman terpusat.
///
/// Semua navigasi antar layar memakai route ini agar animasi transisi
/// (fade + slide + scale, [MekaarMotion.bounce]) selalu konsisten
/// dan menghormati [MediaQuery.disableAnimationsOf].
class MekaarPageRoute extends PageRouteBuilder {
  MekaarPageRoute({required WidgetBuilder builder, super.settings})
    : super(
        pageBuilder: (context, animation, secondaryAnimation) =>
            builder(context),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          if (MediaQuery.disableAnimationsOf(context)) return child;
          final curved = CurvedAnimation(
            parent: animation,
            curve: MekaarMotion.bounce,
          );
          final reverse = CurvedAnimation(
            parent: animation,
            curve: MekaarMotion.standard,
            reverseCurve: MekaarMotion.standard,
          );
          return AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              final isForward = animation.status == AnimationStatus.forward;
              final t = isForward ? curved.value : reverse.value;
              return Opacity(
                opacity: t.clamp(0.0, 1.0),
                child: Transform.translate(
                  offset: Offset(0, 20 * (1 - t)),
                  child: Transform.scale(scale: 0.96 + 0.04 * t, child: child),
                ),
              );
            },
            child: child,
          );
        },
        transitionDuration: MekaarMotion.normal,
        reverseTransitionDuration: MekaarMotion.fast,
      );
}

class AppRoutes {
  static const String splash = '/';
  static const String onboarding = '/onboarding';
  static const String welcomeAnimation = '/welcome-animation';
  static const String login = '/login';
  static const String setUsername = '/set-username';
  static const String pin = '/pin';
  static const String guestPinSetupGate = '/guest-pin-setup-gate';
  static const String newDeviceOnboarding = '/new-device-onboarding';
  static const String home = '/home';
  static const String chat = '/chat';
  static const String guardian = '/guardian';
  static const String guardianAdd = '/guardian/add';
  static const String guardianQrInvite = '/guardian/qr';
  static const String guardianQrScan = '/guardian/qr-scan';
  static const String guardianDetail = '/guardian/detail';
  static const String guardianSwap = '/guardian/swap';
  static const String guardianTracking = '/guardian/tracking';
  static const String settings = '/settings';
  static const String themeSettings = '/settings/theme';
  static const String chatThemeSettings = '/settings/theme/chat';
  static const String soundPicker = '/settings/sound';
  static const String logs = '/logs';
  static const String profile = '/profile';
  static const String blockedList = '/settings/blocked';
  static const String tripList = '/settings/trips';
  static const String addTrip = '/settings/trips/add';
  static const String tripArrivalConfirm = '/settings/trips/confirm';
  static const String twoFactorSetup = '/settings/2fa/setup';
  static const String twoFactor = '/auth/2fa';
  static const String forgotPassword = '/auth/forgot-password';
  static const String newPassword = '/auth/new-password';
  static const String sosActive = '/sos/active';
  static const String sosViewer = '/sos/viewer';
  static const String sosVideo = '/sos/video';
  static const String sosDrill = '/sos/drill';
  static const String map = '/map';
  static const String mapPicker = '/map/picker';
  static const String call = '/call';
  static const String newChat = '/chat/new';
  static const String contactQrScan = '/chat/qr-scan';
  static const String myQr = '/chat/my-qr';
  static const String emojiStore = '/chat/emoji-store';
  static const String contactSettings = '/chat/settings';
  static const String createGroupSelectMembers = '/chat/group/select-members';
  static const String createGroupDetails = '/chat/group/details';
  static const String groupDetails = '/chat/group/info';
  static const String accountSuspended = '/auth/account-suspended';
  static const String chatRequests = '/chat/requests';
  static const String about = '/settings/about';
  static const String connectedDevices = '/settings/devices';
  static const String vault = '/chat/vault';
  static const String archivedChats = '/chat/archived';
  static const String messageSearch = '/chat/search';
  static const String pinManagement = '/settings/pin-management';
  static const String storageSettings = '/settings/storage';
  static const String diagnosticsSettings = '/settings/diagnostics';
  static const String whatsNewTimeline = '/whats-new';
  static const String whatsNewDetail = '/whats-new/detail';

  static Route<dynamic> generateRoute(RouteSettings settings) {
    switch (settings.name) {
      case AppRoutes.vault:
        return MekaarPageRoute(builder: (_) => const VaultScreen());

      case AppRoutes.whatsNewTimeline:
        return MekaarPageRoute(builder: (_) => const WhatsNewTimelineScreen());

      case AppRoutes.whatsNewDetail:
        return MekaarPageRoute(
          builder: (_) => const WhatsNewContactDetailScreen(),
        );

      case AppRoutes.archivedChats:
        return MekaarPageRoute(builder: (_) => const ArchivedChatsScreen());

      case AppRoutes.messageSearch:
        return MekaarPageRoute(builder: (_) => const MessageSearchScreen());

      case AppRoutes.chatRequests:
        return MekaarPageRoute(builder: (_) => const ChatRequestsScreen());
      case AppRoutes.accountSuspended:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        return MekaarPageRoute(
          builder: (_) => AccountSuspendedScreen(
            reason: args['reason'] as String?,
            suspendedAt: args['suspendedAt'] as String?,
            userId: args['userId'] as String?,
            email: args['email'] as String?,
            isGoogleOnly: args['isGoogleOnly'] as bool? ?? false,
            serverHasPin: args['serverHasPin'] as bool?,
            serverHasPinIsFresh: args['serverHasPinIsFresh'] as bool? ?? false,
          ),
        );
      case AppRoutes.splash:
        return MekaarPageRoute(
          settings: settings,
          builder: (_) => const SplashScreen(),
        );

      case AppRoutes.onboarding:
        return MekaarPageRoute(builder: (_) => const OnboardingScreen());

      case AppRoutes.welcomeAnimation:
        return MekaarPageRoute(builder: (_) => const WelcomeAnimationScreen());

      case AppRoutes.login:
        return MekaarPageRoute(builder: (_) => const LoginScreen());

      case AppRoutes.setUsername:
        return MekaarPageRoute(builder: (_) => const SetUsernameScreen());

      case AppRoutes.pin:
        final isSetup = settings.arguments as bool? ?? false;
        return MekaarPageRoute(
          settings: settings,
          builder: (_) => PinScreen(isSetup: isSetup),
        );

      case AppRoutes.guestPinSetupGate:
        return MekaarPageRoute(builder: (_) => const GuestPinSetupGateScreen());

      case AppRoutes.newDeviceOnboarding:
        return MekaarPageRoute(
          settings: settings,
          builder: (_) => NewDeviceOnboardingScreen(
            manualChoice: settings.arguments == true,
          ),
        );

      case AppRoutes.home:
        return MekaarPageRoute(
          settings: settings,
          builder: (_) => const MainNavigationScreen(),
        );

      case AppRoutes.chat:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final rawChatName = args['chatName'] as String?;
        final rawAvatar = args['chatAvatar'] as String?;
        final chatName = (rawChatName != null && rawChatName.isNotEmpty)
            ? rawChatName
            : 'Percakapan';
        final chatAvatar = (rawAvatar != null && rawAvatar.isNotEmpty)
            ? rawAvatar
            : (chatName.isNotEmpty ? chatName[0].toUpperCase() : '💬');

        return MekaarPageRoute(
          builder: (_) => ChatScreen(
            chatId: args['chatId'] as String? ?? '',
            chatName: chatName,
            chatAvatar: chatAvatar,
            chatAvatarUrl: args['chatAvatarUrl'] as String?,
            isGuardian: args['isGuardian'] as bool? ?? false,
            isGroup: args['isGroup'] as bool? ?? false,
            otherUserId: args['otherUserId'] as String?,
            initialSharedText: args['initialSharedText'] as String?,
            initialSharedFiles: (args['initialSharedFiles'] as List?)
                ?.cast<String>(),
            jumpToMessageId: args['jumpToMessageId'] as String?,
            initialLastReadAt: args['initialLastReadAt'] as DateTime?,
          ),
        );

      case AppRoutes.call:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        return PageRouteBuilder<void>(
          settings: settings,
          opaque: false,
          barrierColor: Colors.transparent,
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, _, _) => _ActiveCallLauncherPage(args: args),
        );

      case AppRoutes.guardian:
        return MekaarPageRoute(builder: (_) => const GuardianListScreen());

      case AppRoutes.guardianAdd:
        return MekaarPageRoute(builder: (_) => const AddGuardianScreen());

      case AppRoutes.guardianQrInvite:
        return MekaarPageRoute(builder: (_) => const QrInviteScreen());

      case AppRoutes.guardianQrScan:
        return MekaarPageRoute(builder: (_) => const QrScanScreen());

      case AppRoutes.guardianDetail:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final g = args['guardian'] as Guardian;
        return MekaarPageRoute(
          builder: (_) => GuardianDetailScreen(guardian: g),
        );

      case AppRoutes.guardianSwap:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final g = args['guardian'] as Guardian;
        return MekaarPageRoute(builder: (_) => SwapGuardianScreen(guardian: g));

      case AppRoutes.guardianTracking:
        return MekaarPageRoute(builder: (_) => const GuardianTrackingScreen());

      case AppRoutes.settings:
        return MekaarPageRoute(builder: (_) => const SettingsScreen());

      case AppRoutes.themeSettings:
        return MekaarPageRoute(builder: (_) => const ThemeSettingsScreen());

      case AppRoutes.emojiStore:
        return MekaarPageRoute(builder: (_) => const EmojiStoreScreen());
      case AppRoutes.chatThemeSettings:
        return MekaarPageRoute(builder: (_) => const ChatThemeSettingsScreen());

      case AppRoutes.pinManagement:
        return MekaarPageRoute(builder: (_) => const PinManagementScreen());

      case AppRoutes.logs:
        return MekaarPageRoute(builder: (_) => const SecurityLogsScreen());

      case AppRoutes.profile:
        return MekaarPageRoute(builder: (_) => const ProfileScreen());

      case AppRoutes.soundPicker:
        return MekaarPageRoute(builder: (_) => const SoundPickerScreen());
      case AppRoutes.about:
        return MekaarPageRoute(builder: (_) => const AboutMekaarScreen());
      case AppRoutes.connectedDevices:
        return MekaarPageRoute(builder: (_) => const ConnectedDevicesScreen());
      case AppRoutes.blockedList:
        return MekaarPageRoute(builder: (_) => const BlockedListScreen());
      case AppRoutes.tripList:
        return MekaarPageRoute(builder: (_) => const TripListScreen());
      case AppRoutes.addTrip:
        return MekaarPageRoute(builder: (_) => const AddTripScreen());
      case AppRoutes.tripArrivalConfirm:
        final tripId =
            (settings.arguments as Map<String, dynamic>?)?['tripId']
                as String? ??
            '';
        return MekaarPageRoute(
          builder: (_) => TripArrivalConfirmScreen(tripId: tripId),
        );
      case AppRoutes.mapPicker:
        final radius = settings.arguments as int? ?? 150;
        return MekaarPageRoute(
          builder: (_) => LocationPickerScreen(radiusMeters: radius),
        );
      case AppRoutes.twoFactorSetup:
        return MekaarPageRoute(builder: (_) => const TwoFactorSetupScreen());
      case AppRoutes.twoFactor:
        final secret = settings.arguments as String? ?? '';
        return MekaarPageRoute(
          builder: (_) => TwoFactorScreen(twoFaSecret: secret),
        );

      case AppRoutes.forgotPassword:
        return MekaarPageRoute(builder: (_) => const ForgotPasswordScreen());

      case AppRoutes.newPassword:
        return MekaarPageRoute(builder: (_) => const NewPasswordScreen());

      case AppRoutes.sosActive:
        return MekaarPageRoute(builder: (_) => const SOSActiveScreen());

      case AppRoutes.sosViewer:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        return MekaarPageRoute(
          builder: (_) => SOSViewerScreen(
            sessionId: args['sessionId'] as String? ?? '',
            userId: args['userId'] as String?,
            userName: args['userName'] as String?,
            initialMessage: args['message'] as String?,
          ),
        );

      case AppRoutes.sosVideo:
        return MekaarPageRoute(builder: (_) => const VideoEmergencyScreen());

      case AppRoutes.sosDrill:
        return MekaarPageRoute(builder: (_) => const SosDrillScreen());

      case AppRoutes.map:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final rawLat = args['latitude'] ?? args['lat'];
        final rawLon = args['longitude'] ?? args['lon'];
        final lat = (rawLat is num)
            ? rawLat.toDouble()
            : double.tryParse(rawLat?.toString() ?? '') ?? 0.0;
        final lon = (rawLon is num)
            ? rawLon.toDouble()
            : double.tryParse(rawLon?.toString() ?? '') ?? 0.0;
        final locationName = (args['locationName'] ?? args['title']) as String?;
        DateTime? lastUpdatedAtUtc;
        final rawUpdated = args['lastUpdatedAtUtc'];
        if (rawUpdated is DateTime) {
          lastUpdatedAtUtc = rawUpdated.toUtc();
        } else if (rawUpdated is String && rawUpdated.isNotEmpty) {
          lastUpdatedAtUtc = DateTime.tryParse(rawUpdated)?.toUtc();
        }
        return MekaarPageRoute(
          builder: (_) => LocationMapScreen(
            latitude: lat,
            longitude: lon,
            locationName: locationName,
            roomId: args['roomId'] as String?,
            messageId: args['messageId'] as String?,
            isLive: args['isLive'] == true,
            isMe: args['isMe'] == true,
            senderName: args['senderName'] as String?,
            lastUpdatedAtUtc: lastUpdatedAtUtc,
          ),
        );

      case AppRoutes.contactSettings:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        return MekaarPageRoute(
          builder: (_) => ContactSettingsScreen(
            roomId: args['roomId'],
            chatName: args['chatName'],
            chatAvatar: args['chatAvatar'],
            otherUserId: args['otherUserId'],
            isGuardian: args['isGuardian'] ?? false,
          ),
        );

      case AppRoutes.createGroupSelectMembers:
        return MekaarPageRoute(
          builder: (_) => const CreateGroupSelectMembersScreen(),
        );

      case AppRoutes.createGroupDetails:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final ids = (args['selectedUserIds'] as List?)?.cast<String>() ?? [];
        final profiles =
            (args['selectedUserProfiles'] as List?)
                ?.cast<Map<String, dynamic>>() ??
            [];
        return MekaarPageRoute(
          builder: (_) => CreateGroupDetailsScreen(
            selectedUserIds: ids,
            selectedUserProfiles: profiles,
          ),
        );

      case AppRoutes.groupDetails:
        final args = settings.arguments as Map<String, dynamic>? ?? {};
        final roomId = args['roomId'] as String? ?? '';
        final name = args['groupName'] as String? ?? 'Detail Grup';
        final avatarUrl = args['groupAvatarUrl'] as String?;
        return MekaarPageRoute(
          builder: (_) => GroupDetailsScreen(
            roomId: roomId,
            groupName: name,
            groupAvatarUrl: avatarUrl,
          ),
        );

      case AppRoutes.newChat:
        return MekaarPageRoute(builder: (_) => const NewChatScreen());

      case AppRoutes.contactQrScan:
        return MekaarPageRoute(builder: (_) => const ContactQrScanScreen());

      case AppRoutes.myQr:
        return MekaarPageRoute(builder: (_) => const MyQrScreen());

      case AppRoutes.storageSettings:
        return MekaarPageRoute(builder: (_) => const StorageSettingsScreen());

      case AppRoutes.diagnosticsSettings:
        return MekaarPageRoute(
          builder: (_) => const DiagnosticsSettingsScreen(),
        );

      default:
        return MekaarPageRoute(
          builder: (_) => Scaffold(
            body: Center(child: Text('Route not found: ${settings.name}')),
          ),
        );
    }
  }
}

/// Rute peluncur transparan untuk memulai/memaksimalkan sesi panggilan di
/// [ActiveCallOverlay] tanpa mengganti/menumpuk halaman pada Navigator utama.
class _ActiveCallLauncherPage extends ConsumerStatefulWidget {
  const _ActiveCallLauncherPage({required this.args});

  final Map<String, dynamic> args;

  @override
  ConsumerState<_ActiveCallLauncherPage> createState() =>
      _ActiveCallLauncherPageState();
}

class _ActiveCallLauncherPageState
    extends ConsumerState<_ActiveCallLauncherPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final args = widget.args;
      final callId = args['callId'] as String?;
      final roomId = args['roomId'] as String? ?? '';
      // Fail-closed: rute tanpa argumen status vault dianggap UNKNOWN (masked).
      final isVaultStatusKnown = args['isVaultStatusKnown'] as bool? ?? false;
      final isRoomOrPeerVaulted = args['isRoomOrPeerVaulted'] as bool? ?? true;
      final isVaultUnlockedForMaster =
          args['isVaultUnlockedForMaster'] as bool? ?? false;
      // Fail-closed: bila status Guest/app-lock gagal dibaca, anggap terbatas (true).
      bool isGuest = true;
      bool isLocked = true;
      try {
        isGuest = ref.read(authProvider).isGuestActive;
      } catch (_) {
        isGuest = true;
      }
      try {
        isLocked = ref.read(autoLockControllerProvider).isLockScreenActive;
      } catch (_) {
        isLocked = true;
      }
      final resolved = CallDisplayIdentityResolver.resolve(
        surface: CallDisplaySurface.ongoing,
        rawDisplayName: args['chatName'] as String?,
        isGuestOrDecoy: isGuest,
        isAppLocked: isLocked,
        isVaultStatusKnown: isVaultStatusKnown,
        isRoomOrPeerVaulted: isRoomOrPeerVaulted,
        isVaultUnlockedForMaster: isVaultUnlockedForMaster,
      );
      final isVaultMasked = resolved.isMasked;
      final safeChatName = resolved.displayName;
      ref
          .read(activeCallOverlayProvider.notifier)
          .startSession(
            ActiveCallSession(
              callId: callId,
              roomId: roomId,
              chatName: safeChatName,
              callerId: args['callerId'] as String? ?? '',
              receiverId: args['receiverId'] as String? ?? '',
              isCaller: args['isCaller'] as bool? ?? false,
              callType: args['callType'] as String? ?? 'voice',
              sessionKey:
                  '${callId ?? roomId}_${DateTime.now().microsecondsSinceEpoch}',
              peerId: args['peerId'] as String?,
              isVaultStatusKnown: isVaultStatusKnown,
              isRoomOrPeerVaulted: isRoomOrPeerVaulted,
              isVaultUnlockedForMaster: isVaultUnlockedForMaster,
              isVaultMasked: isVaultMasked,
              isGuestOrDecoy: isGuest,
              isAppLocked: isLocked,
              seenIncomingAuthEnvelope:
                  args['seenAuthEnvelope'] as bool? ?? false,
              ownerId: args['ownerId'] as String?,
            ),
          );
      final nav = Navigator.of(context);
      if (nav.canPop()) {
        nav.pop();
      } else {
        nav.pushReplacementNamed(AppRoutes.home);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return const SizedBox.shrink();
  }
}
