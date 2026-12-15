// Capture + VP8/VP9 loopback in a background isolate.
//
// `dart_usermedia` reads are synchronous and block until the next frame, and
// RGB->I420 conversion plus VP8/VP9 encode/decode are CPU-heavy, so the whole
// pipeline runs off the UI isolate:
//
//   getUserMedia (camera, or videotest fallback)
//        │ VideoFrame (RGB32 / I420)
//        ├─► toRgba() ─────────────────────────────► UI: live preview
//        └─► videoFrameToI420 ─► LoopbackPipeline ([DemoCodec])
//                                   (encode ─► decode)
//                                         └─► BGRA ─► UI: decoded panel
//
// Frames cross isolates as TransferableTypedData (no copy).

import 'dart:async';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:dart_usermedia/dart_usermedia.dart';
import 'package:pure_dart_webrtc/vpx.dart';

import 'dart_vp8_pipeline.dart';
import 'video_frame_to_i420.dart';
import 'vpx_pipeline.dart';

/// Codec implementations the demo can loop frames through.
enum DemoCodec {
  /// media_codecs' pure-Dart VP8 — no native library needed.
  vp8Dart('VP8 · Dart'),

  /// libvpx via pure_dart_webrtc's FFI wrapper.
  vp8Libvpx('VP8 · libvpx'),
  vp9Libvpx('VP9 · libvpx');

  const DemoCodec(this.label);
  final String label;

  DemoCodec get next => values[(index + 1) % values.length];

  LoopbackPipeline create(int width, int height) => switch (this) {
        vp8Dart => DartVp8LoopbackPipeline(
            width: width, height: height, fps: 30, bitrateKbps: 800),
        vp8Libvpx => VpxLoopbackPipeline(
            codec: VpxCodec.vp8,
            width: width,
            height: height,
            fps: 30,
            bitrateKbps: 800),
        vp9Libvpx => VpxLoopbackPipeline(
            codec: VpxCodec.vp9,
            width: width,
            height: height,
            fps: 30,
            bitrateKbps: 800),
      };
}

/// Arguments for [_captureIsolate].
typedef _Args = (SendPort toMain, int width, int height, String codec);

void _captureIsolate(_Args args) {
  final (toMain, width, height, codecName) = args;
  final control = ReceivePort();
  toMain.send(control.sendPort);

  var running = true;
  var codec = DemoCodec.values.byName(codecName);
  LoopbackPipeline? pipeline;
  var pipelineFailed = false;

  control.listen((m) {
    if (m == 'stop') {
      running = false;
    } else if (m is (String, String) && m.$1 == 'codec') {
      codec = DemoCodec.values.byName(m.$2);
      pipeline?.dispose();
      pipeline = null;
      pipelineFailed = false;
    }
  });

  final VideoTrack track;
  try {
    final (t, label) = _openSource(width, height);
    track = t;
    toMain.send(('source', label));
  } catch (e) {
    toMain.send(('error', 'No video source: $e'));
    control.close();
    return;
  }
  final reader = track.newReader();

  void loop() {
    if (!running) {
      pipeline?.dispose();
      track.close();
      control.close();
      toMain.send('stopped');
      return;
    }
    try {
      final (frame, release) = reader.read();
      try {
        toMain.send((
          'preview',
          frame.width,
          frame.height,
          TransferableTypedData.fromList([frame.toRgba()]),
        ));

        if (!pipelineFailed) {
          final i420 = videoFrameToI420(frame);
          try {
            pipeline ??= codec.create(i420.width, i420.height);
            final decoded = pipeline!.process(i420);
            if (decoded != null) {
              final s = pipeline!.stats;
              toMain.send((
                'decoded',
                decoded.width,
                decoded.height,
                TransferableTypedData.fromList([i420ToBgra8888(decoded)]),
                (s.encodedFrames, s.decodedFrames, s.encodedBytes, s.keyframes),
              ));
            }
          } catch (e) {
            // Keep the live preview running; report the codec problem once
            // (e.g. libvpx missing, or built without VP9).
            pipelineFailed = true;
            pipeline?.dispose();
            pipeline = null;
            toMain.send(('codec-error', '${codec.label}: $e'));
          }
        }
      } finally {
        release();
      }
    } catch (e) {
      toMain.send(('error', 'Capture failed: $e'));
      running = false;
    }
    // Reschedule so control messages (stop / codec switch) get processed
    // between frames.
    Future(loop);
  }

  loop();
}

/// Opens the first camera; falls back to the synthetic videotest source so
/// the codec loopback still works without a camera or native library.
(VideoTrack, String) _openSource(int width, int height) {
  MediaStream open() => getUserMedia(MediaStreamConstraints(video: (c) {
        c.video.width = IntIdeal(width);
        c.video.height = IntIdeal(height);
      }));

  try {
    final ids = registerCameras();
    if (ids.isEmpty) throw StateError('no camera found');
    final track = open().videoTracks.single;
    final label = enumerateDevices()
        .where((d) => d.kind == MediaDeviceType.videoInput)
        .map((d) => d.label)
        .firstWhere((_) => true, orElse: () => 'camera');
    return (track, label);
  } catch (e) {
    Manager.instance.clear();
    registerVideotest();
    return (open().videoTracks.single, 'videotest (camera unavailable: $e)');
  }
}

/// UI-side handle for the capture isolate.
class CapturePipeline {
  final _preview = StreamController<ui.Image>.broadcast();
  final _decoded = StreamController<(ui.Image, PipelineStats)>.broadcast();
  final _status = StreamController<String>.broadcast();
  final _codecErrors = StreamController<String>.broadcast();

  Isolate? _isolate;
  ReceivePort? _recv;
  SendPort? _control;
  bool _previewBusy = false;
  bool _decodedBusy = false;

  /// Live camera frames.
  Stream<ui.Image> get preview => _preview.stream;

  /// Frames after the VP8/VP9 encode → decode round-trip, with stats.
  Stream<(ui.Image, PipelineStats)> get decoded => _decoded.stream;

  /// Source label once capture starts (camera name or videotest fallback).
  Stream<String> get source => _status.stream;

  /// Encoder/decoder failures (preview keeps running).
  Stream<String> get codecErrors => _codecErrors.stream;

  Future<void> start({
    required DemoCodec codec,
    int width = 640,
    int height = 480,
  }) async {
    final recv = ReceivePort();
    _recv = recv;
    recv.listen(_onMessage);
    _isolate = await Isolate.spawn(
      _captureIsolate,
      (recv.sendPort, width, height, codec.name),
      onError: recv.sendPort,
    );
  }

  void switchCodec(DemoCodec codec) => _control?.send(('codec', codec.name));

  Future<void> _onMessage(Object? m) async {
    switch (m) {
      case SendPort p:
        _control = p;
      case ('source', String label):
        _status.add(label);
      case ('preview', int w, int h, TransferableTypedData data):
        // Drop frames while the previous one is still being uploaded.
        if (_previewBusy) return;
        _previewBusy = true;
        try {
          final img = await _toImage(
              data, w, h, ui.PixelFormat.rgba8888);
          if (!_preview.isClosed) _preview.add(img);
        } finally {
          _previewBusy = false;
        }
      case (
          'decoded',
          int w,
          int h,
          TransferableTypedData data,
          (int, int, int, int) s,
        ):
        if (_decodedBusy) return;
        _decodedBusy = true;
        try {
          final img = await _toImage(
              data, w, h, ui.PixelFormat.bgra8888);
          if (!_decoded.isClosed) {
            _decoded.add((
              img,
              PipelineStats(
                encodedFrames: s.$1,
                decodedFrames: s.$2,
                encodedBytes: s.$3,
                keyframes: s.$4,
              ),
            ));
          }
        } finally {
          _decodedBusy = false;
        }
      case ('codec-error', String msg):
        _codecErrors.add(msg);
      case ('error', String msg):
        _preview.addError(msg);
        _kill();
      case 'stopped':
        _kill();
      case [Object? error, Object? _]:
        // Uncaught error from the isolate (onError delivers [error, stack]).
        _preview.addError('Capture isolate crashed: $error');
        _kill();
    }
  }

  static Future<ui.Image> _toImage(
      TransferableTypedData data, int w, int h, ui.PixelFormat format) {
    final bytes = data.materialize().asUint8List();
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(bytes, w, h, format, c.complete);
    return c.future;
  }

  Future<void> stop() async {
    _control?.send('stop');
    // Give the isolate a frame to release the camera cleanly.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    _kill();
  }

  void _kill() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _recv?.close();
    _recv = null;
    _control = null;
  }

  Future<void> dispose() async {
    await stop();
    await _preview.close();
    await _decoded.close();
    await _status.close();
    await _codecErrors.close();
  }
}
