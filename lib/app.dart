import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/services/opt_in_diagnostics_service.dart';
import 'core/routes/app_routes.dart';
import 'core/constants/themes.dart';
import 'core/constants/typography.dart';
import 'core/providers/theme_provider.dart';
import 'core/providers/font_provider.dart';
import 'core/widgets/screen_protection_widgets.dart';
import 'data/models/contact_model.dart';
import 'data/repositories/contact_repository.dart';
import 'data/repositories/private_contact_repository.dart';
import 'data/repositories/screen_protection_repository.dart';
import 'features/auth/providers/auth_provider.dart';
import 'features/auth/providers/auto_lock_provider.dart';
import 'features/sos/providers/sos_provider.dart';
import 'features/chat/providers/private_vault_provider.dart';
import 'features/chat/providers/screen_protection_provider.dart';
import 'features/settings/providers/privacy_provider.dart';
import 'core/services/session_visibility_gate.dart';
import 'data/services/app_lifecycle_grace_coordinator.dart';
import 'data/services/e2ee_service.dart';
import 'data/services/group_key_distribution_service.dart';
import 'data/services/protocol_v2_service.dart';
import 'data/services/push_notification_service.dart';
import 'data/services/database_key_service.dart';
import 'data/services/local_message_database.dart';
import 'features/chat/providers/app_realtime_listener.dart';
import 'features/chat/providers/call_state_provider.dart';
import 'features/chat/providers/chat_provider.dart';
import 'data/services/notification_service.dart';
import 'core/navigation/app_navigator.dart';
import 'core/widgets/active_call_overlay.dart';
import 'core/widgets/mekaar_update_overlay.dart';
import 'features/sos/widgets/sos_terminal_notice_overlay.dart';

class MekaarApp extends ConsumerStatefulWidget {
  const MekaarApp({super.key});

  @override
  ConsumerState<MekaarApp> createState() => _MekaarAppState();
}

class _MekaarAppState extends ConsumerState<MekaarApp> with WidgetsBindingObserver {
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _resumeSyncTimer;
  Timer? _resumeRetryTimer;
  bool _wasOffline = false;
  bool _isAppSwitcherHidden = false;
  int _popupRouteCount = 0;

  late final NavigatorObserver _popupObserver = _PopupRouteDepthObserver(
    onChanged: (delta) {
      _popupRouteCount = (_popupRouteCount + delta).clamp(0, 99);
    },
  );

  @override
  Future<bool> didPopRoute() async {
    try {
      if (ActiveCallOverlay.maybePopCallSheet()) {
        return true;
      }
      final overlayState = ref.read(activeCallOverlayProvider);
      if (overlayState.hasActiveSession &&
          !overlayState.isMinimized &&
          _popupRouteCount == 0) {
        ref.read(activeCallOverlayProvider.notifier).minimize();
        return true;
      }
    } catch (_) {}
    return super.didPopRoute();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startConnectivityListener();
    // Pasang guard sesi v2 sedini mungkin: tanpa guard, instance
    // produksi fail-closed dan engine tidak dibuka (R1 P0 guest).
    _syncDiagnosticsGate();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(diagnosticsOptInProvider);
      ref
          .read(autoLockControllerProvider)
          .sessionUnlockedNotifier
          .addListener(_syncDiagnosticsGate);
      _syncDiagnosticsGate();
      _syncDiagnosticsExcludedScope();
      _syncGlobalScreenshotBlock(ref.read(screenshotBlockProvider));
      ref.read(notificationMaskingProvider);
      NotificationService.maskingEnabled =
          ref.read(notificationMaskingProvider.notifier).enforcedValue;
      try {
        ref.read(chatRepositoryProvider).isAppLockedCheck =
            () => ref.read(autoLockControllerProvider).isLockScreenActive;
      } catch (_) {}
      if (!LocalMessageDatabase.instance.isDecoy &&
          ref.read(authProvider).user != null) {
        try {
          unawaited(ref.read(chatActionsProvider).cleanupOrphanedLiveSession());
        } catch (_) {}
      }
    });
  }

  void _syncGlobalScreenshotBlock(bool isBlocked) {
    final protectionController = ref.read(screenProtectionControllerProvider);
    if (isBlocked) {
      unawaited(
        protectionController.enterMandatorySurface('global_screenshot_block'),
      );
    } else {
      unawaited(
        protectionController.leaveMandatorySurface('global_screenshot_block'),
      );
    }
  }

  void _startConnectivityListener() {
    try {
      unawaited(
        Connectivity().checkConnectivity().then((results) {
          OptInDiagnosticsService.instance.chatCollector.setNetworkClass(
            OptInDiagnosticsService.mapConnectivityToNetworkClass(results),
          );
        }).catchError((_) {}),
      );
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        (results) {
          OptInDiagnosticsService.instance.chatCollector.setNetworkClass(
            OptInDiagnosticsService.mapConnectivityToNetworkClass(results),
          );
          final isOnline = results.any((r) => r != ConnectivityResult.none);
          if (!isOnline) {
            _wasOffline = true;
            return;
          }
          if (_wasOffline) {
            _wasOffline = false;
            _recoverConnectivity();
          }
        },
        onError: (_) {},
      );
    } on MissingPluginException {
      // Abaikan di lingkungan headless/widget test
    } catch (_) {}
  }

  void _syncDiagnosticsGate() {
    if (!mounted) return;
    try {
      final auth = ref.read(authProvider);
      final autoLock = ref.read(autoLockControllerProvider);
      ProtocolV2Service.instance.sessionEligibilityGuard = (String uid) {
        if (!mounted) return false;
        final currentAuth = ref.read(authProvider);
        final currentLock = ref.read(autoLockControllerProvider);
        return currentAuth.user?.id == uid &&
            currentLock.isSessionUnlocked &&
            !currentLock.isLockScreenActive &&
            !currentAuth.isGuestActive &&
            !currentAuth.isDecoyActive &&
            currentAuth.unlockMode == AuthUnlockMode.master &&
            !LocalMessageDatabase.instance.isDecoy;
      };
      OptInDiagnosticsService.instance.updateSessionGate(
        isAuthenticated: auth.user != null,
        isPinUnlocked:
            autoLock.isSessionUnlocked && !autoLock.isLockScreenActive,
        isDecoy: auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy,
        isGuest: auth.isGuestActive,
      );
    } catch (_) {}
  }

  void _syncDiagnosticsExcludedScope() {
    if (!mounted) return;
    try {
      final contactsAsync = ref.read(userContactsProvider);
      final roomsAsync = ref.read(chatRoomsProvider);
      final vaultRepo = ref.read(privateContactRepositoryProvider);
      final hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      final hiddenRooms = ref.read(hiddenRoomIdsProvider);
      final rooms = roomsAsync.valueOrNull ?? const <Map<String, dynamic>>[];

      // Scope parsial (cache vault belum siap/error, kontak atau rooms belum termuat)
      // tetap dianggap unknown (diagnostik ditahan fail-closed).
      final vaultScopeKnown =
          vaultRepo.isVaultCacheReady &&
          contactsAsync.hasValue &&
          roomsAsync.hasValue;
      final contacts = contactsAsync.valueOrNull ?? const <ContactItem>[];

      final vaultedUserIds = <String>{
        for (final c in contacts)
          if (c.isVaulted && c.contactUserId.isNotEmpty) c.contactUserId,
        ...hiddenUsers,
      };
      final vaultedRoomIds = <String>{
        ...hiddenRooms,
        for (final r in rooms)
          if (r['isGroup'] != true &&
              vaultedUserIds.contains((r['otherUserId'] ?? '') as String) &&
              ((r['id'] ?? '') as String).isNotEmpty)
            r['id'] as String,
      };
      final guardianRoomIds = <String>{
        for (final r in rooms)
          if (r['isGuardian'] == true && ((r['id'] ?? '') as String).isNotEmpty)
            r['id'] as String,
      };

      OptInDiagnosticsService.instance.updateExcludedScope(
        vaultScopeKnown: vaultScopeKnown,
        vaultedRoomIds: vaultedRoomIds,
        vaultedUserIds: vaultedUserIds,
        guardianRoomIds: guardianRoomIds,
      );
    } catch (_) {}
  }

  void _drainOpaqueQueueIfUnlocked() {
    if (!mounted) return;
    try {
      final autoLock = ref.read(autoLockControllerProvider);
      if (autoLock.isLockScreenActive) return;
      final gate = ref.read(sessionVisibilityGateProvider);
      unawaited(
        PushNotificationService.ingestNativeOpaqueEnvelopes().then((_) async {
          if (!mounted) return;
          await PushNotificationService.drainOpaqueQueueForActiveSession(
            gate: gate,
            isStillUnlocked: () => !autoLock.isLockScreenActive,
          );
        }),
      );
    } catch (_) {}
  }

  void _recoverConnectivity() {
    if (!mounted || LocalMessageDatabase.instance.isDecoy) return;
    try {
      ref.read(chatRepositoryProvider).isAppLockedCheck =
          () => ref.read(autoLockControllerProvider).isLockScreenActive;
    } catch (_) {}
    _drainOpaqueQueueIfUnlocked();
    try {
      ref.read(appRealtimeListenerProvider).reconnectIfNeeded();
    } catch (_) {}
    try {
      unawaited(ref.read(chatRepositoryProvider).reconnectActiveRoomStreams());
    } catch (_) {}
    try {
      E2eeService.instance.markPostResumeIdentityCheckRequired();
      if (!ref.read(autoLockControllerProvider).isLockScreenActive) {
        unawaited(
          E2eeService.instance
              .onForegroundResumeOrConnectivity()
              .catchError((_) => E2eeService.instance.identityStatusNotifier.value),
        );
        final v2 = ProtocolV2Service.instance;
        final isGuest = ref.read(authProvider).isGuestActive;
        final hiddenRooms = ref.read(hiddenRoomIdsProvider);
        if (isGuest && v2.isEngineReady) {
          unawaited(
            v2
                .teardownAtomically(
                  reason: ProtocolV2TeardownReason.guestSwitch,
                )
                .catchError((Object e) {
                  debugPrint(
                    '[App] Teardown v2 guest belum terkonfirmasi, '
                    'handle terkarantina+retry latar: $e',
                  );
                }),
          );
        }
        if (v2.isEnabled && !isGuest) {
          final uid = ref.read(authProvider).user?.id;
          if ((!v2.isEngineReady ||
                  v2.bootstrapStateNotifier.value.hasFailed) &&
              uid != null &&
              uid.isNotEmpty) {
            unawaited(() async {
              final pendingTeardown =
                  AppLifecycleGraceCoordinator.instance.activeTeardownFuture;
              if (pendingTeardown != null) {
                try {
                  await pendingTeardown;
                } catch (_) {}
              }
              if (!mounted || LocalMessageDatabase.instance.isDecoy) return;
              if (ref.read(autoLockControllerProvider).isLockScreenActive) {
                return;
              }
              await v2.tryBootstrapForCurrentUser(uid);
              if (!mounted || LocalMessageDatabase.instance.isDecoy) return;
              if (ref.read(autoLockControllerProvider).isLockScreenActive) {
                return;
              }
              unawaited(
                ref.read(chatRepositoryProvider).recoverStagedV2Messages(
                      isGuestMode: isGuest,
                      hiddenRoomIds: hiddenRooms,
                    ),
              );
            }());
          } else if (v2.isEngineReady) {
            if (v2.needsNetworkPublishSync && uid != null && uid.isNotEmpty) {
              unawaited(
                v2
                    .syncPendingPublishWhenOnline(uid)
                    .catchError((_) => false),
              );
            }
            unawaited(
              ref.read(chatRepositoryProvider).recoverStagedV2Messages(
                    isGuestMode: isGuest,
                    hiddenRoomIds: hiddenRooms,
                  ),
            );
          }
        }
      }
    } catch (_) {}
    try {
      unawaited(
        ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    try {
      ref
          .read(autoLockControllerProvider)
          .sessionUnlockedNotifier
          .removeListener(_syncDiagnosticsGate);
    } catch (_) {}
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _resumeSyncTimer?.cancel();
    _resumeSyncTimer = null;
    _resumeRetryTimer?.cancel();
    _resumeRetryTimer = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (!_isAppSwitcherHidden && mounted) {
        setState(() => _isAppSwitcherHidden = true);
      }
    }

    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _resumeSyncTimer?.cancel();
      _resumeRetryTimer?.cancel();
      try {
        ref.read(appRealtimeListenerProvider).pauseBackgroundTimers();
      } catch (_) {}
      // Catat timestamp background untuk evaluasi Auto-Lock Timeout
      ref.read(autoLockControllerProvider).onAppPaused();
      // Kirim ringkasan agregat chat bila switch opt-in aktif & sesi Master terbuka (fire-and-forget)
      unawaited(OptInDiagnosticsService.instance.flushChatDiagnostics());

      // D-C4: Hormati jendela grace picker (galeri/kamera/file), kecuali detached,
      // lalu jalankan teardown berurutan: closeSession -> zeroizeAllKeys -> lockVault.
      unawaited(
        AppLifecycleGraceCoordinator.instance
            .runSerializedTeardown(
          forceImmediate: state == AppLifecycleState.detached,
          // Teardown atomik: tutup engine + zeroize satu antrean
          // lifecycle, bootstrap tak bisa antre di antaranya (R1).
          closeV2Session: () => ProtocolV2Service.instance.teardownAtomically(
            reason: ProtocolV2TeardownReason.pause,
          ),
              zeroizeAllKeys: () async {},
              lockVault: () => DatabaseKeyService.instance.lockVault(),
            )
            .catchError((Object e) {
              debugPrint(
                '[App] Teardown lifecycle belum terkonfirmasi, '
                'handle terkarantina+retry latar: $e',
              );
            }),
      );
    } else if (state == AppLifecycleState.resumed) {
      AppLifecycleGraceCoordinator.instance.onAppResumed();
      E2eeService.instance.markPostResumeIdentityCheckRequired();
      if (_isAppSwitcherHidden && mounted) {
        setState(() => _isAppSwitcherHidden = false);
      }
      // Evaluasi batas waktu Auto-Lock (jika timeout terlampaui, kunci ke PinScreen)
      unawaited(ref.read(autoLockControllerProvider).handleAppResumed(ref));
      unawaited(PushNotificationService.ingestNativeOpaqueEnvelopes());
      _drainOpaqueQueueIfUnlocked();

      // Pemicu otomatis pembersihan pesan kedaluwarsa & pembersihan terjadwal saat aplikasi aktif kembali
      unawaited(() async {
        final purged =
            await ref.read(chatRepositoryProvider).purgeExpiredMessages();
        if (purged > 0 && mounted) {
          await ref
              .read(chatRoomsProvider.notifier)
              .reloadFromLocalCache(syncRemoteInBackground: true);
        }
      }());

      // Beri jeda stabilisasi 150ms agar rute TCP/DNS OS pulih pasca-background
      // sebelum menyambungkan ulang listener global, stream room aktif, & refresh daftar.
      _resumeSyncTimer?.cancel();
      _resumeRetryTimer?.cancel();
      _resumeSyncTimer = Timer(const Duration(milliseconds: 150), () {
        if (!mounted || LocalMessageDatabase.instance.isDecoy) return;
        try {
          ref.read(appRealtimeListenerProvider)
            ..resumeBackgroundTimers()
            ..reconnectIfNeeded();
        } catch (_) {}
        try {
          unawaited(
            ref.read(chatRepositoryProvider).reconnectActiveRoomStreams(),
          );
        } catch (_) {}
        try {
          if (!ref.read(autoLockControllerProvider).isLockScreenActive) {
            unawaited(ref.read(chatRepositoryProvider).updateLastSeen());
            unawaited(
              E2eeService.instance
                  .onForegroundResumeOrConnectivity()
                  .catchError((_) => E2eeService.instance.identityStatusNotifier.value),
            );
            final activeUidForPending = ref.read(authProvider).user?.id;
            if (activeUidForPending != null && activeUidForPending.isNotEmpty) {
              unawaited(
                GroupKeyDistributionService.instance
                    .processDuePendingKeyRequests(
                      currentUserId: activeUidForPending,
                    )
                    .catchError((_) => 0),
              );
            }
            final v2 = ProtocolV2Service.instance;
            final isGuest = ref.read(authProvider).isGuestActive;
            final hiddenRooms = ref.read(hiddenRoomIdsProvider);
            if (isGuest && v2.isEngineReady) {
              unawaited(
                v2
                    .teardownAtomically(
                      reason: ProtocolV2TeardownReason.guestSwitch,
                    )
                    .catchError((Object e) {
                      debugPrint(
                        '[App] Teardown v2 guest resume belum '
                        'terkonfirmasi, handle terkarantina+retry '
                        'latar: $e',
                      );
                    }),
              );
            }
            if (v2.isEnabled && !isGuest) {
              if (!v2.isEngineReady ||
                  v2.bootstrapStateNotifier.value.hasFailed) {
                final uid = ref.read(authProvider).user?.id;
                if (uid != null && uid.isNotEmpty) {
                  unawaited(() async {
                    final pendingTeardown =
                        AppLifecycleGraceCoordinator.instance.activeTeardownFuture;
                    if (pendingTeardown != null) {
                      try {
                        await pendingTeardown;
                      } catch (_) {}
                    }
                    if (!mounted || LocalMessageDatabase.instance.isDecoy) {
                      return;
                    }
                    if (ref
                        .read(autoLockControllerProvider)
                        .isLockScreenActive) {
                      return;
                    }
                    await v2.tryBootstrapForCurrentUser(uid);
                    if (!mounted || LocalMessageDatabase.instance.isDecoy) {
                      return;
                    }
                    if (ref
                        .read(autoLockControllerProvider)
                        .isLockScreenActive) {
                      return;
                    }
                    unawaited(
                      ref.read(chatRepositoryProvider).recoverStagedV2Messages(
                            isGuestMode: isGuest,
                            hiddenRoomIds: hiddenRooms,
                          ),
                    );
                  }());
                }
              } else {
                final uid = ref.read(authProvider).user?.id;
                if (v2.needsNetworkPublishSync &&
                    uid != null &&
                    uid.isNotEmpty) {
                  unawaited(
                    v2
                        .syncPendingPublishWhenOnline(uid)
                        .catchError((_) => false),
                  );
                }
                unawaited(
                  ref.read(chatRepositoryProvider).recoverStagedV2Messages(
                        isGuestMode: isGuest,
                        hiddenRoomIds: hiddenRooms,
                      ),
                );
              }
            }
          }
        } catch (_) {}
        unawaited(() async {
          try {
            unawaited(
              NotificationService.consumeAndSyncNativeMarkReadRooms()
                  .catchError((_) => 0),
            );
            final ok = await ChatRoomsNotifier.refreshRoomsWithResult(
              ref.read(chatRoomsProvider.notifier),
              forceLoading: false,
            );
            if (!ok && mounted && !LocalMessageDatabase.instance.isDecoy) {
              _resumeRetryTimer?.cancel();
              _resumeRetryTimer = Timer(const Duration(seconds: 5), () {
                if (!mounted || LocalMessageDatabase.instance.isDecoy) return;
                try {
                  unawaited(
                    ref
                        .read(chatRoomsProvider.notifier)
                        .refreshRooms(forceLoading: false),
                  );
                } catch (_) {}
              });
            }
          } catch (_) {}
        }());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final protectionController = ref.watch(screenProtectionControllerProvider);
    ref.listen<AuthState>(authProvider, (_, _) => _syncDiagnosticsGate());
    ref.listen<AsyncValue<List<ContactItem>>>(
      userContactsProvider,
      (_, _) => _syncDiagnosticsExcludedScope(),
    );
    ref.listen<Set<String>>(
      hiddenContactUserIdsProvider,
      (_, _) => _syncDiagnosticsExcludedScope(),
    );
    ref.listen<Set<String>>(
      hiddenRoomIdsProvider,
      (_, _) => _syncDiagnosticsExcludedScope(),
    );
    ref.listen<AsyncValue<List<Map<String, dynamic>>>>(
      chatRoomsProvider,
      (_, _) => _syncDiagnosticsExcludedScope(),
    );
    ref.listen<bool>(screenshotBlockProvider, (_, isBlocked) {
      _syncGlobalScreenshotBlock(isBlocked);
    });
    // Sync Notification Masking preference ke service statis (patuhi nilai persisten Master).
    ref.listen<bool>(notificationMaskingProvider, (_, _) {
      NotificationService.maskingEnabled =
          ref.read(notificationMaskingProvider.notifier).enforcedValue;
    });
    // Kontrak lifecycle panggilan & SOS untuk auto-lock.
    ref.listen<bool>(
      activeCallOverlayProvider.select((s) => s.hasActiveSession),
      (_, hasCall) {
        unawaited(
          ref.read(autoLockControllerProvider).handleLifecycleEvent(
                hasCall
                    ? AutoLockLifecycleEvent.callStarted
                    : AutoLockLifecycleEvent.callEnded,
                ref: ref,
              ),
        );
      },
    );
    ref.listen<bool>(
      sosProvider.select((s) => s.status == SOSStatus.active),
      (_, isSos) {
        unawaited(
          ref.read(autoLockControllerProvider).handleLifecycleEvent(
                isSos
                    ? AutoLockLifecycleEvent.sosStarted
                    : AutoLockLifecycleEvent.sosEnded,
                ref: ref,
              ),
        );
      },
    );

    // Tema otomatis berbasis waktu: MaterialApp menerima ThemeData final
    // yang sudah di-resolve (light/dark + palet sesuai preferensi).
    final themeData = ref.watch(resolvedThemeDataProvider);
    final themeMode = ref.watch(resolvedThemeModeProvider);
    // Tipografi sistem aplikasi di-lock ke default enterprise 'Plus Jakarta Sans'
    MekaarTypography.fontFamily = AppFontFamily.defaultFontKey;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) =>
          ref.read(autoLockControllerProvider).recordUserActivity(ref: ref),
      onPointerMove: (_) =>
          ref.read(autoLockControllerProvider).recordUserActivity(ref: ref),
      onPointerSignal: (_) =>
          ref.read(autoLockControllerProvider).recordUserActivity(ref: ref),
      child: MaterialApp(
      navigatorKey: AppNavigator.navigatorKey,
      navigatorObservers: [AppNavigator.observer, _popupObserver],
      title: 'Mekaar',
      theme: themeData,
      darkTheme: MekaarTheme.darkTheme(AppFontFamily.defaultFontKey),
      themeMode: themeMode,
      locale: const Locale('id', 'ID'),
      supportedLocales: const [
        Locale('id', 'ID'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      debugShowCheckedModeBanner: false,
      initialRoute: AppRoutes.splash,
      onGenerateRoute: AppRoutes.generateRoute,
      builder: (context, child) {
        final currentChild = child ?? const SizedBox();

        return StreamBuilder<bool>(
          stream: protectionController.captureState,
          initialData: false,
          builder: (context, captureSnapshot) {
            return StreamBuilder<Map<String, RoomScreenProtection>>(
              stream: protectionController.states,
              builder: (context, _) {
                final isCaptureActive =
                    (captureSnapshot.data ?? false) &&
                    protectionController.hasProtectedSurface;
                final hideContent = isCaptureActive || _isAppSwitcherHidden;
                return Stack(
                  children: [
                    IgnorePointer(
                      ignoring: hideContent,
                      child: ExcludeSemantics(
                        excluding: hideContent,
                        child: ActiveCallOverlay(
                          child: SosTerminalNoticeOverlay(
                            child: MekaarUpdateOverlay(
                              child: currentChild,
                            ),
                          ),
                        ),
                      ),
                    ),
                    ScreenCaptureProtectionOverlay(
                      visible: hideContent,
                      isAppSwitcherMode:
                          !isCaptureActive && _isAppSwitcherHidden,
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    ),
    );
  }
}

class _PopupRouteDepthObserver extends NavigatorObserver {
  _PopupRouteDepthObserver({required this.onChanged});

  final void Function(int delta) onChanged;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) onChanged(1);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) onChanged(-1);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) onChanged(-1);
  }
}
