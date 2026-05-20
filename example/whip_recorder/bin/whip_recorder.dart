// whip_recorder — pure-Dart WHIP ingest server that writes every
// publisher's VP8 stream to an IVF file on disk. Aimed at unattended
// security-camera capture: each camera POSTs `/whip?name=<camera>`,
// the server depacketizes RTP → VP8 frames and appends them to
// `<recordings>/<camera>_<timestamp>.ivf`.
//
// Endpoints
//   POST   /whip[?name=<id>]      WHIP ingest — Bearer auth optional
//   DELETE /resource/<id>         stop a session
//   GET    /recordings            JSON list of recordings on disk
//   GET    /recordings/<file>     download an IVF (auth required if set)
//   GET    /healthz               liveness probe
//   GET    /                      minimal HTML status page
//
// Run
//   dart run bin/whip_recorder.dart \
//     --ip 192.168.56.1 --token supersecret --out ./recordings

import 'dart:io';

import 'package:args/args.dart';
import 'package:pure_dart_webrtc_whip_recorder_example/whip_recorder.dart';

Future<int> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('ip', defaultsTo: '127.0.0.1')
    ..addOption('http-port', defaultsTo: '8080')
    ..addOption('rtp-port', defaultsTo: '50300')
    ..addOption('out',
        defaultsTo: 'recordings',
        help: 'Directory to write IVF recordings into')
    ..addOption('token',
        defaultsTo: '',
        help: 'Static bearer token. Empty disables auth (dev only).')
    ..addOption('max-publishers', defaultsTo: '16');

  late final ArgResults opts;
  try {
    opts = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    return 64;
  }

  final ip = InternetAddress(opts['ip'] as String);
  final httpPort = int.parse(opts['http-port'] as String);
  final rtpBase = int.parse(opts['rtp-port'] as String);
  final outDir = Directory(opts['out'] as String);
  if (!outDir.existsSync()) outDir.createSync(recursive: true);
  final token = opts['token'] as String;
  final maxPublishers = int.parse(opts['max-publishers'] as String);

  final server = WhipRecorderServer(
    ip: ip,
    rtpBase: rtpBase,
    outDir: outDir,
    token: token,
    maxPublishers: maxPublishers,
  );

  final http = await HttpServer.bind(ip, httpPort);
  stdout
    ..writeln('[whip_recorder] http://${ip.address}:$httpPort')
    ..writeln('  ingest:     POST http://${ip.address}:$httpPort/whip')
    ..writeln('  recordings: GET  http://${ip.address}:$httpPort/recordings')
    ..writeln('  out dir:    ${outDir.absolute.path}')
    ..writeln('  auth:       ${token.isEmpty ? 'OFF (dev)' : 'Bearer'}');

  await for (final req in http) {
    try {
      await server.handle(req);
    } catch (e, st) {
      stderr.writeln('[http] $e\n$st');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {}
    }
  }
  return 0;
}
