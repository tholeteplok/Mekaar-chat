import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:logger/logger.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/routes/app_routes.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/alarm_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/utils/call_ownership_coordinator.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';
import 'package:mekaar_chat/data/repositories/trip_repository.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_request_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/private_vault_dialogs.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mekaar_chat/data/services/aegis_shredder_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/video_playback_lifecycle_service.dart';
import 'package:google_fonts/google_fonts.dart';
import 'app.dart';

final logger = Logger();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Aktifkan runtime fetching Google Fonts untuk font tema obrolan kustom.
  // Seluruh font inti sistem (Plus Jakarta Sans, Space Grotesk, Baloo 2) tetap
  // disuplai langsung dari assets lokal secara offline & 0ms.
  GoogleFonts.config.allowRuntimeFetching = true;

  // Aktifkan Android Photo Picker bawaan OS (Galeri visual foto & video modern)
  final imagePickerPlatform = ImagePickerPlatform.instance;
  if (imagePickerPlatform is ImagePickerAndroid) {
    imagePickerPlatform.useAndroidPhotoPicker = true;
  }

  // Sanitasi Forensik: Matikan seluruh output log console pada build produksi (Release Mode)
  // guna mencegah kebocoran pesan terdekripsi, token, dan metadata via Android logcat atau USB debugging.
  Logger.level = kReleaseMode ? Level.off : Level.debug;
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  // Inisialisasi format tanggal lokal (Indonesia) untuk intl secara non-blocking
  unawaited(initializeDateFormatting('id_ID', null));
  unawaited(AegisShredderService.ensureInitialized());

  // 1. Initialize Supabase using --dart-define
  const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
  const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

  if (supabaseUrl.isEmpty || supabaseAnonKey.isEmpty) {
    final message =
        '.env belum terbaca. Pastikan Anda menjalankan aplikasi dengan flag: --dart-define-from-file=.env';
    SupabaseService.markInitializationFailed(message);
    logger.w(message);
  } else {
    final configError = _validateSupabaseConfig(supabaseUrl, supabaseAnonKey);

    if (configError != null) {
      SupabaseService.markInitializationFailed(configError);
      logger.w(configError);
    } else {
      try {
        await Supabase.initialize(
          url: supabaseUrl,
          publishableKey: supabaseAnonKey,
          // Timeout lebih panjang dari default SDK (10 detik) untuk
          // mengurangi false-positive RealtimeSubscribeException(timedOut).
          // Log debug hanya di build debug untuk observasi kontensi channel.
          realtimeClientOptions: RealtimeClientOptions(
            timeout: const Duration(seconds: 20),
            logLevel: kDebugMode ? RealtimeLogLevel.debug : null,
          ),
        );
        SupabaseService.markInitialized();
        logger.i("Supabase initialized successfully");
      } catch (e) {
        final message = 'Aplikasi gagal dimulai.';
        SupabaseService.markInitializationFailed(message);
        logger.e('Supabase gagal initialize. Periksa SUPABASE_URL, SUPABASE_ANON_KEY, dan koneksi. Error: $e');
      }
    }
  }

  // 2. Run Application Immediately (<50ms) to mount Flutter Engine & render SplashScreen
  runApp(
    ProviderScope(
      child: NotificationListenerHost(child: const MekaarApp()),
    ),
  );

  // 3. Parallel Background Initialization for Native Notification & Push FCM
  unawaited(_initializeSecondaryServices());
}

Future<void> _initializeSecondaryServices() async {
  unawaited(
    VideoPlaybackLifecycleService.instance.sweepOrphanedPlaybackFiles(),
  );
  await Future.wait([
    // 1. Inisialisasi Deep Link Service secara independen
    () async {
      try {
        // PM-04: Pasang listener passwordRecovery SEBELUM DeepLinkService.initialize()
        // agar event cold-start dari getInitialLink() tidak terlewat.
        Supabase.instance.client.auth.onAuthStateChange.listen((data) {
          if (data.event == AuthChangeEvent.passwordRecovery) {
            final context = AppNavigator.currentContext;
            if (context == null || !context.mounted) {
              DeepLinkService.markPendingPasswordRecovery();
              return;
            }

            bool isVaultLocked = false;
            var isCallActive = false;

            try {
              final container = ProviderScope.containerOf(context, listen: false);
              final autoLock = container.read(autoLockControllerProvider);
              isVaultLocked = autoLock.isAppLockedWithContainer(container);
              final callOverlay = container.read(activeCallOverlayProvider);
              final activeCallId = container.read(activeCallIdProvider);
              isCallActive = callOverlay.hasActiveSession ||
                  (activeCallId != null && activeCallId.isNotEmpty) ||
                  AppNavigator.currentRouteName == AppRoutes.call;
            } catch (_) {
              isVaultLocked = true;
            }

            final decision = DeepLinkService.evaluateRecoveryNavigation(
              isDuress: false,
              isVaultLocked: isVaultLocked,
              isCallActive: isCallActive,
              isNavigatorReady: true,
              alreadyOnNewPassword:
                  AppNavigator.currentRouteName == AppRoutes.newPassword,
            );

            switch (decision) {
              case RecoveryGateDecision.navigateNow:
                Navigator.pushNamed(context, AppRoutes.newPassword);
              case RecoveryGateDecision.queuePending:
                DeepLinkService.markPendingPasswordRecovery();
              case RecoveryGateDecision.rejectSilent:
                break;
            }
          }
        });

        await DeepLinkService.initialize();
      } catch (e) {
        logger.w('DeepLinkService initialization non-fatal error: $e');
      }
    }(),

    // 2. Inisialisasi Notification Service lokal & channel Android
    () async {
      try {
        await NotificationService.initialize(
          onNotificationTap: handleNotificationRoute,
          onTripNotificationTap: (tripId) {
            final context = AppNavigator.currentContext;
            if (context != null && context.mounted) {
              Navigator.pushNamed(
                context,
                AppRoutes.tripArrivalConfirm,
                arguments: {'tripId': tripId},
              );
            }
          },
          onTripAction: (tripId, {required arrived, snoozeMinutes}) async {
            try {
              final repo = TripRepository(SupabaseService());
              if (arrived) {
                await repo.confirmArrivalManually(tripId);
              } else if (snoozeMinutes != null) {
                await repo.snoozeTrip(tripId, snoozeMinutes);
              }
              await NotificationService.cancelTripConfirmationNotification(
                tripId,
              );
            } catch (e) {
              logger.w('Gagal memproses trip notification action: $e');
            }
          },
          onCallAction: (route, {required accept}) async {
            if (accept) {
              handleNotificationRoute(route);
            } else {
              final callId = route.callId;
              if (callId != null && callId.isNotEmpty) {
                try {
                  final ok = await CallRepository(SupabaseService().client)
                      .updateCallStatus(
                        callId,
                        'declined',
                        endedAt: DateTime.now().toUtc(),
                      );
                  if (!ok) {
                    logger.w(
                      'Penolakan panggilan ($callId) dari notifikasi ditolak server (sudah berubah status).',
                    );
                  }
                } catch (e) {
                  logger.w(
                    'Gagal tolak panggilan dari notification action: $e',
                  );
                }
              }
            }
          },
        );

        // Cek apakah app cold-started dari tap local notification
        await NotificationService.handleAppLaunchNotification();
        // Replay aksi tombol tray background (trip / tolak panggilan) bila sempat offline
        unawaited(NotificationService.flushPendingBackgroundActions());
        // Sinkronkan penolakan panggilan native yang ditekan saat aplikasi mati (N-05)
        unawaited(NotificationService.consumeAndSyncNativeDeclinedCalls());
        // Sinkronkan aksi "Tandai dibaca" native yang ditekan dari notifikasi (NU-04)
        unawaited(NotificationService.consumeAndSyncNativeMarkReadRooms());
      } catch (e) {
        logger.w('NotificationService initialization non-fatal error: $e');
      }
    }(),

    // 3. Inisialisasi Push Notification FCM
    () async {
      try {
        await PushNotificationService.initialize(
          onNotificationClick: handleNotificationRoute,
        );
        unawaited(PushNotificationService.ingestNativeOpaqueEnvelopes());
      } catch (e) {
        logger.w('PushNotificationService initialization non-fatal error: $e');
      }
    }(),
  ]);
  // Reset pengaman cold-start agar bendera panggilan aktif basi akibat force-close tidak membungkam notifikasi.
  // Dijalankan SEBELUM flushColdStartNotificationRoutes agar tidak menimpa panggilan yang baru diangkat dari cold start.
  if (!CallOwnershipCoordinator.instance.hasActiveClaim) {
    unawaited(PushNotificationService.syncCallActive(false));
    unawaited(PushNotificationService.stopOngoingCallNotification());
  }
  unawaited(PushNotificationService.consumePendingNativeBusyCalls());
  flushColdStartNotificationRoutes();
}

final List<NotificationRoute> _coldStartPendingRoutes = <NotificationRoute>[];

@visibleForTesting
int get debugColdStartPendingRouteCount => _coldStartPendingRoutes.length;

@visibleForTesting
void debugResetColdStartRoutes() => _coldStartPendingRoutes.clear();

void _enqueueColdStartRoute(NotificationRoute route) {
  final key = '${route.type.name}:${route.roomId ?? route.callId ?? route.sessionId ?? ''}';
  _coldStartPendingRoutes.removeWhere(
    (r) => '${r.type.name}:${r.roomId ?? r.callId ?? r.sessionId ?? ''}' == key,
  );
  if (_coldStartPendingRoutes.length >= 10) {
    _coldStartPendingRoutes.removeAt(0);
  }
  _coldStartPendingRoutes.add(route);
}

/// Menyalurkan rute notifikasi yang tiba saat cold start sebelum Navigator siap.
void flushColdStartNotificationRoutes() {
  if (_coldStartPendingRoutes.isEmpty) return;
  final context = AppNavigator.currentContext;
  if (context == null || !context.mounted) return;
  final queued = List<NotificationRoute>.from(_coldStartPendingRoutes);
  _coldStartPendingRoutes.clear();
  for (final route in queued) {
    handleNotificationRoute(route);
  }
}

bool _shouldDeferRouteForLock(
  BuildContext context,
  NotificationRoute route, {
  required bool bypassLockCheck,
  bool triggerLockIfNeeded = false,
}) {
  final routeName = AppNavigator.currentRouteName;
  final isLockRoute =
      routeName == AppRoutes.pin || routeName == AppRoutes.splash;
  try {
    final container = ProviderScope.containerOf(context, listen: false);
    final autoLock = container.read(autoLockControllerProvider);
    final isLocked = autoLock.isLockScreenActive ||
        isLockRoute ||
        (!bypassLockCheck && autoLock.isAppLockedWithContainer(container));
    if (isLocked) {
      autoLock.setPendingRoute(route);
      if (triggerLockIfNeeded &&
          !autoLock.isLockScreenActive &&
          !isLockRoute) {
        autoLock.lockApplicationWithContainer(container);
      }
      return true;
    }
    return false;
  } catch (_) {
    // Fail-closed: bila container/provider lock gagal dibaca, tahan rute rather than bypass.
    _enqueueColdStartRoute(route);
    return true;
  }
}

/// Pusat navigasi untuk semua jenis tap notifikasi (local maupun FCM).
///
/// `message` → buka chat room; `call` → buka layar panggilan masuk;
/// `sos` → buka viewer SOS guardian (bukan SOSActiveScreen sisi korban).
void handleNotificationRoute(
  NotificationRoute route, {
  bool bypassLockCheck = false,
}) async {
  final context = AppNavigator.currentContext;
  if (context == null || !context.mounted) {
    // Buffer rute cold-start bila Navigator belum terpasang daripada membuangnya senyap (N-10)
    _enqueueColdStartRoute(route);
    try {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        flushColdStartNotificationRoutes();
      });
    } catch (_) {}
    return;
  }

  // ── KEAMANAN KUNCI APLIKASI (App Lock Security Guard - Fail-Closed) ──
  // Cegah pembukaan pesan saat aplikasi sedang terkunci di PinScreen
  // atau saat Auto-Lock jatuh tempo di background.
  if (_shouldDeferRouteForLock(
    context,
    route,
    bypassLockCheck: bypassLockCheck,
    triggerLockIfNeeded: !bypassLockCheck,
  )) {
    return;
  }

  switch (route.type) {
    case NotificationRouteType.message:
      final roomId = route.roomId;
      if (roomId == null || roomId.isEmpty) return;

      // Cek apakah user sudah berada di ruang obrolan ini (mencegah layar kembar)
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        if (container.read(activeRoomIdProvider) == roomId) {
          unawaited(
            container
                .read(chatRepositoryProvider)
                .syncRoomMessagesNow(roomId, forceResubscribe: true),
          );
          return;
        }
      } catch (_) {}

      // Lengkapi metadata obrolan dari memori chatRoomsProvider jika rute notifikasi minimal
      String? chatName = route.chatName;
      String? avatarInitial = route.chatAvatar;
      String? chatAvatarUrl = route.chatAvatarUrl;
      String? otherUserId = route.otherUserId;
      bool isGuardian = route.isGuardian;
      bool isGroup = false;

      try {
        final container = ProviderScope.containerOf(context, listen: false);
        final rooms = container.read(chatRoomsProvider).valueOrNull ?? [];
        final room = rooms.cast<Map<String, dynamic>?>().firstWhere(
          (r) => r?['id'] == roomId,
          orElse: () => null,
        );
        if (room != null) {
          if (chatName == null || chatName.isEmpty) {
            chatName = room['name'] as String?;
          }
          if (avatarInitial == null || avatarInitial.isEmpty) {
            avatarInitial = room['avatar'] as String?;
          }
          chatAvatarUrl ??= room['avatarUrl'] as String?;
          otherUserId ??= room['otherUserId'] as String?;
          isGuardian = room['isGuardian'] as bool? ?? isGuardian;
          isGroup = room['isGroup'] as bool? ?? isGroup;
        }
      } catch (_) {}

      try {
        final container = ProviderScope.containerOf(context, listen: false);
        final gate = container.read(sessionVisibilityGateProvider);
        if (NotificationService.resolvePostUnlockNotificationTarget(
              route: route,
              gate: gate,
            ) ==
            PostUnlockRouteTarget.chatListSilent) {
          // Rute notifikasi kontak vault di guest mendarat ke daftar chat tanpa penjelasan.
          Navigator.of(context).popUntil((r) => r.isFirst);
          return;
        }
      } catch (_) {}

      final effectiveName =
          (chatName != null && chatName.isNotEmpty) ? chatName : 'Percakapan';
      final effectiveAvatar =
          (avatarInitial != null && avatarInitial.isNotEmpty)
              ? avatarInitial
              : (effectiveName.isNotEmpty ? effectiveName[0].toUpperCase() : '💬');

      final chatArgs = {
        'chatId': roomId,
        'chatName': effectiveName,
        'chatAvatar': effectiveAvatar,
        'chatAvatarUrl': chatAvatarUrl,
        'isGuardian': isGuardian,
        'isGroup': isGroup,
        'otherUserId': otherUserId,
      };

      // ── Mitigasi Privasi Kontak Vault (Tersembunyi) ──
      try {
        final hiddenRooms =
            await PrivateContactRepository().getHiddenRoomIds();
        final hiddenContacts =
            await PrivateContactRepository().getHiddenContactUserIds();
        if (!context.mounted) return;
        if (hiddenRooms.contains(roomId) ||
            (otherUserId != null && hiddenContacts.contains(otherUserId))) {
          bool isDecoy = false;
          try {
            final container = ProviderScope.containerOf(context, listen: false);
            isDecoy = container.read(authProvider).isDecoyActive;
          } catch (_) {}

          // Di Mode Tamu / Duress: Drop navigasi ke vault tanpa memunculkan dialog password apapun
          if (isDecoy) {
            return;
          }

          int targetSlot = 1;
          bool isSlotUnlocked = false;
          try {
            final container = ProviderScope.containerOf(context, listen: false);
            if (otherUserId != null && otherUserId.isNotEmpty) {
              final contacts = container.read(userContactsProvider).valueOrNull ?? const [];
              for (final c in contacts) {
                if (c.contactUserId == otherUserId && c.isVaulted) {
                  targetSlot = c.vaultSlot;
                  break;
                }
              }
            }
            final unlockedSlots = container.read(unlockedVaultSlotsProvider);
            isSlotUnlocked =
                unlockedSlots.contains(targetSlot) ||
                container.read(privateVaultUnlockedProvider);
          } catch (_) {}

          if (!isSlotUnlocked) {
            // Re-cek lock pasca-await (fail-closed) agar dialog vault tidak pernah
            // menumpuk di atas PinScreen akibat race condition app-resume (N-11)
            if (_shouldDeferRouteForLock(
              context,
              route,
              bypassLockCheck: bypassLockCheck,
            )) {
              return;
            }
            // Arahkan ke layar utama dan minta verifikasi PIN sesi aktif terlebih dahulu
            Navigator.of(context).popUntil((r) => r.isFirst);
            final unlocked = await PrivateVaultDialogs.verifyVaultAccessWithPin(
              context,
              null,
              targetSlot,
            );
            if (!context.mounted) return;
            if (unlocked) {
              if (_shouldDeferRouteForLock(
                context,
                route,
                bypassLockCheck: bypassLockCheck,
              )) {
                return;
              }
              try {
                final container =
                    ProviderScope.containerOf(context, listen: false);
                final currentSlots = container.read(unlockedVaultSlotsProvider);
                container.read(unlockedVaultSlotsProvider.notifier).state = {
                  ...currentSlots,
                  targetSlot,
                };
                container.read(privateVaultUnlockedProvider.notifier).state =
                    true;
              } catch (_) {}
              Navigator.pushNamed(
                context,
                AppRoutes.chat,
                arguments: chatArgs,
              );
            }
            return;
          }
        }
      } catch (_) {}

      if (context.mounted) {
        if (_shouldDeferRouteForLock(
          context,
          route,
          bypassLockCheck: bypassLockCheck,
        )) {
          return;
        }
        Navigator.pushNamed(
          context,
          AppRoutes.chat,
          arguments: chatArgs,
        );
      }
    case NotificationRouteType.call:
      final callId = route.callId;
      String? roomId = route.roomId;
      String? callerId = route.callerId;
      String callType = route.callType ?? 'voice';
      if (route.isOutgoingCallback && (roomId == null || callerId == null)) {
        return;
      }
      if (!route.isOutgoingCallback && (callId == null || callId.isEmpty)) {
        return;
      }

      bool isVaultStatusKnown = false;
      bool isRoomOrPeerVaulted = true;
      bool isVaultUnlockedForMaster = false;
      bool isVaultLocked = true;
      bool isAppLockedNow = false;
      bool isDecoyOrGuest = LocalMessageDatabase.instance.isDecoy;
      int? callerSlot;
      ProviderContainer? container;
      try {
        container = ProviderScope.containerOf(context, listen: false);
        final gate = container.read(sessionVisibilityGateProvider);
        try {
          isAppLockedNow =
              container.read(autoLockControllerProvider).isLockScreenActive;
        } catch (_) {}
        var isCallStillRinging = route.isOutgoingCallback;
        if (!route.isOutgoingCallback && callId != null) {
          try {
            final callRow =
                await CallRepository(SupabaseService().client).getCall(callId);
            final status = callRow?['status'] as String?;
            roomId ??= callRow?['room_id'] as String?;
            callerId ??= callRow?['caller_id'] as String?;
            callType = callRow?['call_type'] as String? ?? callType;
            isCallStillRinging = status == 'calling' || status == 'ringing';
          } catch (_) {
            isCallStillRinging = false;
          }
          if (!isCallStillRinging || roomId == null || callerId == null) {
            unawaited(
              NotificationService.cancelIncomingCallNotification(
                callId: callId,
              ),
            );
            return;
          }
          // §2: Periksa busy/kepemilikan SEBELUM membuka IncomingCallScreen.
          final activeOwner = CallOwnershipCoordinator.instance.activeToken;
          final activeCallId = container.read(activeCallIdProvider);
          final isBusy = (activeOwner != null &&
                  !activeOwner.matchesTarget(
                    callId: callId,
                    roomId: roomId,
                    isOutgoing: false,
                  )) ||
              (activeCallId != null && activeCallId != callId);
          if (isBusy) {
            unawaited(
              NotificationService.cancelIncomingCallNotification(
                callId: callId,
              ),
            );
            try {
              await CallTerminalCoordinator.instance.runOnce(
                callId: callId,
                action: () => CallRepository(SupabaseService().client)
                    .updateCallStatus(callId, 'busy'),
              );
            } catch (_) {}
            return;
          }
        }
        if (NotificationService.resolvePostUnlockNotificationTarget(
              route: route,
              gate: gate,
              isCallStillRinging: isCallStillRinging,
            ) !=
            PostUnlockRouteTarget.openRoute) {
          if (!route.isOutgoingCallback && callId != null) {
            unawaited(
              NotificationService.cancelIncomingCallNotification(
                callId: callId,
              ),
            );
          }
          return;
        }
        TurnCredentialsService.prewarm();
        try {
          final authState = container.read(authProvider);
          if (authState.isDecoyActive || authState.isGuestActive) {
            isDecoyOrGuest = true;
          }
        } catch (_) {}
        // Evaluasi tri-state nyata: error baca storage, belum sync native, atau kontak tidak segar = UNKNOWN (masked).
        try {
          final vaultRepo = container.read(privateContactRepositoryProvider);
          final hiddenSets = await vaultRepo.readHiddenSetsStrict();
          final contactsAsync = container.read(userContactsProvider);
          final unlockedSlots = container.read(unlockedVaultSlotsProvider);
          final isHiddenLocal = hiddenSets.hiddenRooms.contains(roomId) ||
              hiddenSets.hiddenContacts.contains(callerId);
          bool isContactVaulted = false;
          int? matchedSlot;
          final contacts = contactsAsync.valueOrNull;
          if (contacts != null) {
            for (final c in contacts) {
              if (c.contactUserId == callerId && c.isVaulted) {
                isContactVaulted = true;
                matchedSlot = c.vaultSlot;
                break;
              }
            }
          }
          if (matchedSlot != null) {
            callerSlot = matchedSlot;
          }
          final contactsFresh = contactsAsync.hasValue &&
              !contactsAsync.isLoading &&
              !contactsAsync.hasError;
          if (isHiddenLocal || isContactVaulted) {
            isVaultStatusKnown = true;
            isRoomOrPeerVaulted = true;
            isVaultUnlockedForMaster =
                matchedSlot != null && unlockedSlots.contains(matchedSlot);
            isVaultLocked = !isVaultUnlockedForMaster;
          } else if (vaultRepo.isNativeVaultSynced && contactsFresh) {
            isVaultStatusKnown = true;
            isRoomOrPeerVaulted = false;
            isVaultUnlockedForMaster = true;
            isVaultLocked = false;
          } else {
            isVaultStatusKnown = false;
            isRoomOrPeerVaulted = true;
            isVaultUnlockedForMaster = false;
            isVaultLocked = true;
          }
        } catch (_) {
          isVaultStatusKnown = false;
          isRoomOrPeerVaulted = true;
          isVaultUnlockedForMaster = false;
          isVaultLocked = true;
        }
      } catch (_) {
        isVaultStatusKnown = false;
        isRoomOrPeerVaulted = true;
        isVaultUnlockedForMaster = false;
        isVaultLocked = true;
      }

      if (!context.mounted) return;
      if (_shouldDeferRouteForLock(
        context,
        route,
        bypassLockCheck: bypassLockCheck,
      )) {
        return;
      }

      // W1c: Cek ulang ringing, busy, sesi, Guest, dan lock SESUDAH await vault sebelum buka layar.
      if (container != null) {
        try {
          isAppLockedNow =
              container.read(autoLockControllerProvider).isLockScreenActive;
        } catch (_) {
          isAppLockedNow = true;
        }
        try {
          final authNow = container.read(authProvider);
          if (authNow.isDecoyActive || authNow.isGuestActive) {
            isDecoyOrGuest = true;
          }
        } catch (_) {
          isDecoyOrGuest = true;
        }
        if (isAppLockedNow) return;
        try {
          final gateNow = container.read(sessionVisibilityGateProvider);
          if (NotificationService.resolvePostUnlockNotificationTarget(
                route: route,
                gate: gateNow,
                isCallStillRinging: true,
              ) !=
              PostUnlockRouteTarget.openRoute) {
            if (!route.isOutgoingCallback && callId != null) {
              unawaited(
                NotificationService.cancelIncomingCallNotification(
                  callId: callId,
                ),
              );
            }
            return;
          }
        } catch (_) {
          return;
        }
        if (!route.isOutgoingCallback && callId != null) {
          final activeOwnerNow = CallOwnershipCoordinator.instance.activeToken;
          final activeCallIdNow = container.read(activeCallIdProvider);
          final busyNow = (activeOwnerNow != null &&
                  !activeOwnerNow.matchesTarget(
                    callId: callId,
                    roomId: roomId ?? '',
                    isOutgoing: false,
                  )) ||
              (activeCallIdNow != null && activeCallIdNow != callId);
          if (busyNow) {
            unawaited(
              NotificationService.cancelIncomingCallNotification(
                callId: callId,
              ),
            );
            try {
              await CallTerminalCoordinator.instance.runOnce(
                callId: callId,
                action: () => CallRepository(SupabaseService().client)
                    .updateCallStatus(callId, 'busy'),
              );
            } catch (_) {}
            return;
          }
          try {
            final rowNow =
                await CallRepository(SupabaseService().client).getCall(callId);
            final statusNow = rowNow?['status'] as String?;
            if (statusNow != 'calling' && statusNow != 'ringing') {
              unawaited(
                NotificationService.cancelIncomingCallNotification(
                  callId: callId,
                ),
              );
              return;
            }
          } catch (_) {
            // Fail-closed: error status panggilan tidak membuka layar.
            return;
          }
        }
        if (!context.mounted) return;
      }

      if (route.isOutgoingCallback) {
        final resolved = CallDisplayIdentityResolver.resolve(
          surface: CallDisplaySurface.ongoing,
          rawDisplayName: isVaultStatusKnown ? route.callerName : null,
          isGuestOrDecoy: isDecoyOrGuest,
          isAppLocked: isAppLockedNow,
          isVaultStatusKnown: isVaultStatusKnown,
          isRoomOrPeerVaulted: isRoomOrPeerVaulted,
          isVaultUnlockedForMaster: isVaultUnlockedForMaster,
        );
        // Callback riwayat nonaktif/ditolak bila vault atau status unknown.
        if (!isVaultStatusKnown ||
            isRoomOrPeerVaulted ||
            resolved.isMasked ||
            resolved.shouldBlockGuestVaultCall) {
          return;
        }
        final currentUserId = SupabaseService().currentUserId;
        if (currentUserId == null || currentUserId.isEmpty) return;
        final claim = CallOwnershipCoordinator.instance.tryClaim(
          roomId: roomId!,
          isOutgoing: true,
        );
        if (claim.isBusy) return;
        Navigator.pushNamed(
          context,
          AppRoutes.call,
          arguments: {
            'roomId': roomId,
            'chatName': resolved.displayName,
            'callerId': currentUserId,
            'receiverId': callerId,
            'isCaller': true,
            'callType': callType,
            'peerId': callerId,
            'isVaultStatusKnown': isVaultStatusKnown,
            'isRoomOrPeerVaulted': isRoomOrPeerVaulted,
            'isVaultUnlockedForMaster': isVaultUnlockedForMaster,
            'isVaultMasked': resolved.isMasked,
            'ownerId': claim.token?.ownerId,
          },
        );
        return;
      }

      final resolvedIncoming = CallDisplayIdentityResolver.resolve(
        surface: CallDisplaySurface.incoming,
        rawDisplayName: (isVaultStatusKnown && !isVaultLocked)
            ? route.callerName
            : null,
        rawAvatarUrl: (isVaultStatusKnown && !isVaultLocked)
            ? route.callerAvatarUrl
            : null,
        isGuestOrDecoy: isDecoyOrGuest,
        isAppLocked: isAppLockedNow,
        isVaultStatusKnown: isVaultStatusKnown,
        isRoomOrPeerVaulted: isRoomOrPeerVaulted,
        isVaultUnlockedForMaster: isVaultUnlockedForMaster,
      );

      // Penjaga T30-1: jangan menumpuk IncomingCallScreen kedua bila callId sudah aktif/sedang buka Vault
      final presentationToken = 'inc_tap_$callId';
      if (container != null) {
        final guard = container.read(incomingCallPresentationGuardProvider);
        if (!guard.tryClaim(callId!, ownerToken: presentationToken)) {
          return;
        }
      }

      // PENGECAHAN TRANSISI: layar panggilan masuk sengaja memakai
      // MaterialPageRoute (platform-feel slide-up ala dialer OS), bukan
      // MekaarPageRoute fade. Jangan diubah tanpa revisi design.md.
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => IncomingCallScreen(
            callId: callId!,
            roomId: roomId!,
            callerId: callerId!,
            callerName: resolvedIncoming.displayName,
            callerAvatarUrl: resolvedIncoming.avatarUrl,
            callType: callType,
            isVaultLocked: isVaultLocked,
            isVaultStatusKnown: isVaultStatusKnown,
            isRoomOrPeerVaulted: isRoomOrPeerVaulted,
            isVaultUnlockedForMaster: isVaultUnlockedForMaster,
            callerSlot: callerSlot,
            presentationOwnerToken: presentationToken,
          ),
        ),
      );
    case NotificationRouteType.sos:
      final sessionId = route.sessionId;
      if (sessionId == null || sessionId.isEmpty) return;
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        final gate = container.read(sessionVisibilityGateProvider);
        if (NotificationService.resolvePostUnlockNotificationTarget(
              route: route,
              gate: gate,
            ) !=
            PostUnlockRouteTarget.openRoute) {
          Navigator.of(context).popUntil((r) => r.isFirst);
          return;
        }
      } catch (_) {}
      AlarmService.stopSOSAlarm();
      Navigator.pushNamed(
        context,
        AppRoutes.sosViewer,
        arguments: {
          'sessionId': sessionId,
          'userId': route.userId,
          'userName': route.userName ?? 'Korban',
        },
      );
    case NotificationRouteType.chatRequests:
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        final gate = container.read(sessionVisibilityGateProvider);
        if (NotificationService.resolvePostUnlockNotificationTarget(
              route: route,
              gate: gate,
            ) !=
            PostUnlockRouteTarget.openRoute) {
          Navigator.of(context).popUntil((r) => r.isFirst);
          return;
        }
        container.invalidate(incomingRequestsProvider);
        container.invalidate(outgoingRealRequestsProvider);
        container.invalidate(pendingGroupInvitationsProvider);
        container.invalidate(chatRequestsOverviewProvider);
        container.invalidate(pendingRequestsCountStreamProvider);
      } catch (_) {}
      Navigator.pushNamed(context, AppRoutes.chatRequests);
  }
}

String? _validateSupabaseConfig(String supabaseUrl, String supabaseAnonKey) {
  if (supabaseUrl.isEmpty) {
    return 'Konfigurasi server belum aktif.';
  }

  if (supabaseAnonKey.isEmpty) {
    return 'Konfigurasi server belum aktif.';
  }

  final uri = Uri.tryParse(supabaseUrl);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return 'Konfigurasi server tidak valid.';
  }

  if (uri.host == 'placeholder.supabase.co' ||
      supabaseAnonKey == 'placeholderKey') {
    return 'Konfigurasi server belum aktif.';
  }

  if (!uri.host.endsWith('.supabase.co')) {
    return 'Konfigurasi server tidak valid.';
  }

  return null;
}
