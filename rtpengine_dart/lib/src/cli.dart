import 'dart:async';
import 'dart:io';

import 'media_proxy.dart';
import 'sdp.dart' show isWildcard;
import 'server.dart';

/// The daemon: `media_proxy` and `rtpengine_dart` (same program, both
/// spellings of the options).
///
///   --control HOST:PORT   control API (also --listen=HOST:PORT);
///                         default 127.0.0.1:8086
///   --advertise ADDRESS   address in rewritten SDP (default: --bind
///                         when it isn't a wildcard, else 127.0.0.1)
///   --bind ADDRESS        media sockets' address (also --media-bind);
///                         default 0.0.0.0
///   --port-min N --port-max N   media ports (default 30000-40000)
///   --auth-token TOKEN    require `Authorization: Bearer TOKEN`
///                         (also from MEDIA_PROXY_TOKEN)
///   --recording-dir DIR   where pcap recordings go
///   --idle-timeout S --final-timeout S
///   --log-level LEVEL     DEBUG, INFO (default), WARNING, ERROR
Future<int> runMediaProxy(List<String> args, {required String name}) async {
  final opts = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (!a.startsWith('--')) {
      stderr.writeln('$name: unexpected argument "$a"');
      return 64;
    }
    final eq = a.indexOf('=');
    if (eq > 0) {
      opts[a.substring(2, eq)] = a.substring(eq + 1);
    } else if (a == '--help' || a == '-h') {
      opts['help'] = '';
    } else if (i + 1 < args.length) {
      opts[a.substring(2)] = args[++i];
    } else {
      stderr.writeln('$name: $a needs a value');
      return 64;
    }
  }
  if (opts.containsKey('help')) {
    stdout.writeln('usage: $name [--control HOST:PORT] [--advertise ADDRESS] '
        '[--bind ADDRESS] [--port-min N] [--port-max N] [--auth-token T] '
        '[--recording-dir DIR] [--idle-timeout S] [--final-timeout S]');
    return 0;
  }
  int number(String key, int fallback) {
    final v = opts[key];
    if (v == null) return fallback;
    return int.tryParse(v) ??
        (throw FormatException('--$key must be a number, not "$v"'));
  }

  try {
    final control = opts['control'] ?? opts['listen'] ?? '127.0.0.1:8086';
    final colon = control.lastIndexOf(':');
    if (colon < 0) throw FormatException('--control is HOST:PORT: $control');
    final controlHost =
        control.substring(0, colon).replaceAll('[', '').replaceAll(']', '');
    final controlPort = int.tryParse(control.substring(colon + 1)) ??
        (throw FormatException('bad control port: $control'));
    final bind = InternetAddress(
      opts['bind'] ?? opts['media-bind'] ?? '0.0.0.0',
    );
    final advertise = InternetAddress(
      opts['advertise'] ??
          (isWildcard(bind)
              ? (bind.type == InternetAddressType.IPv6 ? '::1' : '127.0.0.1')
              : bind.address),
    );
    final quiet = switch (opts['log-level']?.toUpperCase()) {
      'WARNING' || 'WARN' || 'ERROR' => true,
      _ => false,
    };
    final proxy = MediaProxy(
      advertiseAddress: advertise,
      bindAddress: bind,
      portMin: number('port-min', 30000),
      portMax: number('port-max', 40000),
      idleTimeout: Duration(seconds: number('idle-timeout', 30)),
      finalTimeout: Duration(seconds: number('final-timeout', 600)),
      recordingDir: opts['recording-dir'],
    );
    final server = MediaProxyServer(
      config: MediaProxyServerConfig(
        controlAddress: InternetAddress(controlHost),
        controlPort: controlPort,
        authToken:
            opts['auth-token'] ?? Platform.environment['MEDIA_PROXY_TOKEN'],
      ),
      proxy: proxy,
      onLog: stderr.writeln,
    );
    await server.start();
    if (!quiet) {
      stdout.writeln('$name: control on ${server.url}, media on '
          '${bind.address} ports ${proxy.portMin}-${proxy.portMax}, '
          'advertising ${advertise.address}');
    }
    final stop = Completer<void>();
    final subs = [
      ProcessSignal.sigint.watch().listen((_) => stop.complete()),
      if (!Platform.isWindows)
        ProcessSignal.sigterm.watch().listen((_) => stop.complete()),
    ];
    await stop.future;
    for (final s in subs) {
      await s.cancel();
    }
    await server.stop();
    return 0;
  } on FormatException catch (e) {
    stderr.writeln('$name: ${e.message}');
    return 64;
  } on SocketException catch (e) {
    stderr.writeln('$name: $e');
    return 1;
  }
}
