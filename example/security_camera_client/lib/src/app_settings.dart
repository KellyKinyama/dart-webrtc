import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent app settings. Server URL, bearer token, camera label,
/// preferred capture resolution. Stored in SharedPreferences.
class AppSettings extends ChangeNotifier {
  static const _kServerUrl = 'serverUrl';
  static const _kToken = 'token';
  static const _kCameraName = 'cameraName';
  static const _kWidth = 'captureWidth';
  static const _kHeight = 'captureHeight';
  static const _kFps = 'captureFps';

  String serverUrl = '';
  String token = '';
  String cameraName = 'camera';
  int captureWidth = 640;
  int captureHeight = 480;
  int captureFps = 24;

  bool get isConfigured {
    final trimmed = serverUrl.trim();
    if (!RegExp(r'^https?://').hasMatch(trimmed)) return false;
    final u = Uri.tryParse(trimmed);
    return u != null && u.host.isNotEmpty;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = prefs.getString(_kServerUrl) ?? '';
    token = prefs.getString(_kToken) ?? '';
    cameraName = prefs.getString(_kCameraName) ?? 'camera';
    captureWidth = prefs.getInt(_kWidth) ?? 640;
    captureHeight = prefs.getInt(_kHeight) ?? 480;
    captureFps = prefs.getInt(_kFps) ?? 24;
    notifyListeners();
  }

  Future<void> save({
    required String serverUrl,
    required String token,
    required String cameraName,
    required int captureWidth,
    required int captureHeight,
    required int captureFps,
  }) async {
    this.serverUrl = serverUrl.trim();
    this.token = token.trim();
    this.cameraName = cameraName.trim().isEmpty ? 'camera' : cameraName.trim();
    this.captureWidth = captureWidth;
    this.captureHeight = captureHeight;
    this.captureFps = captureFps;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kServerUrl, this.serverUrl);
    await prefs.setString(_kToken, this.token);
    await prefs.setString(_kCameraName, this.cameraName);
    await prefs.setInt(_kWidth, captureWidth);
    await prefs.setInt(_kHeight, captureHeight);
    await prefs.setInt(_kFps, captureFps);
    notifyListeners();
  }

  /// Returns the absolute WHIP ingest URL, e.g.
  /// `http://host:8080/whip?name=<camera>`.
  Uri get whipUri {
    final base = Uri.parse(serverUrl);
    final basePath =
        base.path.endsWith('/') ? '${base.path}whip' : '${base.path}/whip';
    return base.replace(
      path: basePath,
      queryParameters: {'name': cameraName},
    );
  }
}
