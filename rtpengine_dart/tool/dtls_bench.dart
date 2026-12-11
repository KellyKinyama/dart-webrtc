// DTLS-SRTP handshake cost on this machine, server side (the anchor's
// DtlsSrtpEndpoint), with dart-webrtc's DtlsClient as the browser on
// another isolate so the two don't share a CPU clock.
//
//   dart compile exe tool/dtls_bench.dart -o dtls_bench
//   ./dtls_bench [sequential=20] [burst=20] > /dev/null
//
// Results go to stderr (the client library prints to stdout).
// ignore_for_file: implementation_imports, avoid_print
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:media_termination/media_termination.dart';
import 'package:rtpengine_dart/src/udp_send_queue.dart';

Future<void> main(List<String> args) async {
  final sequential = args.isNotEmpty ? int.parse(args[0]) : 20;
  final burst = args.length > 1 ? int.parse(args[1]) : 20;
  final identity = DtlsIdentity();
  final cpu = Stopwatch();
  var connected = 0;

  final server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final out = UdpSendQueue(server);
  final endpoints = <String, DtlsSrtpEndpoint>{};
  var chain = Future<void>.value();
  server.listen((e) {
    if (e != RawSocketEvent.read) return;
    Datagram? d;
    while ((d = server.receive()) != null) {
      final dg = d!;
      final key = '${dg.address.address}:${dg.port}';
      // A new client on a reused port: a new session.
      final b = dg.data;
      if (b.length > 13 &&
          b[0] == 22 &&
          b[3] == 0 &&
          b[4] == 0 &&
          b[13] == 1 &&
          (endpoints[key]?.connected ?? false)) {
        endpoints.remove(key);
      }
      final ep = endpoints[key] ??= DtlsSrtpEndpoint(
          identity, (b) => out.send(b, dg.address, dg.port),
          verifyPeer: false)
        ..onConnected = () => connected++;
      chain = chain.then((_) async {
        cpu.start();
        await ep.handleDtls(dg.data);
        cpu.stop();
      });
    }
  });

  Future<void> run(int n, {required bool together}) async {
    final done = ReceivePort();
    await Isolate.spawn(_clients, (server.port, n, together, done.sendPort));
    await done.first;
  }

  // Warm-up (JIT, first certificate use).
  await run(2, together: false);
  cpu.reset();
  connected = 0;

  var wall = Stopwatch()..start();
  await run(sequential, together: false);
  wall.stop();
  stderr.writeln('sequential: $connected/$sequential handshakes, server CPU '
      '${(cpu.elapsedMicroseconds / sequential / 1000).toStringAsFixed(1)} '
      'ms each, wall '
      '${(wall.elapsedMilliseconds / sequential).toStringAsFixed(1)} ms each');

  cpu.reset();
  connected = 0;
  wall = Stopwatch()..start();
  await run(burst, together: true);
  wall.stop();
  stderr.writeln('burst: $connected/$burst handshakes at once, all done in '
      '${wall.elapsedMilliseconds} ms, server CPU '
      '${(cpu.elapsedMicroseconds / burst / 1000).toStringAsFixed(1)} ms each');
  server.close();
  exit(0);
}

Future<void> _clients((int, int, bool, SendPort) args) async {
  final (port, n, together, done) = args;
  Future<void> one() async {
    final c = DtlsClient(InternetAddress.loopbackIPv4, port);
    await c.connect().timeout(const Duration(seconds: 60));
    await c.close();
  }

  if (together) {
    await Future.wait([for (var i = 0; i < n; i++) one()]);
  } else {
    for (var i = 0; i < n; i++) {
      await one();
    }
  }
  done.send(null);
}
