// VP8 RTP payload descriptor parsing, keyframe detection and frame
// reassembly (RFC 7741).

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

/// Parsed VP8 payload descriptor (RFC 7741 §4.2).
class Vp8Descriptor {
  final bool nonReference;
  final bool startOfPartition;
  final int partitionId;
  final int? pictureId;
  final int? tl0PicIdx;
  final int? tid;
  final bool layerSync;
  final int? keyIdx;

  /// Descriptor length in bytes (the VP8 payload starts here).
  final int size;

  const Vp8Descriptor._({
    required this.nonReference,
    required this.startOfPartition,
    required this.partitionId,
    required this.size,
    this.pictureId,
    this.tl0PicIdx,
    this.tid,
    this.layerSync = false,
    this.keyIdx,
  });

  /// Parse the descriptor at the start of an RTP payload. Throws
  /// [FormatException] if it is truncated.
  static Vp8Descriptor parse(Uint8List p) {
    void need(int n) {
      if (p.length < n) throw const FormatException('truncated VP8 descriptor');
    }

    need(1);
    final b0 = p[0];
    var o = 1;
    int? pictureId, tl0, tid, keyIdx;
    var layerSync = false;
    if ((b0 & 0x80) != 0) {
      need(2);
      final x = p[1];
      o = 2;
      if ((x & 0x80) != 0) {
        need(o + 1);
        if ((p[o] & 0x80) != 0) {
          need(o + 2);
          pictureId = ((p[o] & 0x7f) << 8) | p[o + 1];
          o += 2;
        } else {
          pictureId = p[o] & 0x7f;
          o += 1;
        }
      }
      if ((x & 0x40) != 0) {
        need(o + 1);
        tl0 = p[o++];
      }
      if ((x & 0x30) != 0) {
        need(o + 1);
        final t = p[o++];
        if ((x & 0x20) != 0) {
          tid = t >> 6;
          layerSync = (t & 0x20) != 0;
        }
        if ((x & 0x10) != 0) keyIdx = t & 0x1f;
      }
    }
    return Vp8Descriptor._(
      nonReference: (b0 & 0x20) != 0,
      startOfPartition: (b0 & 0x10) != 0,
      partitionId: b0 & 0x0f,
      size: o,
      pictureId: pictureId,
      tl0PicIdx: tl0,
      tid: tid,
      layerSync: layerSync,
      keyIdx: keyIdx,
    );
  }
}

/// True if the RTP [payload] starts a VP8 keyframe (start of partition 0
/// and the inverted P bit of the frame tag clear).
bool vp8IsKeyframe(Uint8List payload) {
  final Vp8Descriptor d;
  try {
    d = Vp8Descriptor.parse(payload);
  } on FormatException {
    return false;
  }
  return d.startOfPartition &&
      d.partitionId == 0 &&
      payload.length > d.size &&
      (payload[d.size] & 0x01) == 0;
}

/// Reassembles VP8 frames from RTP packets; a lost packet drops the frame.
class Vp8Depacketizer {
  final FrameAssembly _frame = FrameAssembly();

  /// Feed one packet; returns the frame when its last packet (marker) arrives.
  Uint8List? push(Packet packet) {
    final Vp8Descriptor d;
    try {
      d = Vp8Descriptor.parse(packet.payload);
    } on FormatException {
      _frame.abort();
      return null;
    }
    final seq = packet.header.sequenceNumber;
    if (d.startOfPartition && d.partitionId == 0) {
      _frame.start(seq);
    } else if (!_frame.next(seq)) {
      return null;
    }
    _frame.add(Uint8List.sublistView(packet.payload, d.size));
    return packet.header.marker ? _frame.finish() : null;
  }
}
