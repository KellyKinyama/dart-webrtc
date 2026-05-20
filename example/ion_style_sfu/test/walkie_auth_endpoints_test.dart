// End-to-end HTTP tests for the walkie-talkie auth + /channels
// endpoints exposed by [runIonStyleSfuServer] when [walkieAuth] is
// passed in.

import 'dart:convert';
import 'dart:io';

import 'package:pure_dart_webrtc_ion_style_sfu/src/auth.dart';
import 'package:pure_dart_webrtc_ion_style_sfu/src/sfu_server.dart';
import 'package:test/test.dart';

Future<HttpClientResponse> _postJson(
  HttpClient client,
  int port,
  String path,
  Object body, {
  Map<String, String> headers = const {},
}) async {
  final req = await client.postUrl(Uri.parse('http://127.0.0.1:$port$path'));
  req.headers.contentType = ContentType.json;
  headers.forEach(req.headers.set);
  req.write(jsonEncode(body));
  return req.close();
}

Future<HttpClientResponse> _get(
  HttpClient client,
  int port,
  String path, {
  Map<String, String> headers = const {},
}) async {
  final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port$path'));
  headers.forEach(req.headers.set);
  return req.close();
}

Future<dynamic> _json(HttpClientResponse res) =>
    res.transform(utf8.decoder).join().then(jsonDecode);

void main() {
  late HttpClient client;
  late IonSfuServerHandle handle;
  late AuthService auth;

  setUp(() async {
    client = HttpClient();
    auth = AuthService(
      users: UserStore(hasher: PasswordHasher(iterations: 1000)),
      jwt: JwtCodec(secret: 'test-secret'),
    );
    handle = await runIonStyleSfuServer(
      ip: '127.0.0.1',
      port: 0,
      rtpBase: 0,
      announceIp: '127.0.0.1',
      quiet: true,
      walkieAuth: auth,
    );
  });

  tearDown(() async {
    client.close(force: true);
    await handle.close();
  });

  group('/auth/register', () {
    test('happy path returns uid + token', () async {
      final res = await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'hunter2'});
      expect(res.statusCode, equals(HttpStatus.ok));
      final j = await _json(res) as Map;
      expect(j['uid'], equals('alice'));
      expect(j['token'], isA<String>());
      expect(auth.jwt.verify(j['token'] as String), equals('alice'));
    });

    test('duplicate registration → 409', () async {
      await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'hunter2'});
      final res = await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'hunter2'});
      expect(res.statusCode, equals(HttpStatus.conflict));
      final j = await _json(res) as Map;
      expect(j['error'], equals('userExists'));
    });

    test('invalid uid → 400', () async {
      final res = await _postJson(client, handle.port, '/auth/register',
          {'uid': 'ab', 'password': 'hunter2'});
      expect(res.statusCode, equals(HttpStatus.badRequest));
      final j = await _json(res) as Map;
      expect(j['error'], equals('invalidUid'));
    });

    test('short password → 400', () async {
      final res = await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'x'});
      expect(res.statusCode, equals(HttpStatus.badRequest));
      final j = await _json(res) as Map;
      expect(j['error'], equals('invalidPassword'));
    });

    test('non-POST → 405', () async {
      final res = await _get(client, handle.port, '/auth/register');
      expect(res.statusCode, equals(HttpStatus.methodNotAllowed));
    });
  });

  group('/auth/login', () {
    test('happy path returns token', () async {
      await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'hunter2'});
      final res = await _postJson(client, handle.port, '/auth/login',
          {'uid': 'alice', 'password': 'hunter2'});
      expect(res.statusCode, equals(HttpStatus.ok));
      final j = await _json(res) as Map;
      expect(j['uid'], equals('alice'));
      expect(j['token'], isA<String>());
    });

    test('wrong password → 401', () async {
      await _postJson(client, handle.port, '/auth/register',
          {'uid': 'alice', 'password': 'hunter2'});
      final res = await _postJson(client, handle.port, '/auth/login',
          {'uid': 'alice', 'password': 'wrongpw'});
      expect(res.statusCode, equals(HttpStatus.unauthorized));
    });

    test('unknown user → 401', () async {
      final res = await _postJson(client, handle.port, '/auth/login',
          {'uid': 'ghost', 'password': 'hunter2'});
      expect(res.statusCode, equals(HttpStatus.unauthorized));
    });
  });

  group('/channels', () {
    test('requires a token', () async {
      final res = await _get(client, handle.port, '/channels');
      expect(res.statusCode, equals(HttpStatus.unauthorized));
    });

    test('rejects bad token', () async {
      final res = await _get(client, handle.port, '/channels',
          headers: {'Authorization': 'Bearer bogus.token.value'});
      expect(res.statusCode, equals(HttpStatus.unauthorized));
    });

    test('returns empty list when no peers are connected', () async {
      final token = auth.jwt.mint('alice');
      final res = await _get(client, handle.port, '/channels',
          headers: {'Authorization': 'Bearer $token'});
      expect(res.statusCode, equals(HttpStatus.ok));
      final j = await _json(res) as Map;
      expect(j['channels'], isEmpty);
    });
  });

  group('/ws/<sid> JWT gate', () {
    Future<HttpClientResponse> wsUpgrade(String path,
        {Map<String, String> headers = const {}}) async {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:${handle.port}$path'));
      req.headers.set('Connection', 'Upgrade');
      req.headers.set('Upgrade', 'websocket');
      req.headers.set('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ==');
      req.headers.set('Sec-WebSocket-Version', '13');
      headers.forEach(req.headers.set);
      return req.close();
    }

    test('rejects upgrade without token', () async {
      final res = await wsUpgrade('/ws/room1');
      expect(res.statusCode, equals(HttpStatus.unauthorized));
      final j = await _json(res) as Map;
      expect(j['error'], equals('missingToken'));
    });

    test('rejects upgrade with bad token', () async {
      final res = await wsUpgrade('/ws/room1?token=bogus.token.value');
      expect(res.statusCode, equals(HttpStatus.unauthorized));
    });

    test('accepts upgrade with valid token (101 Switching Protocols)',
        () async {
      final token = auth.jwt.mint('alice');
      final res = await wsUpgrade('/ws/room1?token=$token');
      expect(res.statusCode, equals(HttpStatus.switchingProtocols));
      // Drain the underlying socket so the test doesn't leak.
      try {
        final socket = await res.detachSocket();
        await socket.close();
      } catch (_) {}
    });
  });
}
