// VP9 RTP payload descriptor (RFC 9628), keyframe detection, packetizer
// and frame reassembly.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

/// One picture of a VP9 scalability structure's picture group.
class Vp9PictureGroupEntry {
  final int tid;
  final bool switchingUp;
  final List<int> pDiffs;
  const Vp9PictureGroupEntry(this.tid, this.switchingUp, this.pDiffs);
}

/// VP9 scalability structure (SS), present when the V bit is set.
class Vp9ScalabilityStructure {
  final int spatialLayers;

  /// (width, height) per spatial layer; empty when Y is clear.
  final List<(int, int)> resolutions;
  final List<Vp9PictureGroupEntry> pictureGroup;
  const Vp9ScalabilityStructure(
      this.spatialLayers, this.resolutions, this.pictureGroup);
}

/// Parsed VP9 payload descriptor.
class Vp9Descriptor {
  final bool interPicturePredicted;
  final bool flexible;
  final bool beginningOfFrame;
  final bool endOfFrame;
  final bool notReference;
  final int? pictureId;
  final int? tid;
  final bool switchingUp;
  final int sid;
  final bool interLayerDependency;
  final int? tl0PicIdx;
  final List<int> pDiffs;
  final Vp9ScalabilityStructure? ss;

  /// Descriptor length in bytes.
  final int size;

  const Vp9Descriptor._({
    required this.interPicturePredicted,
    required this.flexible,
    required this.beginningOfFrame,
    required this.endOfFrame,
    required this.notReference,
    required this.size,
    this.pictureId,
    this.tid,
    this.switchingUp = false,
    this.sid = 0,
    this.interLayerDependency = false,
    this.tl0PicIdx,
    this.pDiffs = const [],
    this.ss,
  });

  /// Parse the descriptor at the start of an RTP payload. Throws
  /// [FormatException] if it is truncated.
  static Vp9Descriptor parse(Uint8List p) {
    var o = 0;
    int next() {
      if (o >= p.length) {
        throw const FormatException('truncated VP9 descriptor');
      }
      return p[o++];
    }

    final b0 = next();
    final i = (b0 & 0x80) != 0;
    final pBit = (b0 & 0x40) != 0;
    final l = (b0 & 0x20) != 0;
    final f = (b0 & 0x10) != 0;
    final v = (b0 & 0x02) != 0;

    int? pictureId;
    if (i) {
      final x = next();
      pictureId = (x & 0x80) != 0 ? ((x & 0x7f) << 8) | next() : x;
    }
    int? tid, tl0;
    var u = false, d = false;
    var sid = 0;
    if (l) {
      final x = next();
      tid = x >> 5;
      u = (x & 0x10) != 0;
      sid = (x >> 1) & 0x07;
      d = (x & 0x01) != 0;
      if (!f) tl0 = next();
    }
    final pDiffs = <int>[];
    if (f && pBit) {
      for (var n = 0; n < 3; n++) {
        final x = next();
        pDiffs.add(x >> 1);
        if ((x & 0x01) == 0) break;
      }
    }
    Vp9ScalabilityStructure? ss;
    if (v) {
      final x = next();
      final layers = (x >> 5) + 1;
      final resolutions = <(int, int)>[];
      if ((x & 0x10) != 0) {
        for (var n = 0; n < layers; n++) {
          final w = (next() << 8) | next();
          final h = (next() << 8) | next();
          resolutions.add((w, h));
        }
      }
      final group = <Vp9PictureGroupEntry>[];
      if ((x & 0x08) != 0) {
        final count = next();
        for (var n = 0; n < count; n++) {
          final g = next();
          final refs = (g >> 2) & 0x03;
          group.add(Vp9PictureGroupEntry(
              g >> 5, (g & 0x10) != 0, [for (var r = 0; r < refs; r++) next()]));
        }
      }
      ss = Vp9ScalabilityStructure(layers, resolutions, group);
    }
    return Vp9Descriptor._(
      interPicturePredicted: pBit,
      flexible: f,
      beginningOfFrame: (b0 & 0x08) != 0,
      endOfFrame: (b0 & 0x04) != 0,
      notReference: (b0 & 0x01) != 0,
      size: o,
      pictureId: pictureId,
      tid: tid,
      switchingUp: u,
      sid: sid,
      interLayerDependency: d,
      tl0PicIdx: tl0,
      pDiffs: pDiffs,
      ss: ss,
    );
  }
}

/// True if the RTP [payload] starts a VP9 keyframe: not inter-picture
/// predicted, beginning of a frame, base spatial layer.
bool vp9IsKeyframe(Uint8List payload) {
  try {
    final d = Vp9Descriptor.parse(payload);
    return !d.interPicturePredicted && d.beginningOfFrame && d.sid == 0;
  } on FormatException {
    return false;
  }
}

/// Packetize one VP9 frame (non-flexible mode, no layer indices).
List<Packet> packetizeVp9Frame({
  required Uint8List frame,
  required int ssrc,
  required int timestamp,
  required int startSeq,
  int payloadType = 98,
  int maxPayloadSize = 1200,
  int? pictureId,
}) {
  if (frame.isEmpty) return const [];
  final out = <Packet>[];
  var offset = 0;
  var seq = startSeq & 0xffff;
  while (offset < frame.length) {
    final chunk = (frame.length - offset).clamp(0, maxPayloadSize);
    final first = offset == 0;
    final last = offset + chunk >= frame.length;
    final descriptor = [
      (pictureId != null ? 0x80 : 0) | (first ? 0x08 : 0) | (last ? 0x04 : 0),
      if (pictureId != null) ...[
        0x80 | ((pictureId >> 8) & 0x7f),
        pictureId & 0xff,
      ],
    ];
    final payload = Uint8List(descriptor.length + chunk)
      ..setRange(0, descriptor.length, descriptor)
      ..setRange(descriptor.length, descriptor.length + chunk, frame, offset);
    out.add(buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: seq,
      marker: last,
      payload: payload,
    ));
    offset += chunk;
    seq = (seq + 1) & 0xffff;
  }
  return out;
}

/// Reassembles VP9 frames (B … E); a lost packet drops the frame.
class Vp9Depacketizer {
  final FrameAssembly _frame = FrameAssembly();

  Uint8List? push(Packet packet) {
    final Vp9Descriptor d;
    try {
      d = Vp9Descriptor.parse(packet.payload);
    } on FormatException {
      _frame.abort();
      return null;
    }
    final seq = packet.header.sequenceNumber;
    if (d.beginningOfFrame) {
      _frame.start(seq);
    } else if (!_frame.next(seq)) {
      return null;
    }
    _frame.add(Uint8List.sublistView(packet.payload, d.size));
    return d.endOfFrame ? _frame.finish() : null;
  }
}
