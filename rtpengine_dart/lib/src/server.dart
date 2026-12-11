import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'events.dart';
import 'media_proxy.dart';

final class MediaProxyServerConfig {
  const MediaProxyServerConfig({
    required this.controlAddress,
    this.controlPort = 8086,
    this.authToken,
    this.heartbeat = const Duration(seconds: 15),
  });

  final InternetAddress controlAddress;

  /// 0 picks a free port ([MediaProxyServer.url] tells which).
  final int controlPort;

  /// When set, every request needs `Authorization: Bearer <token>`.
  final String? authToken;

  /// How often `GET /events` sends a `: ping` comment.
  final Duration heartbeat;
}

/// The REST control API of a [MediaProxy] (plain HTTP: bind it to
/// loopback or a private network). Errors are `{"error": "..."}`.
///
/// | | |
/// |---|---|
/// | `GET /ping` | `pong` |
/// | `GET /stats` | counters |
/// | `GET /events` | server-sent events; `Last-Event-ID` resumes |
/// | `GET /calls` | `{"calls": [ids], "callIds": [ids]}` |
/// | `POST /calls/{id}/offer` | `{fromTag, sdp, flags?}` → `{sdp}` |
/// | `POST /calls/{id}/answer` | `{fromTag, toTag, sdp, flags?}` → `{sdp}` |
/// | `POST /anchor/offer`, `/anchor/answer` | the same with `callId` in the body; also `rewrittenSdp` |
/// | `GET /calls/{id}` | `{callId, createdAt, legStats}` |
/// | `GET /calls/{id}/stats` | `{callId, legs}` |
/// | `DELETE /calls/{id}` | optional `{tag}`: → `{deleted: [...]}`, idempotent |
/// | `POST /calls/{id}/legs/{tag}/(block\|unblock)/(media\|dtmf)` | `{ok}` |
/// | `POST /calls/{id}/recording/(start\|stop)` | `{ok, path}` (pcap) |
/// | `POST /calls/{id}/dtmf` | `{tag, event, durationMs?, volume?}` → `{ok}` |
final class MediaProxyServer {
  MediaProxyServer({required this.config, required this.proxy, this.onLog});

  final MediaProxyServerConfig config;
  final MediaProxy proxy;
  final void Function(String message)? onLog;

  HttpServer? _server;
  final Set<HttpResponse> _streams = {};

  /// The control API's base URL, e.g. `http://127.0.0.1:8086/`.
  Uri get url {
    final s = _server;
    if (s == null) throw StateError('not started');
    return Uri(
      scheme: 'http',
      host: config.controlAddress.address,
      port: s.port,
      path: '/',
    );
  }

  Future<void> start() async {
    final s = await HttpServer.bind(config.controlAddress, config.controlPort);
    _server = s;
    s.listen((req) => unawaited(_handle(req)));
  }

  Future<void> stop() async {
    for (final r in _streams.toList()) {
      try {
        await r.close();
      } on Object {
        // Already gone.
      }
    }
    await _server?.close(force: true);
    await proxy.close();
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final token = config.authToken;
      if (token != null && !_authorized(req, token)) {
        return await _error(req, 401, 'unauthorized');
      }
      final segs = req.uri.pathSegments.where((s) => s.isNotEmpty).toList();
      switch ((req.method, segs)) {
        case ('GET', ['ping']):
          req.response
            ..headers.contentType = ContentType.text
            ..write('pong');
          return await req.response.close();
        case ('GET', ['stats']):
          return await _json(req, proxy.stats());
        case ('GET', ['events']):
          return await _events(req);
        case ('GET', ['calls']):
          final ids = proxy.callIds;
          return await _json(req, {'calls': ids, 'callIds': ids});
        case ('POST', ['anchor', final kind]) when _oa(kind):
          final body = await _body(req);
          final sdp = await _offerAnswer(kind, _str(body, 'callId'), body);
          return await _json(req, {'sdp': sdp, 'rewrittenSdp': sdp});
        case ('POST', ['calls', final id, final kind]) when _oa(kind):
          final sdp = await _offerAnswer(kind, id, await _body(req));
          return await _json(req, {'sdp': sdp});
        case ('GET', ['calls', final id]):
          final d = proxy.describe(id);
          if (d == null) return await _error(req, 404, 'Unknown call');
          return await _json(req, d);
        case ('GET', ['calls', final id, 'stats']):
          final d = proxy.describe(id);
          if (d == null) return await _error(req, 404, 'Unknown call');
          return await _json(req, {'callId': id, 'legs': d['legStats']});
        case ('DELETE', ['calls', final id]):
          final body = await _body(req);
          final tag = _optStr(body, 'tag') ??
              _optStr(body, 'toTag') ??
              _optStr(body, 'fromTag');
          return await _json(req, {
            'deleted': await proxy.delete(id, tag: tag),
          });
        case ('POST', ['calls', final id, 'legs', final tag, final a, final k])
            when (a == 'block' || a == 'unblock') &&
                (k == 'media' || k == 'dtmf'):
          proxy.block(id, tag, dtmf: k == 'dtmf', blocked: a == 'block');
          return await _json(req, {'ok': true});
        case ('POST', ['calls', final id, 'recording', 'start']):
          return await _json(req, {
            'ok': true,
            'path': await proxy.startRecording(id),
          });
        case ('POST', ['calls', final id, 'recording', 'stop']):
          final path = await proxy.stopRecording(id);
          return await _json(req, {'ok': true, if (path != null) 'path': path});
        case ('POST', ['calls', final id, 'dtmf']):
          final body = await _body(req);
          await proxy.injectDtmf(
            id,
            tag: _str(body, 'tag'),
            event: _str(body, 'event'),
            durationMs: _optInt(body, 'durationMs') ?? 200,
            volume: _optInt(body, 'volume') ?? 10,
          );
          return await _json(req, {'ok': true});
      }
      await _error(req, 404, 'Not Found');
    } on MediaProxyException catch (e) {
      await _error(req, e.status, e.message);
    } on FormatException catch (e) {
      await _error(req, 400, e.message);
    } catch (e) {
      onLog?.call('media_proxy: ${req.method} ${req.uri.path}: $e');
      try {
        await _error(req, 500, '$e');
      } on Object {
        // The response was already under way.
      }
    }
  }

  static bool _oa(String kind) => kind == 'offer' || kind == 'answer';

  Future<String> _offerAnswer(
    String kind,
    String callId,
    Map<String, Object?> body,
  ) {
    final flags = OfferAnswerFlags.fromJson(switch (body['flags']) {
      null => null,
      final Map<String, Object?> m => m,
      _ => throw const FormatException('flags must be an object'),
    });
    return kind == 'offer'
        ? proxy.offer(
            callId: callId,
            fromTag: _str(body, 'fromTag'),
            sdp: _str(body, 'sdp'),
            flags: flags,
          )
        : proxy.answer(
            callId: callId,
            fromTag: _str(body, 'fromTag'),
            toTag: _str(body, 'toTag'),
            sdp: _str(body, 'sdp'),
            flags: flags,
          );
  }

  Future<void> _events(HttpRequest req) async {
    final res = req.response
      ..bufferOutput = false
      ..headers.contentType = ContentType('text', 'event-stream')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    _streams.add(res);
    final done = Completer<void>();
    void write(String s) {
      if (done.isCompleted) return;
      try {
        res.write(s);
      } on Object {
        if (!done.isCompleted) done.complete();
      }
    }

    // Subscribe before replaying so nothing falls in between.
    final buffered = <MediaEvent>[];
    var replaying = true;
    final sub = proxy.events.stream.listen((e) {
      replaying ? buffered.add(e) : write(e.toSse());
    });
    final last = req.headers.value('last-event-id');
    write(': rtpengine_dart events\n\n');
    final replay = proxy.events.since(last);
    for (final e in replay) {
      write(e.toSse());
    }
    final lastId = replay.lastOrNull?.id ?? last;
    for (final e in buffered) {
      if (lastId == null || e.id.compareTo(lastId) > 0) write(e.toSse());
    }
    replaying = false;
    final ping = Timer.periodic(config.heartbeat, (_) => write(': ping\n\n'));
    unawaited(res.done.then((_) {}, onError: (Object _) {}).whenComplete(() {
      if (!done.isCompleted) done.complete();
    }));
    await done.future;
    ping.cancel();
    await sub.cancel();
    _streams.remove(res);
  }

  static bool _authorized(HttpRequest req, String token) {
    final h = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final want = 'Bearer $token';
    if (h.length != want.length) return false;
    var diff = 0;
    for (var i = 0; i < h.length; i++) {
      diff |= h.codeUnitAt(i) ^ want.codeUnitAt(i);
    }
    return diff == 0;
  }

  static Future<Map<String, Object?>> _body(HttpRequest req) async {
    final bytes = <int>[];
    await for (final chunk in req) {
      bytes.addAll(chunk);
      if (bytes.length > 1 << 20) {
        throw const FormatException('the body is larger than 1 MiB');
      }
    }
    if (bytes.isEmpty) return const {};
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('the body is not JSON');
    }
    if (j is! Map<String, Object?>) {
      throw const FormatException('the body must be a JSON object');
    }
    return j;
  }

  static String _str(Map<String, Object?> body, String name) =>
      _optStr(body, name) ?? (throw FormatException('$name is required'));

  static String? _optStr(Map<String, Object?> body, String name) =>
      switch (body[name]) {
        null => null,
        final String s when s.isNotEmpty => s,
        _ => throw FormatException('$name must be a non-empty string'),
      };

  static int? _optInt(Map<String, Object?> body, String name) =>
      switch (body[name]) {
        null => null,
        final int i => i,
        _ => throw FormatException('$name must be an integer'),
      };

  static Future<void> _json(HttpRequest req, Object body) async {
    req.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await req.response.close();
  }

  static Future<void> _error(
      HttpRequest req, int status, String message) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({'error': message}));
    await req.response.close();
  }
}
