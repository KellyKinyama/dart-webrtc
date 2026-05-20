// HTTP client for the walkie-talkie SFU's auth + channels endpoints.

import 'dart:convert';

import 'package:http/http.dart' as http;

class WalkieApiException implements Exception {
  final int statusCode;
  final String code;
  final String message;
  WalkieApiException(this.statusCode, this.code, this.message);
  @override
  String toString() => 'WalkieApiException($statusCode, $code): $message';
}

class AuthResult {
  final String uid;
  final String token;
  AuthResult(this.uid, this.token);
}

class ChannelInfo {
  final String sid;
  final int peerCount;
  final List<String> peers;
  ChannelInfo({
    required this.sid,
    required this.peerCount,
    required this.peers,
  });

  factory ChannelInfo.fromJson(Map<String, dynamic> j) => ChannelInfo(
    sid: j['sid'] as String,
    peerCount: (j['peerCount'] as num).toInt(),
    peers: (j['peers'] as List? ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
  );
}

class WalkieApi {
  /// Base URL like `http://10.0.0.5:9090`. No trailing slash.
  final Uri baseUri;
  final http.Client _http;

  WalkieApi(this.baseUri, {http.Client? client})
    : _http = client ?? http.Client();

  Uri _u(String path) => baseUri.replace(path: path);

  Future<AuthResult> register(String uid, String password) =>
      _auth('/auth/register', uid, password);

  Future<AuthResult> login(String uid, String password) =>
      _auth('/auth/login', uid, password);

  Future<AuthResult> _auth(String path, String uid, String password) async {
    final res = await _http.post(
      _u(path),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'uid': uid, 'password': password}),
    );
    final body = _decode(res);
    if (res.statusCode == 200) {
      return AuthResult(body['uid'] as String, body['token'] as String);
    }
    throw WalkieApiException(
      res.statusCode,
      (body['error'] ?? 'unknown') as String,
      (body['message'] ?? '') as String,
    );
  }

  Future<List<ChannelInfo>> listChannels(String token) async {
    final res = await _http.get(
      _u('/channels'),
      headers: {'authorization': 'Bearer $token'},
    );
    final body = _decode(res);
    if (res.statusCode != 200) {
      throw WalkieApiException(
        res.statusCode,
        (body['error'] ?? 'unknown') as String,
        (body['message'] ?? '') as String,
      );
    }
    final raw = (body['channels'] as List? ?? const []);
    return [
      for (final c in raw) ChannelInfo.fromJson(c as Map<String, dynamic>),
    ];
  }

  Map<String, dynamic> _decode(http.Response res) {
    if (res.body.isEmpty) return const {};
    try {
      final v = jsonDecode(res.body);
      return v is Map<String, dynamic> ? v : const {};
    } catch (_) {
      return const {};
    }
  }

  void close() => _http.close();
}
