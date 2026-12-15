// VP8 decoding in a background isolate (media_codecs' pure-Dart decoder),
// emitting RGBA frames ready for display.

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart' as mc;

/// One decoded frame as tightly packed RGBA.
class DecodedVideoFrame {
  DecodedVideoFrame(this.width, this.height, this.rgba);
  final int width;
  final int height;
  final Uint8List rgba;
}

/// Decodes VP8 frames off the calling isolate. Every frame is decoded (VP8
/// deltas reference their predecessors); RGBA output is skipped for frames
/// that are already stale when a newer one is queued behind them.
class Vp8DecodeWorker {
  Vp8DecodeWorker._(this._isolate, this._recv, this._port, this._out);

  final Isolate _isolate;
  final ReceivePort _recv;
  final SendPort _port;
  final StreamController<DecodedVideoFrame> _out;
  bool _closed = false;

  Stream<DecodedVideoFrame> get frames => _out.stream;

  static Future<Vp8DecodeWorker> start() async {
    final recv = ReceivePort();
    final out = StreamController<DecodedVideoFrame>.broadcast();
    final ready = Completer<SendPort>();
    recv.listen((m) {
      switch (m) {
        case SendPort p:
          if (!ready.isCompleted) ready.complete(p);
        case (int w, int h, TransferableTypedData d):
          if (!out.isClosed) {
            out.add(DecodedVideoFrame(w, h, d.materialize().asUint8List()));
          }
      }
    });
    final iso = await Isolate.spawn(_decodeMain, recv.sendPort);
    return Vp8DecodeWorker._(iso, recv, await ready.future, out);
  }

  /// Queues one complete VP8 frame (see `Vp8FrameAssembler`).
  void decode(Uint8List frame) {
    if (_closed) return;
    _port.send(TransferableTypedData.fromList([frame]));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _isolate.kill(priority: Isolate.immediate);
    _recv.close();
    await _out.close();
  }
}

void _decodeMain(SendPort out) {
  final inbox = ReceivePort();
  out.send(inbox.sendPort);
  final dec = mc.Vp8DecoderDart();
  final queue = <Uint8List>[];
  var draining = false;

  void drain() {
    draining = true;
    while (queue.isNotEmpty) {
      final data = queue.removeAt(0);
      mc.I420Frame? f;
      try {
        f = dec.decode(data);
      } catch (_) {
        continue; // corrupt frame; the next keyframe recovers
      }
      // Only render the newest decoded frame.
      if (f != null && queue.isEmpty) {
        out.send((
          f.width,
          f.height,
          TransferableTypedData.fromList([i420ToRgba(f)]),
        ));
      }
    }
    draining = false;
  }

  inbox.listen((m) {
    queue.add((m as TransferableTypedData).materialize().asUint8List());
    if (!draining) drain();
  });
}

/// Packed I420 → RGBA (BT.601 limited range).
Uint8List i420ToRgba(mc.I420Frame f) {
  final w = f.width, h = f.height;
  final cw = (w + 1) >> 1;
  final ySize = w * h;
  final cSize = cw * ((h + 1) >> 1);
  final d = f.data;
  final out = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    final cRow = (y >> 1) * cw;
    for (var x = 0; x < w; x++) {
      final c = 298 * (d[y * w + x] - 16);
      final u = d[ySize + cRow + (x >> 1)] - 128;
      final v = d[ySize + cSize + cRow + (x >> 1)] - 128;
      final o = (y * w + x) * 4;
      out[o] = _clip((c + 409 * v + 128) >> 8);
      out[o + 1] = _clip((c - 100 * u - 208 * v + 128) >> 8);
      out[o + 2] = _clip((c + 516 * u + 128) >> 8);
      out[o + 3] = 255;
    }
  }
  return out;
}

int _clip(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);
