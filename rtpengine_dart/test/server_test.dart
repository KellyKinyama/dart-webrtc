import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:rtpengine_dart/rtpengine_dart.dart';
import 'package:test/test.dart';

const _sdp = 'v=0\r\n'
    'o=- 1 1 IN IP4 10.8.8.8\r\n'
    's=-\r\n'
    'c=IN IP4 10.8.8.8\r\n'
    't=0 0\r\n'
    'm=audio 30002 RTP/AVP 0\r\n';

void main() {
  late MediaProxyServer server;
  final http = HttpClient();
  var base = 43000;

  Future<void> start({String? token}) async {
    base += 100;
    server = MediaProxyServer(
      config: MediaProxyServerConfig(
        controlAddress: InternetAddress.loopbackIPv4,
        controlPort: 0,
        authToken: token,
        heartbeat: const Duration(milliseconds: 100),
      ),
      proxy: MediaProxy(
        advertiseAddress: InternetAddress.loopbackIPv4,
        bindAddress: InternetAddress.loopbackIPv4,
        portMin: base,
        portMax: base + 99,
      ),
    );
    await server.start();
  }

  tearDown(() => server.stop());
  tearDownAll(() => http.close(force: true));

  Future<(int, Object?)> call(
    String method,
    String path, {
    Object? body,
    String? token,
  }) async {
    final req = await http.openUrl(method, server.url.resolve(path));
    if (token != null) req.headers.set('authorization', 'Bearer $token');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    final isJson = res.headers.contentType?.mimeType == 'application/json';
    return (res.statusCode, isJson ? jsonDecode(text) : text);
  }

  test('the sip_media surface: offer, answer, inspect, delete', () async {
    await start();
    expect(await call('GET', '/ping'), (200, 'pong'));
    final (s1, offer) = await call('POST', '/calls/c%201/offer',
        body: {'fromTag': 'A', 'sdp': _sdp});
    expect(s1, 200);
    expect((offer! as Map)['sdp'], contains('c=IN IP4 127.0.0.1'));
    final (s2, answer) = await call('POST', '/calls/c%201/answer',
        body: {'fromTag': 'A', 'toTag': 'B', 'sdp': _sdp});
    expect(s2, 200);
    expect((answer! as Map)['sdp'], isNot(contains('10.8.8.8')));

    expect((await call('GET', '/calls')).$2, {
      'calls': ['c 1'],
      'callIds': ['c 1'],
    });
    final (_, detail) = await call('GET', '/calls/c%201');
    expect((detail! as Map)['legStats'], contains('B'));
    final (_, stats) = await call('GET', '/calls/c%201/stats');
    expect(((stats! as Map)['legs'] as Map).keys, ['A', 'B']);

    expect(
      (await call('POST', '/calls/c%201/legs/A/block/media')).$2,
      {'ok': true},
    );
    expect((await call('POST', '/calls/c%201/legs/Z/block/media')).$1, 404);
    expect((await call('GET', '/stats')).$2, containsPair('calls', 1));

    expect((await call('DELETE', '/calls/c%201')).$2, {
      'deleted': ['c 1'],
    });
    expect((await call('DELETE', '/calls/c%201')).$2, {'deleted': []});
  });

  test('the anchoring examples\' surface', () async {
    await start();
    final (status, body) = await call('POST', '/anchor/offer',
        body: {'callId': 'x', 'fromTag': 'A', 'sdp': _sdp});
    expect(status, 200);
    expect((body! as Map)['rewrittenSdp'], (body as Map)['sdp']);
  });

  test('errors are {"error": ...}', () async {
    await start();
    for (final (method, path, body, status) in [
      ('POST', '/calls/x/offer', {'sdp': _sdp}, 400),
      ('POST', '/calls/x/offer', {'fromTag': 'A', 'sdp': 'nope'}, 400),
      (
        'POST',
        '/calls/x/offer',
        {
          'fromTag': 'A',
          'sdp': _sdp,
          'flags': {'transportProtocol': 'UDP/TLS/RTP/SAVPF'},
        },
        501
      ),
      (
        'POST',
        '/calls/x/answer',
        {'fromTag': 'A', 'toTag': 'B', 'sdp': _sdp},
        404
      ),
      ('GET', '/calls/nope', null, 404),
      ('GET', '/nothing', null, 404),
    ]) {
      final (s, b) = await call(method, path, body: body);
      expect(s, status, reason: '$method $path $body');
      expect((b! as Map)['error'], isA<String>());
    }
  });

  test('a token is required when configured', () async {
    await start(token: 'secret');
    expect((await call('GET', '/ping')).$1, 401);
    expect((await call('GET', '/ping', token: 'wrong')).$1, 401);
    expect((await call('GET', '/ping', token: 'secret')).$1, 200);
  });

  test('events: live, heartbeats, resumed with Last-Event-ID', () async {
    await start();
    Future<List<String>> read({String? lastId, required int frames}) async {
      final req = await http.getUrl(server.url.resolve('/events'));
      if (lastId != null) req.headers.set('Last-Event-ID', lastId);
      final res = await req.close();
      expect(res.headers.contentType?.mimeType, 'text/event-stream');
      final out = <String>[];
      final done = Completer<void>();
      final buf = StringBuffer();
      final sub = res.transform(utf8.decoder).listen((chunk) {
        buf.write(chunk);
        final parts = buf.toString().split('\n\n');
        buf
          ..clear()
          ..write(parts.removeLast());
        out.addAll(parts.where((p) => !p.startsWith(':')));
        if (out.length >= frames && !done.isCompleted) done.complete();
      });
      await done.future.timeout(const Duration(seconds: 5));
      await sub.cancel();
      return out;
    }

    final live = read(frames: 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (final id in ['a', 'b']) {
      await call('POST', '/calls/$id/offer',
          body: {'fromTag': 'A', 'sdp': _sdp});
      await call('DELETE', '/calls/$id');
    }
    final frames = await live;
    expect(frames.first, contains('event: call.deleted'));
    expect(frames.first, contains('"callId":"a"'));
    expect(frames.first, contains('"reason":"deleted"'));

    final firstId =
        RegExp(r'^id: (\S+)', multiLine: true).firstMatch(frames.first)![1];
    final resumed = await read(lastId: firstId, frames: 1);
    expect(resumed.single, contains('"callId":"b"'));
  });
}
