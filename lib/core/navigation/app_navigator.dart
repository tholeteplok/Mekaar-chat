import 'package:flutter/material.dart';

/// AppNavigator — Kunci navigator global untuk pengalihan halaman dari
/// listener event background (seperti panggilan masuk Realtime & notifikasi).
class AppNavigator {
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  static BuildContext? get currentContext => navigatorKey.currentContext;

  /// Notifier reaktif nama rute yang sedang aktif di puncak navigator stack.
  static final ValueNotifier<String?> currentRouteNameNotifier =
      ValueNotifier<String?>(null);

  /// Nama rute yang sedang aktif di puncak navigator stack
  static String? get currentRouteName => currentRouteNameNotifier.value;
  static set currentRouteName(String? value) =>
      currentRouteNameNotifier.value = value;

  /// Observer untuk melacak rute aktif secara otomatis
  static final NavigatorObserver observer = _AppNavigatorObserver();
}

class _AppNavigatorObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      AppNavigator.currentRouteName = route.settings.name;
    }
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute is PageRoute) {
      AppNavigator.currentRouteName = newRoute.settings.name;
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      AppNavigator.currentRouteName = previousRoute?.settings.name;
    }
  }
}
