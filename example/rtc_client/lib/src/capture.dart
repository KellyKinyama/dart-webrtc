// Camera → VP8 and microphone → Opus capture, each in its own background
// isolate (dart_usermedia reads block until data arrives, and the pure-Dart
// encoders are CPU-heavy). Encoded output crosses isolates as
// TransferableTypedData.

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_usermedia/dart_usermedia.dart' as um;
import 'package:media_codecs/media_codecs.dart' as mc;

/// One encoded VP8 frame.
class EncodedVideoFrame {
  EncodedVideoFrame(this.data, this.keyframe, this.timestamp90k);
  final Uint8List data;
  final bool keyframe;

  /// RTP timestamp (90 kHz) relative to capture start.
  final int timestamp90k;
}

/// A captured frame for local preview: tightly packed RGBA.
class PreviewFrame {
  PreviewFrame(this.width, this.height, this.rgba);
  final int width;
  final int height;
  final Uint8List rgba;
}

/// One encoded 20 ms Opus packet.
class EncodedAudioPacket {
  EncodedAudioPacket(this.data, this.timestamp48k);
  final Uint8List data;

  /// RTP timestamp (48 kHz) relative to capture start.
  final int timestamp48k;
}

/// Locates usermedia_ffi in the dart_usermedia package's CMake build dir,
/// for `dart run` / tests. Flutter apps bundle the library next to the
/// executable instead (dart_usermedia's loader finds it there), so this
/// returns null when `USERMEDIA_FFI_PATH` is set or nothing is found.
Future<String?> findUserMediaLibrary() async {
  if (Platform.environment['USERMEDIA_FFI_PATH']?.isNotEmpty ?? false) {
    return null;
  }
  final name = Platform.isWindows
      ? 'usermedia_ffi.dll'
      : Platform.isMacOS
          ? 'libusermedia_ffi.dylib'
          : 'libusermedia_ffi.so';
  Uri? libDir;
  try {
    libDir =
        await Isolate.resolvePackageUri(Uri.parse('package:dart_usermedia/'));
  } catch (_) {
    return null; // AOT / Flutter: no package config at runtime.
  }
  if (libDir == null) return null;
  for (final sub in const ['', 'Release/', 'Debug/']) {
    final f = File.fromUri(
        libDir.resolve('../native/usermedia_ffi/build/$sub$name'));
    if (f.existsSync()) return f.path;
  }
  return null;
}

void _preload(String? libPath) {
  // Loading by full path first makes dart_usermedia's lookup by bare file
  // name resolve to the already-loaded module.
  if (libPath != null) DynamicLibrary.open(libPath);
}

/// Base for the two capture isolates: spawn, ready handshake, control port.
abstract class _CaptureIsolate<T> {
  _CaptureIsolate(this._isolate, this._recv, this._control, this._out);

  final Isolate _isolate;
  final ReceivePort _recv;
  final SendPort _control;
  final StreamController<T> _out;
  bool _stopped = false;

  /// Asks the isolate to release the device, then kills it.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _control.send('stop');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    _isolate.kill(priority: Isolate.immediate);
    _recv.close();
    await _out.close();
  }

  static Future<(Isolate, ReceivePort, SendPort, String, int, int)> _spawn<A>(
    void Function((SendPort, A)) entry,
    A args,
    void Function(Object? message) onMessage,
  ) async {
    final recv = ReceivePort();
    final ready = Completer<(SendPort, String, int, int)>();
    SendPort? control;
    recv.listen((m) {
      switch (m) {
        case SendPort p:
          control = p;
        case ('ready', String label, int w, int h):
          if (!ready.isCompleted) ready.complete((control!, label, w, h));
        case ('fatal', String msg):
          if (!ready.isCompleted) ready.completeError(StateError(msg));
          onMessage(StateError(msg));
        case [Object? error, Object? _]:
          final e = StateError('capture isolate crashed: $error');
          if (!ready.isCompleted) ready.completeError(e);
          onMessage(e);
        default:
          onMessage(m);
      }
    });
    final iso =
        await Isolate.spawn(entry, (recv.sendPort, args), onError: recv.sendPort);
    try {
      final (port, label, w, h) =
          await ready.future.timeout(const Duration(seconds: 20));
      return (iso, recv, port, label, w, h);
    } catch (_) {
      iso.kill(priority: Isolate.immediate);
      recv.close();
      rethrow;
    }
  }
}

// ---------------------------------------------------------------------------
// Camera → VP8
// ---------------------------------------------------------------------------

/// Webcam capture encoded to VP8 with media_codecs' pure-Dart encoder.
class CameraCapture extends _CaptureIsolate<EncodedVideoFrame> {
  CameraCapture._(super.isolate, super.recv, super.control, super.out,
      this._previews, this.deviceLabel, this.width, this.height);

  final StreamController<PreviewFrame> _previews;

  /// Camera label; encoded size (capture cropped to multiples of 16).
  final String deviceLabel;
  final int width;
  final int height;

  /// Encoded frames, starting with a keyframe.
  Stream<EncodedVideoFrame> get frames => _out.stream;

  /// Local preview frames (RGBA), when started with `preview: true`.
  Stream<PreviewFrame> get previews => _previews.stream;

  /// Opens the first camera. [width]/[height] must be a native camera mode
  /// (else the camera default is used). [speed] is the Vp8EncoderDart
  /// preset (0 best … 2 fastest; 640x480 live needs 1–2).
  static Future<CameraCapture> start({
    int width = 640,
    int height = 480,
    int fps = 30,
    int bitrate = 800000,
    int keyframeInterval = 60,
    int speed = 2,
    bool preview = true,
    String? libraryPath,
  }) async {
    final lib = libraryPath ?? await findUserMediaLibrary();
    final out = StreamController<EncodedVideoFrame>.broadcast();
    final previews = StreamController<PreviewFrame>.broadcast();
    final (iso, recv, control, label, w, h) =
        await _CaptureIsolate._spawn<_CameraArgs>(
      _cameraMain,
      _CameraArgs(width, height, fps, bitrate, keyframeInterval, speed,
          preview, lib),
      (m) {
        switch (m) {
          case ('frame', TransferableTypedData d, bool key, int ts):
            if (!out.isClosed) {
              out.add(EncodedVideoFrame(
                  d.materialize().asUint8List(), key, ts));
            }
          case ('preview', TransferableTypedData d, int pw, int ph):
            if (!previews.isClosed && previews.hasListener) {
              previews.add(PreviewFrame(pw, ph, d.materialize().asUint8List()));
            }
          case StateError e:
            if (!out.isClosed) out.addError(e);
        }
      },
    );
    return CameraCapture._(iso, recv, control, out, previews, label, w, h);
  }

  /// Ask for a keyframe as soon as possible (e.g. a new subscriber / PLI).
  void requestKeyframe() => _control.send('keyframe');

  @override
  Future<void> stop() async {
    await super.stop();
    await _previews.close();
  }
}

class _CameraArgs {
  const _CameraArgs(this.width, this.height, this.fps, this.bitrate,
      this.keyframeInterval, this.speed, this.preview, this.libPath);
  final int width, height, fps, bitrate, keyframeInterval, speed;
  final bool preview;
  final String? libPath;
}

void _cameraMain((SendPort, _CameraArgs) args) {
  final (out, a) = args;
  final control = ReceivePort();
  out.send(control.sendPort);
  var running = true;
  var forceKey = true; // first frame
  control.listen((m) {
    if (m == 'stop') running = false;
    if (m == 'keyframe') forceKey = true;
  });

  um.VideoTrack? track;
  try {
    _preload(a.libPath);
    if (um.registerCameras().isEmpty) throw StateError('no camera found');
    final label = um
        .enumerateDevices()
        .where((d) => d.kind == um.MediaDeviceType.videoInput)
        .map((d) => d.label)
        .firstWhere((_) => true, orElse: () => 'camera');
    track = um
        .getUserMedia(um.MediaStreamConstraints(video: (c) {
          c.video.width = um.IntIdeal(a.width);
          c.video.height = um.IntIdeal(a.height);
        }))
        .videoTracks
        .single;
    final reader = track.newReader();
    final clock = Stopwatch()..start();
    mc.Vp8EncoderDart? enc;
    Uint8List? i420;
    var w = 0, h = 0;

    void loop() {
      if (!running) {
        enc?.close();
        track?.close();
        control.close();
        return;
      }
      try {
        final (frame, release) = reader.read();
        try {
          if (enc == null) {
            if (frame.format != um.FrameFormat.rgb32 &&
                frame.format != um.FrameFormat.bgra) {
              throw StateError('unsupported camera format ${frame.format}');
            }
            w = frame.width & ~15;
            h = frame.height & ~15;
            enc = mc.Vp8EncoderDart(
              width: w,
              height: h,
              fps: a.fps,
              bitrate: a.bitrate,
              keyframeInterval: a.keyframeInterval,
              speed: a.speed,
            );
            i420 = Uint8List(mc.I420Frame.sizeFor(w, h));
            out.send(('ready', label, w, h));
          }
          if (a.preview) {
            out.send((
              'preview',
              TransferableTypedData.fromList([frame.toRgba()]),
              frame.width,
              frame.height,
            ));
          }
          bgrxToI420(frame.data, frame.width, i420!, w, h);
          final key = forceKey;
          forceKey = false;
          final e = enc!.encode(i420!, forceKeyframe: key);
          if (e.data.isNotEmpty) {
            out.send((
              'frame',
              TransferableTypedData.fromList([e.data]),
              e.keyframe,
              (clock.elapsedMicroseconds * 9 ~/ 100) & 0xffffffff,
            ));
          }
        } finally {
          release();
        }
      } catch (e) {
        out.send(('fatal', '$e'));
        running = false;
      }
      // Yield so control messages are handled between frames.
      Future(loop);
    }

    loop();
  } catch (e) {
    track?.close();
    out.send(('fatal', '$e'));
    control.close();
  }
}

/// BGRX (RGB32) → packed I420 (BT.601 limited range), cropping the source
/// (row stride [srcW] pixels) to [w]x[h] (both even).
void bgrxToI420(Uint8List src, int srcW, Uint8List dst, int w, int h) {
  final stride = srcW * 4;
  final cw = w >> 1;
  final uOff = w * h;
  final vOff = uOff + cw * (h >> 1);
  for (var y = 0; y < h; y += 2) {
    for (var x = 0; x < w; x += 2) {
      final i00 = y * stride + x * 4;
      final i01 = i00 + 4;
      final i10 = i00 + stride;
      final i11 = i10 + 4;
      final b0 = src[i00], g0 = src[i00 + 1], r0 = src[i00 + 2];
      final b1 = src[i01], g1 = src[i01 + 1], r1 = src[i01 + 2];
      final b2 = src[i10], g2 = src[i10 + 1], r2 = src[i10 + 2];
      final b3 = src[i11], g3 = src[i11 + 1], r3 = src[i11 + 2];
      dst[y * w + x] = _luma(r0, g0, b0);
      dst[y * w + x + 1] = _luma(r1, g1, b1);
      dst[(y + 1) * w + x] = _luma(r2, g2, b2);
      dst[(y + 1) * w + x + 1] = _luma(r3, g3, b3);
      final r = (r0 + r1 + r2 + r3) >> 2;
      final g = (g0 + g1 + g2 + g3) >> 2;
      final b = (b0 + b1 + b2 + b3) >> 2;
      final ci = (y >> 1) * cw + (x >> 1);
      dst[uOff + ci] = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
      dst[vOff + ci] = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
    }
  }
}

int _luma(int r, int g, int b) =>
    ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;

// ---------------------------------------------------------------------------
// Microphone → Opus
// ---------------------------------------------------------------------------

/// Microphone capture encoded to 20 ms Opus packets (48 kHz mono) with
/// media_codecs' pure-Dart encoder.
class MicrophoneCapture extends _CaptureIsolate<EncodedAudioPacket> {
  MicrophoneCapture._(
      super.isolate, super.recv, super.control, super.out, this.deviceLabel);

  final String deviceLabel;

  /// Encoded packets (none while [muted]).
  Stream<EncodedAudioPacket> get packets => _out.stream;

  bool _muted = false;
  bool get muted => _muted;

  /// Muting keeps the device open but drops audio before encoding
  /// (push-to-talk). Timestamps keep advancing, as RTP expects.
  set muted(bool value) {
    _muted = value;
    _control.send(('mute', value));
  }

  /// Opens the default microphone. [startMuted] for push-to-talk.
  static Future<MicrophoneCapture> start({
    int bitrate = 32000,
    bool startMuted = false,
    String? libraryPath,
  }) async {
    final lib = libraryPath ?? await findUserMediaLibrary();
    final out = StreamController<EncodedAudioPacket>.broadcast();
    final (iso, recv, control, label, _, _) =
        await _CaptureIsolate._spawn<_MicArgs>(
      _micMain,
      _MicArgs(bitrate, startMuted, lib),
      (m) {
        switch (m) {
          case ('packet', TransferableTypedData d, int ts):
            if (!out.isClosed) {
              out.add(EncodedAudioPacket(d.materialize().asUint8List(), ts));
            }
          case StateError e:
            if (!out.isClosed) out.addError(e);
        }
      },
    );
    return MicrophoneCapture._(iso, recv, control, out, label)
      .._muted = startMuted;
  }
}

class _MicArgs {
  const _MicArgs(this.bitrate, this.muted, this.libPath);
  final int bitrate;
  final bool muted;
  final String? libPath;
}

void _micMain((SendPort, _MicArgs) args) {
  final (out, a) = args;
  final control = ReceivePort();
  out.send(control.sendPort);
  var running = true;
  var muted = a.muted;
  control.listen((m) {
    if (m == 'stop') running = false;
    if (m case ('mute', bool v)) muted = v;
  });

  um.AudioTrack? track;
  try {
    _preload(a.libPath);
    if (um.registerMicrophones().isEmpty) {
      throw StateError('no microphone found');
    }
    final label = um
        .enumerateDevices()
        .where((d) => d.kind == um.MediaDeviceType.audioInput)
        .map((d) => d.label)
        .firstWhere((_) => true, orElse: () => 'microphone');
    track = um
        .getUserMedia(um.MediaStreamConstraints(audio: (c) {}))
        .audioTracks
        .single;
    final reader = track.newReader();
    final enc = mc.OpusEncoder(
      sampleRate: 48000,
      channels: 1,
      bitrate: a.bitrate,
      application: mc.OpusApplication.voip,
    );
    const frame = 960; // 20 ms at 48 kHz
    final pending = Int16List(frame);
    var filled = 0;
    var ts = 0;
    out.send(('ready', label, 48000, 1));

    void loop() {
      if (!running) {
        track?.close();
        control.close();
        return;
      }
      try {
        final (chunk, release) = reader.read();
        try {
          if (chunk.sampleRate != 48000 || chunk.channelCount != 1) {
            throw StateError('microphone delivered ${chunk.sampleRate} Hz '
                'x${chunk.channelCount}; expected 48000 Hz mono');
          }
          final pcm = chunk.data.buffer
              .asInt16List(chunk.data.offsetInBytes, chunk.data.length ~/ 2);
          var i = 0;
          while (i < pcm.length) {
            final n = (frame - filled) < (pcm.length - i)
                ? frame - filled
                : pcm.length - i;
            pending.setRange(filled, filled + n, pcm, i);
            filled += n;
            i += n;
            if (filled == frame) {
              if (!muted) {
                out.send((
                  'packet',
                  TransferableTypedData.fromList([enc.encode(pending, frame)]),
                  ts,
                ));
              }
              ts = (ts + frame) & 0xffffffff;
              filled = 0;
            }
          }
        } finally {
          release();
        }
      } catch (e) {
        out.send(('fatal', '$e'));
        running = false;
      }
      Future(loop);
    }

    loop();
  } catch (e) {
    track?.close();
    out.send(('fatal', '$e'));
    control.close();
  }
}
