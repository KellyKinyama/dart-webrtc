// App-wide session state: server config, auth token, persistence.

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSession extends ChangeNotifier {
  String _serverUrl = '';
  String? _uid;
  String? _token;

  String get serverUrl => _serverUrl;
  String? get uid => _uid;
  String? get token => _token;
  bool get isAuthenticated => _token != null && _uid != null;

  Uri? get httpBase {
    if (_serverUrl.isEmpty) return null;
    try {
      return Uri.parse(_serverUrl);
    } catch (_) {
      return null;
    }
  }

  /// Build the WS URI for a given channel id.
  Uri? wsForChannel(String sid) {
    final base = httpBase;
    if (base == null || _token == null) return null;
    final scheme = base.scheme == 'https' ? 'wss' : 'ws';
    return Uri(
      scheme: scheme,
      host: base.host,
      port: base.hasPort ? base.port : (scheme == 'wss' ? 443 : 80),
      path: '/ws/$sid',
      queryParameters: {'token': _token!},
    );
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    _serverUrl = p.getString('serverUrl') ?? '';
    _uid = p.getString('uid');
    _token = p.getString('token');
    notifyListeners();
  }

  Future<void> setServerUrl(String url) async {
    _serverUrl = url.trim();
    final p = await SharedPreferences.getInstance();
    await p.setString('serverUrl', _serverUrl);
    notifyListeners();
  }

  Future<void> setAuth(String uid, String token) async {
    _uid = uid;
    _token = token;
    final p = await SharedPreferences.getInstance();
    await p.setString('uid', uid);
    await p.setString('token', token);
    notifyListeners();
  }

  Future<void> signOut() async {
    _uid = null;
    _token = null;
    final p = await SharedPreferences.getInstance();
    await p.remove('uid');
    await p.remove('token');
    notifyListeners();
  }
}
