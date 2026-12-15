// Pure-Dart VP8 loopback using media_codecs' Vp8EncoderDart /
// Vp8DecoderDart — no libvpx or other native library required.
//
// media_codecs uses a packed I420 buffer while the rest of the app uses
// pure_dart_webrtc's planar I420Frame; this class converts at the edges and
// crops to the encoder's 16-pixel macroblock grid.

import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart' as mc;
import 'package:pure_dart_webrtc/vpx.dart';

import 'vpx_pipeline.dart';

class DartVp8LoopbackPipeline implements LoopbackPipeline {
  DartVp8LoopbackPipeline({
    required int width,
    required int height,
    int fps = 30,
    int bitrateKbps = 800,
    int keyframeInterval = 60,
    // 2 = fastest preset (whole-pel motion search): live-capable at 640x480
    // even in debug (JIT) builds; 0 compresses best.
    int speed = 2,
  })  : width = width & ~15,
        height = height & ~15,
        _encoder = mc.Vp8EncoderDart(
          width: width & ~15,
          height: height & ~15,
          fps: fps,
          bitrate: bitrateKbps * 1000,
          keyframeInterval: keyframeInterval,
          speed: speed,
        ) {
    if (this.width == 0 || this.height == 0) {
      throw ArgumentError('Frame ${width}x$height is smaller than 16x16');
    }
    _packed = Uint8List(mc.I420Frame.sizeFor(this.width, this.height));
  }

  /// Encoded size (input cropped to multiples of 16).
  final int width;
  final int height;

  final mc.Vp8EncoderDart _encoder;
  final mc.Vp8DecoderDart _decoder = mc.Vp8DecoderDart();
  late final Uint8List _packed;

  int _encodedBytes = 0;
  int _encodedFrames = 0;
  int _decodedFrames = 0;
  int _keyframes = 0;

  @override
  I420Frame? process(I420Frame frame) {
    _pack(frame);
    final enc = _encoder.encode(_packed);
    if (enc.data.isEmpty) return null; // dropped by rate control
    _encodedBytes += enc.data.length;
    _encodedFrames++;
    if (enc.keyframe) _keyframes++;

    final dec = _decoder.decode(enc.data);
    if (dec == null) return null; // hidden (alt-ref) frame
    _decodedFrames++;
    return _unpack(dec);
  }

  /// Copies [f]'s planes into [_packed], cropping to [width]x[height].
  void _pack(I420Frame f) {
    final cw = width >> 1, ch = height >> 1;
    final srcCw = (f.width + 1) >> 1;
    var o = 0;
    for (var r = 0; r < height; r++, o += width) {
      _packed.setRange(o, o + width, f.y, r * f.width);
    }
    for (final plane in [f.u, f.v]) {
      for (var r = 0; r < ch; r++, o += cw) {
        _packed.setRange(o, o + cw, plane, r * srcCw);
      }
    }
  }

  static I420Frame _unpack(mc.I420Frame f) {
    final ySize = f.width * f.height;
    final cSize = ((f.width + 1) >> 1) * ((f.height + 1) >> 1);
    return I420Frame(
      width: f.width,
      height: f.height,
      y: Uint8List.sublistView(f.data, 0, ySize),
      u: Uint8List.sublistView(f.data, ySize, ySize + cSize),
      v: Uint8List.sublistView(f.data, ySize + cSize, ySize + 2 * cSize),
    );
  }

  @override
  PipelineStats get stats => PipelineStats(
        encodedFrames: _encodedFrames,
        decodedFrames: _decodedFrames,
        encodedBytes: _encodedBytes,
        keyframes: _keyframes,
      );

  @override
  void dispose() {
    _encoder.close();
    _decoder.close();
  }
}
