import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:logger/logger.dart';

/// PermissionsHelper — Centralize semua permission request logic.
/// Screen tidak boleh memanggil Permission.xxx langsung; pakai helper ini.
class PermissionsHelper {
  PermissionsHelper._();

  static final Logger _logger = Logger();

  // ─────────────────────────────────────────
  // SOS Permissions (Location + Mic + Camera)
  // ─────────────────────────────────────────

  /// Request semua izin yang dibutuhkan fitur SOS.
  /// Mengembalikan map status setiap permission.
  static Future<Map<Permission, PermissionStatus>> requestSOSPermissions() async {
    _logger.i('PermissionsHelper: Requesting SOS permissions...');
    final statuses = await [
      Permission.location,
      Permission.microphone,
      Permission.camera,
    ].request();
    _logger.i('PermissionsHelper: SOS permissions result: $statuses');
    return statuses;
  }

  /// Cek apakah semua permission SOS sudah granted (tanpa request).
  static Future<bool> hasAllSOSPermissions() async {
    final location = await Permission.location.isGranted;
    final mic = await Permission.microphone.isGranted;
    final camera = await Permission.camera.isGranted;
    return location && mic && camera;
  }

  // ─────────────────────────────────────────
  // Individual Checks
  // ─────────────────────────────────────────

  static Future<bool> hasMicPermission() async {
    return await Permission.microphone.isGranted;
  }

  static Future<bool> hasLocationPermission() async {
    return await Permission.location.isGranted;
  }

  static Future<bool> hasCameraPermission() async {
    return await Permission.camera.isGranted;
  }

  /// Cek apakah izin Bluetooth Connect (Android 12+) sudah digrant.
  /// Pada platform non-Android mengembalikan true (tidak diperlukan).
  static Future<bool> hasBluetoothConnectPermission() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      return await Permission.bluetoothConnect.isGranted;
    } catch (_) {
      return true;
    }
  }

  // ─────────────────────────────────────────
  // Individual Requests
  // ─────────────────────────────────────────

  static Future<bool> requestMic() async {
    final status = await Permission.microphone.request();
    return status.isGranted;
  }

  static Future<bool> requestLocation() async {
    final status = await Permission.location.request();
    return status.isGranted;
  }

  static Future<bool> requestCamera() async {
    final status = await Permission.camera.request();
    return status.isGranted;
  }

  /// Minta izin Bluetooth Connect (Android 12+) secara non-blocking untuk routing earphone.
  static Future<bool> requestBluetoothConnect() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final status = await Permission.bluetoothConnect.request();
      return status.isGranted;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> isBluetoothConnectPermanentlyDenied() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await Permission.bluetoothConnect.isPermanentlyDenied;
    } catch (_) {
      return false;
    }
  }

  // ─────────────────────────────────────────
  // Open App Settings (jika user sudah deny permanently)
  // ─────────────────────────────────────────

  static Future<void> openSettings() async {
    await openAppSettings();
  }

  /// Cek apakah permission sudah permanently denied (perlu buka settings)
  static Future<bool> isMicPermanentlyDenied() async {
    return await Permission.microphone.isPermanentlyDenied;
  }

  static Future<bool> isCameraPermanentlyDenied() async {
    return await Permission.camera.isPermanentlyDenied;
  }

  static Future<bool> isLocationPermanentlyDenied() async {
    return await Permission.location.isPermanentlyDenied;
  }
}
