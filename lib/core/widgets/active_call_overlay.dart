import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/providers/auth_provider.dart';
import '../../features/auth/providers/auto_lock_provider.dart';
import '../../features/chat/providers/call_state_provider.dart';
import '../../features/chat/providers/chat_provider.dart';
import '../../features/chat/screens/call_screen.dart';
import '../navigation/app_navigator.dart';
import '../routes/app_routes.dart';

/// Host overlay persisten tingkat aplikasi untuk panggilan suara/video aktif.
/// Merender [CallScreen] ke dalam [OverlayEntry] di `AppNavigator` agar koneksi
/// WebRTC, rute audio Bluetooth, dan renderer video tidak pernah terputus saat
/// pengguna meminimalkan layar panggilan untuk membalas obrolan.
class ActiveCallOverlay extends ConsumerStatefulWidget {
  final Widget child;

  const ActiveCallOverlay({super.key, required this.child});

  @override
  ConsumerState<ActiveCallOverlay> createState() => _ActiveCallOverlayState();
}

class _ActiveCallOverlayState extends ConsumerState<ActiveCallOverlay>
    with WidgetsBindingObserver {
  OverlayEntry? _callEntry;
  String? _entrySessionKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncEntry(ref.read(activeCallOverlayProvider));
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.paused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _callEntry?.markNeedsBuild();
        }
      });
    }
  }

  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      unawaited(
        SystemChannels.textInput
            .invokeMethod<void>('TextInput.hide')
            .then<void>((_) {}, onError: (_) {}),
      );
    } catch (_) {}
  }

  void _handleCallClosed(String roomId) {
    if (!mounted) return;
    ref.read(activeCallOverlayProvider.notifier).endSession();
    if (roomId.isNotEmpty) {
      ref.invalidate(chatCallsProvider(roomId));
      unawaited(ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false));
    }
  }

  void _removeEntry() {
    final existing = _callEntry;
    _callEntry = null;
    _entrySessionKey = null;
    if (existing != null) {
      try {
        existing.remove();
      } catch (_) {}
    }
  }

  void _syncEntry(ActiveCallOverlayState next) {
    final session = next.session;
    if (session == null) {
      _removeEntry();
      return;
    }

    if (!next.isMinimized) {
      _dismissKeyboard();
    }

    if (_callEntry != null && _entrySessionKey == session.sessionKey) {
      _callEntry?.markNeedsBuild();
      return;
    }

    _removeEntry();
    final overlay = AppNavigator.navigatorKey.currentState?.overlay;
    if (overlay == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _syncEntry(ref.read(activeCallOverlayProvider));
        }
      });
      return;
    }

    _entrySessionKey = session.sessionKey;
    _callEntry = OverlayEntry(
      builder: (_) => Consumer(
        builder: (overlayContext, entryRef, _) {
          final currentState = entryRef.watch(activeCallOverlayProvider);
          final activeSession = currentState.session;
          if (activeSession == null) {
            return const SizedBox.shrink();
          }

          final isDuress = entryRef.watch(
            authProvider.select((s) => s.isDuressActive),
          );
          final routeName = AppNavigator.currentRouteName;
          final isPinRoute =
              routeName == AppRoutes.pin || routeName == AppRoutes.splash;
          final isLockScreen =
              entryRef.read(autoLockControllerProvider).isLockScreenActive;
          final hideMiniOverlay =
              currentState.isMinimized && (isDuress || isPinRoute || isLockScreen);

          return CallScreen(
            key: ValueKey<String>(activeSession.sessionKey),
            callId: activeSession.callId,
            roomId: activeSession.roomId,
            chatName: activeSession.chatName,
            callerId: activeSession.callerId,
            receiverId: activeSession.receiverId,
            isCaller: activeSession.isCaller,
            callType: activeSession.callType,
            isMinimized: currentState.isMinimized,
            hideMiniOverlay: hideMiniOverlay,
            onMinimize: () =>
                entryRef.read(activeCallOverlayProvider.notifier).minimize(),
            onMaximize: () =>
                entryRef.read(activeCallOverlayProvider.notifier).maximize(),
            onCallClosed: () => _handleCallClosed(activeSession.roomId),
          );
        },
      ),
    );
    overlay.insert(_callEntry!);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _removeEntry();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ActiveCallOverlayState>(activeCallOverlayProvider, (_, next) {
      _syncEntry(next);
    });

    return widget.child;
  }
}
