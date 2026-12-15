// Convert a `dart_usermedia` [VideoFrame] into an [I420Frame] for the
// VP8/VP9 encoder. Supported capture formats:
//
//   - RGB32 / BGRA (B,G,R,X|A): what the camera drivers deliver on every
//     platform (Media Foundation, V4L2 YUYV->RGB32, Camera2 YUV->RGB32).
//     Converted with BT.601 limited-range coefficients.
//   - I420: what the synthetic `videotest` driver produces. Planes are
//     copied (cropped to even dimensions).
//
// The output [I420Frame] always uses tight strides (no padding), which is
// what `VpxEncoder.encode` expects.

import 'dart:typed_data';

import 'package:dart_usermedia/dart_usermedia.dart';
import 'package:pure_dart_webrtc/vpx.dart';

/// Converts any supported [VideoFrame] to a tight, even-sized I420 frame.
I420Frame videoFrameToI420(VideoFrame frame) {
  if (frame.format == FrameFormat.rgb32 || frame.format == FrameFormat.bgra) {
    return _fromBgrx(frame);
  }
  if (frame.format == FrameFormat.i420) {
    return _fromI420(frame);
  }
  throw UnsupportedError('Unsupported capture format: ${frame.format}');
}

I420Frame _fromBgrx(VideoFrame f) {
  // libvpx 4:2:0 wants even dimensions; crop one row/column if needed.
  final w = f.width & ~1;
  final h = f.height & ~1;
  final cw = w >> 1;
  final stride = f.width * 4;
  final src = f.data;
  final out = I420Frame.allocate(w, h);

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

      out.y[y * w + x] = _y(r0, g0, b0);
      out.y[y * w + x + 1] = _y(r1, g1, b1);
      out.y[(y + 1) * w + x] = _y(r2, g2, b2);
      out.y[(y + 1) * w + x + 1] = _y(r3, g3, b3);

      final r = (r0 + r1 + r2 + r3) >> 2;
      final g = (g0 + g1 + g2 + g3) >> 2;
      final b = (b0 + b1 + b2 + b3) >> 2;
      final ci = (y >> 1) * cw + (x >> 1);
      out.u[ci] = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
      out.v[ci] = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
    }
  }
  return out;
}

I420Frame _fromI420(VideoFrame f) {
  final w = f.width & ~1;
  final h = f.height & ~1;
  final cw = w >> 1;
  final ch = h >> 1;
  // Source chroma planes use ceil-div sizes for odd dimensions.
  final srcCw = (f.width + 1) >> 1;
  final srcCh = (f.height + 1) >> 1;
  final uOff = f.width * f.height;
  final vOff = uOff + srcCw * srcCh;
  final src = f.data;
  final out = I420Frame.allocate(w, h);

  for (var row = 0; row < h; row++) {
    out.y.setRange(row * w, row * w + w, src, row * f.width);
  }
  for (var row = 0; row < ch; row++) {
    out.u.setRange(row * cw, row * cw + cw, src, uOff + row * srcCw);
    out.v.setRange(row * cw, row * cw + cw, src, vOff + row * srcCw);
  }
  return out;
}

int _y(int r, int g, int b) => ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;

/// Convert an [I420Frame] to packed BGRA8888 (opaque) for display via
/// `ui.decodeImageFromPixels`.
Uint8List i420ToBgra8888(I420Frame f) {
  final w = f.width;
  final h = f.height;
  final cw = (w + 1) >> 1;
  final out = Uint8List(w * h * 4);

  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final yV = f.y[y * w + x] - 16;
      final uV = f.u[(y >> 1) * cw + (x >> 1)] - 128;
      final vV = f.v[(y >> 1) * cw + (x >> 1)] - 128;

      final c = 298 * yV;
      final r = (c + 409 * vV + 128) >> 8;
      final g = (c - 100 * uV - 208 * vV + 128) >> 8;
      final b = (c + 516 * uV + 128) >> 8;

      final o = (y * w + x) * 4;
      out[o] = _clip(b);
      out[o + 1] = _clip(g);
      out[o + 2] = _clip(r);
      out[o + 3] = 255;
    }
  }
  return out;
}

int _clip(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);
