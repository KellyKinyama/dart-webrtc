// CLI entry point for the walkie-talkie SFU — same SFU as
// `sfu_server.dart` but with in-memory user auth enabled so
// /auth/register, /auth/login, and /channels are exposed and the
// /ws/* upgrade requires a valid JWT.

import 'dart:io';

import 'package:pure_dart_webrtc_ion_style_sfu/ion_style_sfu.dart';
import 'package:pure_dart_webrtc_ion_style_sfu/src/sfu_server.dart';

Future<void> main(List<String> arguments) async {
  String ip = '0.0.0.0';
  int wsPort = 9090;
  int rtpBase = 51000;
  String? announceIp;
  String? jwtSecret;
  Duration jwtTtl = const Duration(hours: 12);
  final iceServerUrls = <String>[];

  for (var i = 0; i < arguments.length; i++) {
    switch (arguments[i]) {
      case '--ip':
        ip = arguments[++i];
        break;
      case '--ws-port':
        wsPort = int.parse(arguments[++i]);
        break;
      case '--rtp-base':
        rtpBase = int.parse(arguments[++i]);
        break;
      case '--announce-ip':
        announceIp = arguments[++i];
        break;
      case '--jwt-secret':
        jwtSecret = arguments[++i];
        break;
      case '--jwt-ttl-hours':
        jwtTtl = Duration(hours: int.parse(arguments[++i]));
        break;
      case '--ice-server':
        for (final raw in arguments[++i].split(',')) {
          final url = raw.trim();
          if (url.isNotEmpty) iceServerUrls.add(url);
        }
        break;
      case '-h':
      case '--help':
        stdout.writeln(_help);
        return;
    }
  }

  final auth = jwtSecret == null
      ? AuthService.devRandomSecret(ttl: jwtTtl)
      : AuthService(jwt: JwtCodec(secret: jwtSecret, ttl: jwtTtl));

  if (jwtSecret == null) {
    stderr.writeln(
        'warning: no --jwt-secret given; using a process-local random key. '
        'Tokens will not survive restart.');
  }

  final handle = await runIonStyleSfuServer(
    ip: ip,
    port: wsPort,
    rtpBase: rtpBase,
    announceIp: announceIp,
    iceServerUrls: iceServerUrls,
    walkieAuth: auth,
    installSignalHandlers: true,
  );

  stdout.writeln('walkie-sfu listening on :${handle.port}');
}

const _help = r'''
walkie_sfu — ion-style SFU with in-memory user auth for the walkie-talkie demo.

Options:
  --ip <addr>               UDP/TCP bind address (default 0.0.0.0)
  --ws-port <port>          HTTP/WebSocket port (default 9090)
  --rtp-base <port>         First UDP port for media (default 51000)
  --announce-ip <addr>      IP put in SDP host candidate (auto-detect if unset)
  --jwt-secret <str>        HS256 secret. If unset, a random key is generated.
  --jwt-ttl-hours <h>       Token lifetime (default 12)
  --ice-server <url>        STUN/TURN URL (repeatable or comma-separated)

HTTP routes:
  POST /auth/register   {"uid":"...","password":"..."}  -> {"uid","token"}
  POST /auth/login      {"uid":"...","password":"..."}  -> {"uid","token"}
  GET  /channels        Authorization: Bearer <token>   -> {"channels":[...]}
  GET  /healthz, /stats, /metrics
  WS   /ws/<channel>?token=<jwt>   walkie session (uid pinned to jwt sub)
''';
