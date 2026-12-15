// WebSocket + JSON signaling for the ion-style SFU.
//
// Each session runs in its own [SessionShard] worker isolate; this
// file is the main-isolate edge that maps WebSocket frames to RPCs
// against the right shard and demultiplexes shard events back to the
// owning WebSocket.
//
// Protocol (one message per JSON object, TEXT frames):
//
//   client -> server  {"type":"join",   "sid":"room",  "uid":"alice"}
//   client -> server  {"type":"offer",  "target":"pub","sdp":"..."}
//   server -> client  {"type":"answer", "target":"pub","sdp":"..."}
//
//   server -> client  {"type":"offer",  "target":"sub","sdp":"..."}
//   client -> server  {"type":"answer", "target":"sub","sdp":"..."}
//
//   either direction  {"type":"trickle","target":"pub|sub",
//                      "candidate":"...", "sdpMid":"0", "sdpMLineIndex":0}
//
//   server -> client  {"type":"peer-joined", "uid":"bob"}
//   server -> client  {"type":"peer-left",   "uid":"bob"}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pure_dart_webrtc_ion_style_sfu/ion_style_sfu.dart';
import 'auth.dart';

/// Hard cap on a single inbound WebSocket signaling frame. SDPs in
/// the 8-16 KB range are normal for simulcast offers; ICE trickles
/// are tiny. 256 KB leaves head-room for ridiculous browser quirks
/// while still blocking a client from streaming GBs into our
/// `jsonDecode`. Frames over the cap close the socket.
const int _maxSignalingFrameBytes = 256 * 1024;

/// Sliding-window rate limit on inbound signaling messages, per WS.
/// A real client sends one offer + a handful of trickles + one
/// answer; even with restarts it never approaches this rate. Bursts
/// past the cap close the socket.
const int _maxSignalingMsgsPerWindow = 64;
const Duration _signalingRateWindow = Duration(seconds: 5);

/// Hard cap on identifiers we put into the routing maps. The shard
/// uses these as JSON keys and as map keys, so unbounded strings are
/// a memory-DoS vector even before they hit any media path.
const int _maxIdLen = 128;

/// Conservative WS keepalive. Dart sets up matching pong handling on
/// both sides automatically. Without it a half-open TCP connection
/// (laptop lid closed, hard NAT timeout) keeps the peer alive on the
/// server forever.
const Duration _wsPingInterval = Duration(seconds: 20);

/// Returns true iff [s] is a non-empty, length-bounded ASCII id
/// containing only `[A-Za-z0-9._:\-]`. Rejects control chars,
/// whitespace, NULs, surrogate pairs, and path-traversal sequences.
bool _isValidId(String s) {
  if (s.isEmpty || s.length > _maxIdLen) return false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final ok = (c >= 0x30 && c <= 0x39) || // 0-9
        (c >= 0x41 && c <= 0x5a) || // A-Z
        (c >= 0x61 && c <= 0x7a) || // a-z
        c == 0x2d || // -
        c == 0x2e || // .
        c == 0x3a || // :
        c == 0x5f; // _
    if (!ok) return false;
  }
  return true;
}

/// Constant-time comparison of two UTF-8 strings. Used for the bearer
/// token check so an attacker can't recover the token character by
/// character via response-time differences.
bool _constantTimeEquals(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  // Pad the shorter side to avoid leaking the real length when the
  // attacker submits a token of the wrong size.
  final n = ab.length > bb.length ? ab.length : bb.length;
  var diff = ab.length ^ bb.length;
  for (var i = 0; i < n; i++) {
    final x = i < ab.length ? ab[i] : 0;
    final y = i < bb.length ? bb[i] : 0;
    diff |= x ^ y;
  }
  return diff == 0;
}

/// Lifecycle handle returned by [runIonStyleSfuServer].
class IonSfuServerHandle {
  final HttpServer http;
  final ShardedSfu sharded;
  final ClusterCoordinator? cluster;
  IonSfuServerHandle(this.http, this.sharded, [this.cluster]);

  int get port => http.port;

  /// Phase 26 — once true, /healthz returns 503 and new /ws/
  /// upgrade requests are rejected with 503. Existing WebSocket
  /// sessions keep running so peers can finish their calls. Set via
  /// [drain] or the POST /admin/drain endpoint.
  bool draining = false;

  /// Phase 26 — mark the node as draining (no new sessions, no new
  /// peers). Idempotent. Does not close existing sockets; pair with
  /// [close] once the operator's drain window has elapsed.
  void drain() {
    draining = true;
  }

  Future<void> close() async {
    await http.close(force: true);
    await sharded.close();
    await cluster?.close();
  }
}

Future<IonSfuServerHandle> runIonStyleSfuServer({
  String ip = '0.0.0.0',
  int port = 9090,
  int rtpBase = 51000,
  String? announceIp,
  bool quiet = false,
  // Phase 10 — production knobs.
  String? authToken,
  int maxPeersPerRoom = 0,
  int maxRooms = 0,
  // Phase 12 — cluster knobs. Pass [clusterPeers] (including this
  // node) to enable SFU-to-SFU cascade over UDP. [selfClusterId] must
  // match exactly one entry's id; [relayPort] is the local UDP port
  // the relay hub binds; [relaySecret] enables HMAC-SHA256 framing.
  Iterable<ClusterPeer> clusterPeers = const [],
  String? selfClusterId,
  int? relayPort,
  String? relaySecret,
  // Phase 15 — when non-null, every shard's worker periodically
  // closes cascade bridges that haven't seen any inbound traffic for
  // this many milliseconds. Surfaces as a `bridgeClosed` event so the
  // coordinator reclaims the UDP hub endpoint exactly as it would for
  // a remote `bye`.
  int? bridgeIdleTimeoutMs,
  // Phase 19 — when non-null, every established cascade bridge emits
  // a relay-level ping every this many milliseconds. Pair with
  // [bridgeIdleTimeoutMs] (typically keepalive < timeout / 2) so
  // healthy-but-silent media bridges (e.g. audio paused) are not
  // wrongly torn down.
  int? bridgeKeepaliveMs,
  // Phase 23 — give up on an upstream bridge after this many
  // consecutive reconnect failures. Null = retry forever (the
  // pre-Phase-23 default).
  int? upstreamReconnectMaxAttempts,
  // Phase 25 — node-wide cap on simultaneous sessions. Null = no cap.
  int? maxSessions,
  // Phase 25 — per-session cap on simultaneous peers. Null = no cap.
  int? maxPeersPerSession,
  // Phase 29 — when non-null, every shard's worker periodically
  // closes itself with reason 'idle' if it has been fully empty
  // (no peers, no cascade bridges) for this many milliseconds.
  // Independent of [bridgeIdleTimeoutMs] which only reaps silent
  // bridges within a session.
  int? idleSessionTimeoutMs,
  // Phase 26 — when true, install SIGINT/SIGTERM handlers that
  // call [IonSfuServerHandle.drain] (first signal) then [close]
  // (second signal). Off by default so tests don't fight the
  // process-wide signal listeners.
  bool installSignalHandlers = false,
  // Phase 27 — caller-supplied structured logger. When null we
  // build a [Logger] using stdout/stderr (or [Logger.silent] when
  // [quiet] is true) so the operator-visible behaviour is unchanged.
  Logger? logger,
  // STUN / TURN URLs propagated to every Publisher / Subscriber
  // `RTCPeerConnection` so they gather server-reflexive (`srflx`)
  // candidates in addition to the host candidate. Empty by default;
  // pass e.g. `['stun:stun.l.google.com:19302']` to enable.
  Iterable<String> iceServerUrls = const [],
  // Walkie-talkie auth — when non-null, exposes /auth/register,
  // /auth/login, /channels and requires a valid JWT on /ws/*.
  AuthService? walkieAuth,
}) async {
  final log = logger ?? (quiet ? Logger.silent() : Logger());
  final bindAddr = InternetAddress(ip);
  final advertisedIp = announceIp ??
      ((ip == '0.0.0.0' || ip == '::' || ip.isEmpty)
          ? (await _firstNonLoopbackIPv4() ?? '127.0.0.1')
          : ip);

  final sharded = ShardedSfu(ShardConfigTemplate(
    bindAddress: ip,
    rtpBasePort: rtpBase,
    announceAddress: advertisedIp,
    quiet: quiet,
    bridgeIdleTimeoutMs: bridgeIdleTimeoutMs,
    bridgeKeepaliveMs: bridgeKeepaliveMs,
    maxSessions: maxSessions,
    maxPeersPerSession: maxPeersPerSession,
    idleSessionTimeoutMs: idleSessionTimeoutMs,
    iceServerUrls: iceServerUrls.toList(growable: false),
  ));

  // Optional cluster wiring — hub + locator now; coordinator is
  // constructed *after* the WS routers attach to `sharded.onEvent`,
  // because the coordinator wraps that callback to also dispatch
  // CascadeOutboundEvents into the UDP hub.
  ClusterCoordinator? cluster;
  RoomLocator? locator;
  UdpRelayHub? hub;
  List<ClusterPeer>? peersList;
  if (clusterPeers.isNotEmpty) {
    if (selfClusterId == null || selfClusterId.isEmpty) {
      throw ArgumentError(
        'selfClusterId is required when clusterPeers is non-empty',
      );
    }
    if (relayPort == null) {
      throw ArgumentError(
        'relayPort is required when clusterPeers is non-empty',
      );
    }
    peersList = clusterPeers.toList(growable: false);
    if (!peersList.any((p) => p.id == selfClusterId)) {
      throw ArgumentError(
        'selfClusterId "$selfClusterId" must match one of clusterPeers',
      );
    }
    locator = RoomLocator(selfId: selfClusterId, peers: peersList);
    hub = await UdpRelayHub.bind(
      bindAddress: bindAddr,
      port: relayPort,
      secret: relaySecret,
    );
  }

  // Per-session bookkeeping for routing shard events back to the right
  // WebSocket(s).
  final routers = <String, _SessionRouter>{};

  _SessionRouter routerFor(String sid) =>
      routers.putIfAbsent(sid, () => _SessionRouter(sid));

  sharded
    ..onEvent = (event) {
      final r = routers[event.sessionId];
      r?.dispatch(event);
    }
    ..onShardClosed = (sid) {
      final r = routers.remove(sid);
      r?.closeAll();
    };

  // Now that WS routing is in place, layer the cluster coordinator on
  // top — it wraps onEvent and onShardCreated.
  if (hub != null && locator != null && peersList != null) {
    cluster = ClusterCoordinator(
      sharded: sharded,
      hub: hub,
      locator: locator,
      log: quiet ? (_) {} : null,
      upstreamReconnectMaxAttempts: upstreamReconnectMaxAttempts,
    );
    if (!quiet) {
      log.info('cluster mode online', {
        'self': selfClusterId,
        'peers': peersList.length,
        'relayUdp': hub.port,
        'authenticated': relaySecret != null,
      });
    }
  }

  final http = await HttpServer.bind(bindAddr, port);
  final handle = IonSfuServerHandle(http, sharded, cluster);
  if (!quiet) {
    log.info('sfu listening', {
      'wsUrl': 'ws://$advertisedIp:${http.port}/ws/<sessionId>',
      'rtpBase': rtpBase,
      'announce': advertisedIp,
    });
  }

  http.listen((req) {
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers
        .set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    req.response.headers
        .set('Access-Control-Allow-Headers', 'Content-Type, Authorization');
    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      req.response.close();
      return;
    }
    if (walkieAuth != null && req.uri.path.startsWith('/auth/')) {
      _handleWalkieAuth(req, walkieAuth).whenComplete(() {});
      return;
    }
    if (walkieAuth != null && req.uri.path == '/channels') {
      _handleChannels(req, routers, walkieAuth).whenComplete(() {});
      return;
    }
    if (req.uri.path == '/stats') {
      sharded.aggregateSnapshotJson().then((j) {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(j));
        req.response.close();
      });
      return;
    }
    if (req.uri.path == '/metrics') {
      sharded.aggregateSnapshot().then((snap) async {
        final body = StringBuffer(formatPrometheus(snap));
        // Local copies: captured nullable variables can't stay promoted
        // across the `await` below.
        final c = cluster;
        final h = hub;
        if (c != null && h != null) {
          try {
            final bridges = await c.detailedSnapshot();
            body.write(formatPrometheusCluster(
              hubStats: h.stats,
              bridges: bridges,
              selfId: selfClusterId,
              upstreamReconnectAttempts: c.upstreamReconnectAttempts,
              upstreamReconnectsSucceeded: c.upstreamReconnectsSucceeded,
              upstreamReconnectsGivenUp: c.upstreamReconnectsGivenUp,
              sessionsRejectedAtCap: sharded.sessionsRejectedAtCap,
              sessionCap: maxSessions,
              peerCap: maxPeersPerSession,
            ));
          } catch (_) {
            // best-effort — never fail /metrics on cluster snapshot
          }
        }
        req.response
          ..headers.contentType =
              ContentType('text', 'plain', charset: 'utf-8', parameters: {
            'version': '0.0.4',
          })
          ..write(body.toString());
        req.response.close();
      });
      return;
    }
    if (req.uri.path == '/healthz') {
      // Phase 26 — drained nodes report 503 so an upstream load
      // balancer / orchestrator stops sending new sessions.
      final draining = handle.draining;
      req.response
        ..statusCode = draining ? HttpStatus.serviceUnavailable : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'status': draining ? 'draining' : 'ok',
          'shards': sharded.shardCount,
          'mode': cluster == null ? 'sharded' : 'cluster',
          if (cluster != null) ...{
            'self': selfClusterId,
            'peers': clusterPeers.length,
            'cascadeBridges':
                cluster.snapshot().map((b) => b.toJson()).toList(),
          },
        }));
      req.response.close();
      return;
    }
    if (req.uri.path == '/admin/drain' && req.method == 'POST') {
      // Phase 26 — admin trigger to start draining. Token-protected
      // when authToken is set; otherwise open (operator's choice).
      if (authToken != null) {
        final got = req.uri.queryParameters['token'] ??
            _bearerHeader(req.headers.value(HttpHeaders.authorizationHeader));
        if (got == null || !_constantTimeEquals(got, authToken)) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.close();
          return;
        }
      }
      handle.drain();
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'draining': true}));
      req.response.close();
      return;
    }
    // Phase B14 — Room Service REST API (LiveKit-style room management).
    // All routes are token-protected when authToken is set; otherwise
    // open. JSON in/out, no Twirp/protobuf wrapping for simplicity.
    if (req.uri.path.startsWith('/api/rooms')) {
      if (authToken != null) {
        final got = req.uri.queryParameters['token'] ??
            _bearerHeader(req.headers.value(HttpHeaders.authorizationHeader));
        if (got == null || !_constantTimeEquals(got, authToken)) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'error': 'unauthorized'}));
          req.response.close();
          return;
        }
      }
      _handleRoomService(req, sharded, routers).whenComplete(() {});
      return;
    }
    if (req.uri.path == '/cluster') {
      if (cluster == null) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'error': 'not in cluster mode'}));
        req.response.close();
        return;
      }
      final c = cluster;
      c.detailedSnapshot().then((bridges) {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'self': selfClusterId,
            'peers': [
              for (final p in clusterPeers)
                {
                  'id': p.id,
                  'host': p.host,
                  'httpPort': p.httpPort,
                  'relayPort': p.relayPort,
                  'self': p.id == selfClusterId,
                },
            ],
            'relay': hub?.stats,
            // Phase 22 — upstream-cascade auto-reconnect counters.
            'reconnect': {
              'attempts': c.upstreamReconnectAttempts,
              'succeeded': c.upstreamReconnectsSucceeded,
              // Phase 23 — circuit-breaker give-up count.
              'givenUp': c.upstreamReconnectsGivenUp,
            },
            'bridges': bridges,
          }));
        req.response.close();
      }).catchError((Object e) {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.write('cluster snapshot error: $e');
        req.response.close();
      });
      return;
    }
    if (req.uri.path == '/locate') {
      final sid = req.uri.queryParameters['sid'] ?? '';
      final owner = locator?.ownerOf(sid);
      final isSelf = owner == null || owner.id == selfClusterId;
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'sid': sid,
          'owner': isSelf
              ? {'self': true, if (owner != null) 'id': owner.id}
              : {
                  'self': false,
                  'id': owner.id,
                  'host': owner.host,
                  'httpPort': owner.httpPort,
                  'relayPort': owner.relayPort,
                },
        }));
      req.response.close();
      return;
    }
    if (req.uri.path.startsWith('/ws/')) {
      // Phase 26 — a draining node refuses new WebSocket upgrades.
      if (handle.draining) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'error': 'draining'}));
        req.response.close();
        return;
      }
      final sid = req.uri.path.substring('/ws/'.length);
      if (sid.isEmpty || !_isValidId(Uri.decodeComponent(sid))) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'error': 'invalidSessionId'}));
        req.response.close();
        return;
      }
      if (authToken != null) {
        final got = req.uri.queryParameters['token'] ??
            _bearerHeader(req.headers.value(HttpHeaders.authorizationHeader));
        if (got == null || !_constantTimeEquals(got, authToken)) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.close();
          return;
        }
      }
      String? walkieUid;
      if (walkieAuth != null) {
        final got = req.uri.queryParameters['token'] ??
            _bearerHeader(req.headers.value(HttpHeaders.authorizationHeader));
        if (got == null) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'error': 'missingToken'}));
          req.response.close();
          return;
        }
        try {
          walkieUid = walkieAuth.jwt.verify(got);
        } on AuthError catch (e) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'error': e.code}));
          req.response.close();
          return;
        }
      }
      if (maxRooms > 0 &&
          sharded.get(sid) == null &&
          sharded.shardCount >= maxRooms) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'error': 'maxRoomsReached',
          'limit': maxRooms,
        }));
        req.response.close();
        return;
      }
      WebSocketTransformer.upgrade(req).then(
        (ws) {
          // Server-driven keepalive so half-open TCP connections
          // (closed laptop, NAT idle reset) eventually surface as
          // an `onDone` instead of a stuck peer.
          ws.pingInterval = _wsPingInterval;
          return _IonPeerSession(
            ws: ws,
            sharded: sharded,
            router: routerFor(sid),
            sid: sid,
            quiet: quiet,
            maxPeersPerRoom: maxPeersPerRoom,
            enforcedUid: walkieUid,
          ).run();
        },
        onError: (e) {
          if (!quiet) log.warn('ws upgrade error', {'error': '$e'});
        },
      );
      return;
    }
    req.response.statusCode = HttpStatus.notFound;
    req.response.close();
  });

  // Phase 26 — optional graceful-shutdown signal handlers. First
  // signal flips drain mode; a second signal triggers a hard close.
  if (installSignalHandlers) {
    var armed = false;
    void wire(ProcessSignal sig) {
      try {
        sig.watch().listen((_) {
          if (!armed) {
            armed = true;
            handle.drain();
            if (!quiet) {
              log.info(
                  'signal received — draining', {'signal': sig.toString()});
            }
          } else {
            if (!quiet) {
              log.info('signal received again — closing',
                  {'signal': sig.toString()});
            }
            handle.close();
          }
        });
      } catch (_) {
        // SIGTERM is unsupported on Windows — silently ignore.
      }
    }

    wire(ProcessSignal.sigint);
    // SIGTERM can't be watched on Windows; the failure arrives as an async
    // stream error (not catchable by the try above) and kills the process.
    if (!Platform.isWindows) wire(ProcessSignal.sigterm);
  }

  return handle;
}

String? _bearerHeader(String? raw) {
  if (raw == null) return null;
  if (!raw.toLowerCase().startsWith('bearer ')) return null;
  return raw.substring(7).trim();
}

/// Hard cap on inbound auth request bodies. Real payloads are
/// ~100 bytes; reject anything larger so a client can't stream GBs
/// into `jsonDecode`.
const int _maxAuthBodyBytes = 4 * 1024;

void _writeJson(HttpRequest req, int code, Object body) {
  req.response.statusCode = code;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(body));
  req.response.close();
}

Future<Map<String, Object?>?> _readJsonBody(HttpRequest req) async {
  final buf = <int>[];
  await for (final chunk in req) {
    buf.addAll(chunk);
    if (buf.length > _maxAuthBodyBytes) return null;
  }
  try {
    final v = jsonDecode(utf8.decode(buf));
    if (v is Map<String, Object?>) return v;
  } catch (_) {}
  return null;
}

Future<void> _handleWalkieAuth(HttpRequest req, AuthService auth) async {
  if (req.method != 'POST') {
    _writeJson(req, HttpStatus.methodNotAllowed, {'error': 'methodNotAllowed'});
    return;
  }
  final body = await _readJsonBody(req);
  if (body == null) {
    _writeJson(req, HttpStatus.badRequest, {'error': 'invalidBody'});
    return;
  }
  final uid = body['uid'] as String?;
  final password = body['password'] as String?;
  try {
    AuthValidators.validateUid(uid);
    AuthValidators.validatePassword(password);
  } on AuthError catch (e) {
    _writeJson(
        req, HttpStatus.badRequest, {'error': e.code, 'message': e.message});
    return;
  }
  try {
    switch (req.uri.path) {
      case '/auth/register':
        auth.users.register(uid!, password!);
        final token = auth.jwt.mint(uid);
        _writeJson(req, HttpStatus.ok, {'uid': uid, 'token': token});
        return;
      case '/auth/login':
        auth.users.login(uid!, password!);
        final token = auth.jwt.mint(uid);
        _writeJson(req, HttpStatus.ok, {'uid': uid, 'token': token});
        return;
      default:
        _writeJson(req, HttpStatus.notFound, {'error': 'notFound'});
        return;
    }
  } on AuthError catch (e) {
    final code =
        e.code == 'userExists' ? HttpStatus.conflict : HttpStatus.unauthorized;
    _writeJson(req, code, {'error': e.code, 'message': e.message});
  }
}

Future<void> _handleChannels(
  HttpRequest req,
  Map<String, _SessionRouter> routers,
  AuthService auth,
) async {
  if (req.method != 'GET') {
    _writeJson(req, HttpStatus.methodNotAllowed, {'error': 'methodNotAllowed'});
    return;
  }
  // Listing channels requires a valid token so anonymous scanners
  // can't enumerate active rooms.
  final got = req.uri.queryParameters['token'] ??
      _bearerHeader(req.headers.value(HttpHeaders.authorizationHeader));
  if (got == null) {
    _writeJson(req, HttpStatus.unauthorized, {'error': 'missingToken'});
    return;
  }
  try {
    auth.jwt.verify(got);
  } on AuthError catch (e) {
    _writeJson(req, HttpStatus.unauthorized, {'error': e.code});
    return;
  }
  final channels = <Map<String, Object?>>[];
  routers.forEach((sid, r) {
    if (r.sockets.isEmpty) return;
    channels.add({
      'sid': sid,
      'peerCount': r.sockets.length,
      'peers': r.sockets.keys.toList(),
    });
  });
  channels.sort((a, b) => (a['sid'] as String).compareTo(b['sid'] as String));
  _writeJson(req, HttpStatus.ok, {'channels': channels});
}

/// Phase B14 — Room Service REST handler. Routes:
///
/// * `GET    /api/rooms`                              — list active rooms.
/// * `POST   /api/rooms`                              — create room.
///   Body: `{"sid": "<room-id>"}`.
/// * `DELETE /api/rooms/<sid>`                        — close room.
/// * `GET    /api/rooms/<sid>/participants`           — list participants.
/// * `DELETE /api/rooms/<sid>/participants/<uid>`     — kick participant.
///
/// Replies are JSON; non-2xx codes carry `{"error": "..."}`. Token
/// gating is handled by the caller.
Future<void> _handleRoomService(
  HttpRequest req,
  ShardedSfu sharded,
  Map<String, _SessionRouter> routers,
) async {
  void writeJson(int code, Object body) {
    req.response
      ..statusCode = code
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
  }

  try {
    final segs = req
        .uri.pathSegments; // e.g. ['api','rooms','r1','participants','alice']
    // segs[0]=='api', segs[1]=='rooms'
    final method = req.method.toUpperCase();

    // /api/rooms
    if (segs.length == 2) {
      if (method == 'GET') {
        final rooms = <Map<String, Object?>>[];
        for (final shard in sharded.shards) {
          final js = await shard.snapshotJson();
          rooms.add({
            'sid': shard.sessionId,
            'numParticipants': js['peers'] ?? 0,
            'numTracks': js['routers'] ?? 0,
          });
        }
        writeJson(HttpStatus.ok, {'rooms': rooms});
        return;
      }
      if (method == 'POST') {
        final raw = await utf8.decoder.bind(req).join();
        Map<String, Object?> body;
        try {
          body = (raw.isEmpty ? <String, Object?>{} : jsonDecode(raw))
              as Map<String, Object?>;
        } on FormatException {
          writeJson(HttpStatus.badRequest, {'error': 'invalid json'});
          return;
        }
        final sid = (body['sid'] ?? body['name']) as String?;
        if (sid == null || sid.isEmpty || !_isValidId(sid)) {
          writeJson(HttpStatus.badRequest,
              {'error': 'sid required (alphanumeric, ".-:_")'});
          return;
        }
        final existed = sharded.get(sid) != null;
        try {
          await sharded.getOrCreate(sid);
        } on SfuOverloadedException catch (e) {
          writeJson(HttpStatus.serviceUnavailable, {'error': e.message});
          return;
        }
        writeJson(existed ? HttpStatus.ok : HttpStatus.created, {
          'sid': sid,
          'created': !existed,
        });
        return;
      }
      writeJson(HttpStatus.methodNotAllowed, {'error': 'method not allowed'});
      return;
    }

    // /api/rooms/<sid>
    if (segs.length == 3) {
      final sid = segs[2];
      if (method == 'GET') {
        final shard = sharded.get(sid);
        if (shard == null) {
          writeJson(HttpStatus.notFound, {'error': 'room not found'});
          return;
        }
        final js = await shard.snapshotJson();
        writeJson(HttpStatus.ok, {
          'sid': sid,
          'numParticipants': js['peers'] ?? 0,
          'numTracks': js['routers'] ?? 0,
        });
        return;
      }
      if (method == 'DELETE') {
        final shard = sharded.get(sid);
        if (shard == null) {
          writeJson(HttpStatus.notFound, {'error': 'room not found'});
          return;
        }
        await sharded.closeShard(sid);
        writeJson(HttpStatus.ok, {'sid': sid, 'closed': true});
        return;
      }
      writeJson(HttpStatus.methodNotAllowed, {'error': 'method not allowed'});
      return;
    }

    // /api/rooms/<sid>/participants
    if (segs.length == 4 && segs[3] == 'participants') {
      final sid = segs[2];
      final router = routers[sid];
      if (sharded.get(sid) == null) {
        writeJson(HttpStatus.notFound, {'error': 'room not found'});
        return;
      }
      if (method == 'GET') {
        final ids = router?.sockets.keys.toList(growable: false) ?? const [];
        writeJson(HttpStatus.ok, {
          'sid': sid,
          'participants': [
            for (final uid in ids) {'uid': uid},
          ],
        });
        return;
      }
      writeJson(HttpStatus.methodNotAllowed, {'error': 'method not allowed'});
      return;
    }

    // /api/rooms/<sid>/participants/<uid>
    if (segs.length == 5 && segs[3] == 'participants') {
      final sid = segs[2];
      final uid = segs[4];
      final shard = sharded.get(sid);
      if (shard == null) {
        writeJson(HttpStatus.notFound, {'error': 'room not found'});
        return;
      }
      if (method == 'DELETE') {
        final router = routers[sid];
        final ws = router?.sockets[uid];
        if (router == null || ws == null) {
          writeJson(HttpStatus.notFound, {'error': 'participant not found'});
          return;
        }
        // Tell the worker to drop the peer first so its publisher /
        // subscriber tracks tear down cleanly, then close the WS.
        try {
          await shard.leave(uid);
        } catch (_) {/* ignore — worker may already be tearing it down */}
        router.deregister(uid);
        if (ws.readyState == WebSocket.open) {
          await ws.close(1000, 'kicked');
        }
        writeJson(HttpStatus.ok, {'sid': sid, 'uid': uid, 'kicked': true});
        return;
      }
      writeJson(HttpStatus.methodNotAllowed, {'error': 'method not allowed'});
      return;
    }

    writeJson(HttpStatus.notFound, {'error': 'no such route'});
  } catch (e) {
    writeJson(HttpStatus.internalServerError, {'error': '$e'});
  } finally {
    await req.response.close();
  }
}

/// Per-session main-isolate state: the set of WebSockets currently
/// joined to this session, keyed by uid.
class _SessionRouter {
  final String sid;
  final Map<String, WebSocket> sockets = {};

  _SessionRouter(this.sid);

  void register(String uid, WebSocket ws) {
    sockets[uid] = ws;
  }

  void deregister(String uid) {
    sockets.remove(uid);
  }

  void dispatch(ShardEvent event) {
    switch (event) {
      case IceCandidateEvent(
          :final uid,
          :final target,
          :final candidate,
          :final sdpMid,
          :final sdpMLineIndex
        ):
        _sendTo(uid, {
          'type': 'trickle',
          'target': target,
          'candidate': candidate,
          'sdpMid': sdpMid,
          'sdpMLineIndex': sdpMLineIndex,
        });
      case SubscriberOfferEvent(:final uid, :final sdp):
        _sendTo(uid, {'type': 'offer', 'target': 'sub', 'sdp': sdp});
      case PeerLifecycleEvent(:final uid, :final joined):
        final type = joined ? 'peer-joined' : 'peer-left';
        // Broadcast to everyone *except* the peer that joined/left.
        for (final entry in sockets.entries) {
          if (entry.key == uid) continue;
          if (entry.value.readyState == WebSocket.open) {
            entry.value.add(jsonEncode({'type': type, 'uid': uid}));
          }
        }
      case IceStateEvent():
        // Currently log-only; not surfaced to clients.
        break;
      case CascadeOutboundEvent():
        // Handled by ClusterCoordinator listener attached to
        // ShardedSfu.onEvent; nothing to do at the WS-routing layer.
        break;
      case CascadeBridgeClosedEvent():
        // ditto
        break;
      case RelayedStreamEvent():
        // Observability-only; not surfaced to WS clients.
        break;
      case ShardClosedEvent():
        closeAll();
    }
  }

  void _sendTo(String uid, Map<String, Object?> msg) {
    final ws = sockets[uid];
    if (ws == null || ws.readyState != WebSocket.open) return;
    ws.add(jsonEncode(msg));
  }

  void closeAll() {
    for (final ws in sockets.values) {
      if (ws.readyState == WebSocket.open) {
        ws.close();
      }
    }
    sockets.clear();
  }
}

/// Glue between one WebSocket and one peer in a [SessionShard].
class _IonPeerSession {
  final WebSocket ws;
  final ShardedSfu sharded;
  final _SessionRouter router;
  final String sid;
  final bool quiet;
  final int maxPeersPerRoom;

  /// When non-null (walkie auth enabled), the join uid must equal
  /// this value. The client may still omit `uid` on join — we fill
  /// it in from the JWT.
  final String? enforcedUid;

  SessionShard? _shard;
  String? _uid;

  /// Sliding-window timestamps of the last N inbound messages,
  /// used to enforce [_maxSignalingMsgsPerWindow] /
  /// [_signalingRateWindow]. Old entries are pruned on each
  /// arrival so the list never grows past the cap.
  final List<DateTime> _recentMsgs = [];

  _IonPeerSession({
    required this.ws,
    required this.sharded,
    required this.router,
    required this.sid,
    this.quiet = false,
    this.maxPeersPerRoom = 0,
    this.enforcedUid,
  });

  /// Messages are handled one at a time: a client's `offer` sent right
  /// after `join` must not run while the join is still creating the shard.
  Future<void> _inbox = Future.value();

  Future<void> run() async {
    ws.listen(
      (raw) => _inbox = _inbox.then((_) => _onMessage(raw)),
      onDone: _onClose,
      onError: (e) {
        if (!quiet) stderr.writeln('ws error: $e');
      },
      cancelOnError: false,
    );
  }

  void _send(Map<String, Object?> msg) {
    if (ws.readyState == WebSocket.open) {
      ws.add(jsonEncode(msg));
    }
  }

  Future<void> _onMessage(dynamic raw) async {
    // Reject binary frames outright — the signaling protocol is
    // strictly TEXT JSON.
    if (raw is! String) {
      if (raw is List<int>) {
        // Some clients (and load tools) accidentally send TEXT as
        // bytes. Don't even try to decode — just close.
        await _closeWithError(
            WebSocketStatus.unsupportedData, 'binary not supported');
      }
      return;
    }
    // Frame size cap. UTF-8 expansion is at worst 4x the code-unit
    // length, but `String.length` is the canonical wire estimate
    // for our JSON payloads (almost pure ASCII).
    if (raw.length > _maxSignalingFrameBytes) {
      await _closeWithError(WebSocketStatus.messageTooBig, 'frame too large');
      return;
    }
    // Sliding-window rate limit. Drops the socket on burst rather
    // than just dropping the message — a real client never bursts
    // this hard, and accepting more would let a noisy peer crowd
    // out the shard's run loop.
    final now = DateTime.now();
    final cutoff = now.subtract(_signalingRateWindow);
    _recentMsgs.removeWhere((t) => t.isBefore(cutoff));
    if (_recentMsgs.length >= _maxSignalingMsgsPerWindow) {
      await _closeWithError(
          WebSocketStatus.policyViolation, 'rate limit exceeded');
      return;
    }
    _recentMsgs.add(now);

    Map<String, Object?> msg;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return;
      msg = decoded;
    } catch (_) {
      return;
    }
    final type = msg['type'] as String?;
    try {
      switch (type) {
        case 'join':
          await _onJoin(msg);
        case 'offer':
          await _onOffer(msg);
        case 'answer':
          await _onAnswer(msg);
        case 'trickle':
          await _onTrickle(msg);
        case 'leave':
          await _leaveAndClose();
      }
    } catch (e, st) {
      if (!quiet) stderr.writeln('signaling error ($type): $e\n$st');
    }
  }

  Future<void> _closeWithError(int statusCode, String reason) async {
    if (ws.readyState == WebSocket.open) {
      try {
        ws.add(jsonEncode({'type': 'error', 'reason': reason}));
      } catch (_) {}
      try {
        await ws.close(statusCode, reason);
      } catch (_) {}
    }
  }

  Future<void> _onJoin(Map<String, Object?> msg) async {
    if (_shard != null) return;
    final rawUid = msg['uid'] as String?;
    final uid = enforcedUid ??
        rawUid ??
        'peer-${DateTime.now().microsecondsSinceEpoch}';
    if (rawUid != null && !_isValidId(rawUid)) {
      _send({'type': 'error', 'reason': 'invalidUid'});
      await ws.close();
      return;
    }
    if (enforcedUid != null && rawUid != null && rawUid != enforcedUid) {
      _send({'type': 'error', 'reason': 'uidMismatch'});
      await ws.close();
      return;
    }
    _uid = uid;

    if (maxPeersPerRoom > 0) {
      final existing = router.sockets.length;
      if (existing >= maxPeersPerRoom) {
        _send({
          'type': 'error',
          'reason': 'maxPeersReached',
          'limit': maxPeersPerRoom,
        });
        await ws.close();
        return;
      }
    }

    final SessionShard shard;
    try {
      shard = await sharded.getOrCreate(sid);
    } on SfuOverloadedException catch (e) {
      // Phase 25 — node session cap reached.
      _send(
          {'type': 'error', 'reason': 'serverOverloaded', 'detail': e.message});
      await ws.close();
      return;
    }
    _shard = shard;
    // Reject duplicates instead of silently clobbering. Two clients
    // joining the same room with the same uid would otherwise leave
    // an orphan PC pair on the server and route signaling only to
    // whichever socket registered last.
    if (router.sockets.containsKey(uid)) {
      _send({'type': 'error', 'reason': 'uidInUse', 'uid': uid});
      await ws.close();
      return;
    }
    router.register(uid, ws);
    try {
      await shard.join(uid);
    } catch (e) {
      // Phase 25 — translate cap exceptions to a clean client error.
      if (e is SessionFullException ||
          e.toString().contains('SessionFullException')) {
        _send({
          'type': 'error',
          'reason': 'sessionFull',
          'limit': e is SessionFullException ? e.cap : null,
        });
        router.deregister(uid);
        await ws.close();
        return;
      }
      rethrow;
    }
    _send({'type': 'joined', 'uid': uid, 'sid': sid});
  }

  /// Generous SDP cap. Even fully-loaded simulcast offers sit well
  /// under 32 KB; anything larger is almost certainly malformed or
  /// hostile.
  static const int _maxSdpBytes = 64 * 1024;

  /// Cap on a single ICE candidate line. Real candidates are
  /// typically <200 bytes; we allow a kilobyte for crazy
  /// extensions / future-proofing.
  static const int _maxCandidateBytes = 1024;

  Future<void> _onOffer(Map<String, Object?> msg) async {
    final shard = _shard;
    final uid = _uid;
    if (shard == null || uid == null) return; // not joined
    final target = msg['target'] as String? ?? 'pub';
    final sdp = msg['sdp'] as String?;
    if (sdp == null || sdp.length > _maxSdpBytes) return;
    if (target != 'pub') return;
    final answer = await shard.applyPublisherOffer(uid, sdp);
    _send({'type': 'answer', 'target': 'pub', 'sdp': answer});
  }

  Future<void> _onAnswer(Map<String, Object?> msg) async {
    final shard = _shard;
    final uid = _uid;
    if (shard == null || uid == null) return; // not joined
    final target = msg['target'] as String? ?? 'sub';
    final sdp = msg['sdp'] as String?;
    if (sdp == null || sdp.length > _maxSdpBytes) return;
    if (target != 'sub') return;
    await shard.applySubscriberAnswer(uid, sdp);
  }

  Future<void> _onTrickle(Map<String, Object?> msg) async {
    final shard = _shard;
    final uid = _uid;
    if (shard == null || uid == null) return; // not joined
    final target = msg['target'] as String? ?? 'pub';
    if (target != 'pub' && target != 'sub') return;
    final candidate = msg['candidate'] as String?;
    if (candidate == null || candidate.length > _maxCandidateBytes) return;
    // RFC 5245: a real ICE candidate line either starts with
    // "candidate:" or is the empty end-of-candidates marker. Drop
    // anything else without bothering the shard.
    if (candidate.isNotEmpty && !candidate.startsWith('candidate:')) {
      return;
    }
    await shard.trickle(
      uid,
      target,
      candidate: candidate,
      sdpMid: msg['sdpMid']?.toString(),
      sdpMLineIndex: (msg['sdpMLineIndex'] as num?)?.toInt(),
    );
  }

  Future<void> _leaveAndClose() async {
    final uid = _uid;
    final shard = _shard;
    if (uid != null && shard != null) {
      router.deregister(uid);
      try {
        await shard.leave(uid);
      } catch (_) {
        // shard may already be gone
      }
    }
    await ws.close();
  }

  Future<void> _onClose() async {
    if (_uid != null && !quiet) stdout.writeln('[$_uid] ws closed');
    final uid = _uid;
    final shard = _shard;
    if (uid != null) router.deregister(uid);
    if (uid != null && shard != null) {
      try {
        await shard.leave(uid);
      } catch (_) {}
    }
  }
}

Future<String?> _firstNonLoopbackIPv4() async {
  final ifaces = await NetworkInterface.list(
    includeLinkLocal: false,
    type: InternetAddressType.IPv4,
  );
  for (final iface in ifaces) {
    for (final addr in iface.addresses) {
      if (!addr.isLoopback) return addr.address;
    }
  }
  return null;
}
