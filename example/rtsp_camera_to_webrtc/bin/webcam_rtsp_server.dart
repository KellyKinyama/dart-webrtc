// webcam_rtsp_server — pure-Dart replacement for `mediamtx mediamtx.yml`
// (+ FFmpeg). Captures the local webcam, encodes H.264 Baseline and serves
// it over RTSP so rtsp_camera_to_webrtc / multicam / VLC / ffplay can pull it.
//
//   webcam ── dart_usermedia (Media Foundation capture, RGB32)
//          ── dart_usermedia H264Encoder (MF H.264 MFT, Baseline, Annex-B)
//          ── NativeCameraH264Source (dart_rtsp)
//          ── RtspServer (dart_rtsp: RTSP/1.0, TCP-interleaved + UDP)
//
// Capture and encoding are blocking FFI calls, so they run in a separate
// isolate; the main isolate only does RTSP networking.
//
// Usage:
//   dart run bin/webcam_rtsp_server.dart [--port 8554] [--width 1280]
//       [--height 720] [--fps 30] [--bitrate 2000000]
//   -> rtsp://127.0.0.1:8554/webcam   (any path is accepted)

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:dart_rtsp/server/native_camera_source.dart';
import 'package:dart_rtsp/server/rtsp_server.dart';
import 'package:dart_usermedia/dart_usermedia.dart';

Future<int> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('address', defaultsTo: '0.0.0.0', help: 'RTSP bind address')
    ..addOption('port', defaultsTo: '8554')
    ..addOption('width', defaultsTo: '1280', help: 'Requested capture width')
    ..addOption('height', defaultsTo: '720', help: 'Requested capture height')
    ..addOption('fps', defaultsTo: '30', help: 'Encoder frame rate')
    ..addOption('bitrate', defaultsTo: '2000000', help: 'Encoder bits/second')
    ..addOption('usermedia-lib',
        help: 'Path to usermedia_ffi.dll (default: dart_usermedia build dir)')
    ..addFlag('help', abbr: 'h', negatable: false);

  late final ArgResults opts;
  try {
    opts = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    return 64;
  }
  if (opts['help'] as bool) {
    stdout.writeln('Usage: webcam_rtsp_server [options]\n${parser.usage}');
    return 0;
  }

  final port = int.parse(opts['port'] as String);
  final address = InternetAddress(opts['address'] as String);
  final libPath = await _findUserMediaLib(opts['usermedia-lib'] as String?);

  final source = NativeCameraH264Source();
  final rx = ReceivePort();
  final errors = ReceivePort();
  final startup = Completer<void>();

  rx.listen((msg) {
    if (msg is String) {
      // Status / error text from the capture isolate.
      stderr.writeln('[capture] $msg');
      if (msg.startsWith('fatal:') && !startup.isCompleted) {
        startup.completeError(StateError(msg));
      }
      return;
    }
    final (ttd, ptsUs) = msg as (TransferableTypedData, int);
    _pushAnnexB(source, ttd.materialize().asUint8List(), ptsUs);
  });

  final isolate = await Isolate.spawn(
    _captureMain,
    _CaptureConfig(
      port: rx.sendPort,
      libPath: libPath,
      width: int.parse(opts['width'] as String),
      height: int.parse(opts['height'] as String),
      fps: int.parse(opts['fps'] as String),
      bitrate: int.parse(opts['bitrate'] as String),
    ),
    onError: errors.sendPort,
  );
  errors.listen((e) {
    stderr.writeln('[capture] isolate error: $e');
    if (!startup.isCompleted) startup.completeError(StateError('$e'));
  });

  final server = RtspServer(
    source: source,
    address: address,
    port: port,
    sessionName: 'webcam',
  );
  // start() resolves once the encoder has produced SPS/PPS.
  unawaited(server.start().then((_) {
    if (!startup.isCompleted) startup.complete();
  }, onError: (Object e) {
    if (!startup.isCompleted) startup.completeError(e);
  }));

  try {
    await startup.future.timeout(const Duration(seconds: 20));
  } catch (e) {
    stderr.writeln('Failed to start: $e');
    isolate.kill(priority: Isolate.immediate);
    rx.close();
    errors.close();
    return 1;
  }

  final host =
      address.address == '0.0.0.0' ? '127.0.0.1' : address.address;
  stdout.writeln('Webcam available at rtsp://$host:$port/webcam');

  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) async {
    if (done.isCompleted) return;
    stdout.writeln('\nShutting down...');
    isolate.kill(priority: Isolate.immediate);
    await server.stop();
    rx.close();
    errors.close();
    done.complete();
  });
  await done.future;
  return 0;
}

/// Resolves usermedia_ffi from the dart_usermedia package's CMake build dir.
/// dart_usermedia's own loader only searches the *current* package root.
Future<String?> _findUserMediaLib(String? explicit) async {
  if (explicit != null) return explicit;
  if (Platform.environment['USERMEDIA_FFI_PATH']?.isNotEmpty ?? false) {
    return null;
  }
  final name = Platform.isWindows
      ? 'usermedia_ffi.dll'
      : Platform.isMacOS
          ? 'libusermedia_ffi.dylib'
          : 'libusermedia_ffi.so';
  final libDir =
      await Isolate.resolvePackageUri(Uri.parse('package:dart_usermedia/'));
  if (libDir == null) return null;
  for (final sub in const ['', 'Release/', 'Debug/']) {
    final f = File.fromUri(
        libDir.resolve('../native/usermedia_ffi/build/$sub$name'));
    if (f.existsSync()) return f.path;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Capture isolate
// ---------------------------------------------------------------------------

class _CaptureConfig {
  final SendPort port;
  final String? libPath;
  final int width;
  final int height;
  final int fps;
  final int bitrate;
  const _CaptureConfig({
    required this.port,
    required this.libPath,
    required this.width,
    required this.height,
    required this.fps,
    required this.bitrate,
  });
}

void _captureMain(_CaptureConfig cfg) {
  final out = cfg.port;
  try {
    // Loading by full path first makes dart_usermedia's later lookup by bare
    // file name resolve to the already-loaded module.
    if (cfg.libPath != null) DynamicLibrary.open(cfg.libPath!);

    final cams = registerCameras();
    if (cams.isEmpty) {
      out.send('fatal: no camera found');
      return;
    }

    final stream = getUserMedia(MediaStreamConstraints(video: (c) {
      c.video.width = IntIdeal(cfg.width);
      c.video.height = IntIdeal(cfg.height);
    }));
    final reader = stream.videoTracks.single.newReader();

    H264Encoder? encoder;
    final clock = Stopwatch()..start();
    while (true) {
      final (frame, release) = reader.read();
      try {
        if (encoder == null) {
          if (frame.format != FrameFormat.rgb32 &&
              frame.format != FrameFormat.bgra) {
            out.send('fatal: unsupported camera frame format ${frame.format}');
            return;
          }
          encoder = H264Encoder(
            width: frame.width,
            height: frame.height,
            fps: cfg.fps,
            bitrate: cfg.bitrate,
          );
          out.send('capturing ${frame.width}x${frame.height} '
              '${frame.format} -> H.264 Baseline');
        }
        final bytes = encoder.encode(frame);
        if (bytes.isNotEmpty) {
          out.send((
            TransferableTypedData.fromList([bytes]),
            clock.elapsedMicroseconds,
          ));
        }
      } finally {
        release();
      }
    }
  } catch (e) {
    out.send('fatal: $e');
  }
}

// ---------------------------------------------------------------------------
// Annex-B -> access units
// ---------------------------------------------------------------------------

Uint8List? _lastSps;
Uint8List? _lastPps;

void _pushAnnexB(NativeCameraH264Source source, Uint8List data, int ptsUs) {
  final nalus = <Uint8List>[];
  Uint8List? sps;
  Uint8List? pps;
  var keyframe = false;
  for (final n in _splitAnnexB(data)) {
    switch (n[0] & 0x1f) {
      case 7:
        sps = n;
      case 8:
        pps = n;
      case 5:
        keyframe = true;
      case 9: // access unit delimiter — not needed over RTP
        continue;
    }
    nalus.add(n);
  }
  if (sps != null) _lastSps = sps;
  if (pps != null) _lastPps = pps;

  // Make every IDR self-contained so late joiners (primed with the cached
  // keyframe) can decode even if the client ignores sprop-parameter-sets.
  if (keyframe && sps == null && _lastSps != null && _lastPps != null) {
    nalus.insertAll(0, [_lastSps!, _lastPps!]);
  }

  source.push(
    sps: sps,
    pps: pps,
    nalus: nalus,
    ptsUs: ptsUs,
    keyframe: keyframe,
  );
}

/// Splits an Annex-B byte stream on 3- or 4-byte start codes.
List<Uint8List> _splitAnnexB(Uint8List b) {
  final starts = <int>[]; // index of first NAL byte after each start code
  for (var i = 0; i + 2 < b.length; i++) {
    if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
      starts.add(i + 3);
      i += 2;
    }
  }
  final out = <Uint8List>[];
  for (var k = 0; k < starts.length; k++) {
    var end = k + 1 < starts.length ? starts[k + 1] - 3 : b.length;
    // Trailing zeros belong to the next 4-byte start code.
    while (end > starts[k] && b[end - 1] == 0) {
      end--;
    }
    if (end > starts[k]) out.add(Uint8List.sublistView(b, starts[k], end));
  }
  return out;
}
