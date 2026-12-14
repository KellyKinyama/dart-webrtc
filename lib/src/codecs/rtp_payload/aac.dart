// RFC 3640 MPEG-4 AAC RTP payload, AAC-hbr mode (`mode=AAC-hbr;
// sizeLength=13;indexLength=3;indexDeltaLength=3`), the mode WebRTC
// gateways and RTSP cameras use:
//
//   AU-headers-length (16 bits, in bits) | AU-header(s) (16 bits each:
//   AU-size 13 | AU-Index(-delta) 3) | AU data
//
// One access unit per packet; one too big for a packet is fragmented, each
// fragment's header giving the whole AU's size, the marker on the last.
//
// Ported from rtp-packet (https://github.com/colocohen/rtp-packet,
// src/aac.js), Apache License 2.0; see NOTICE.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

const int _auHeaderBits = 16;
const int _maxAuSize = (1 << 13) - 1;

/// Packetizes one AAC access unit (a raw AAC frame, no ADTS header) with
/// RTP [timestamp] at the stream's sampling rate. Returns no packets for
/// an empty AU or one larger than 8191 bytes (AAC-hbr's limit).
List<Packet> packetizeAacFrame({
  required Uint8List frame,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  int payloadType = 97,
  int maxPayloadSize = 1200,
}) {
  if (frame.isEmpty || frame.length > _maxAuSize) return const [];
  final perPacket = maxPayloadSize - 4;
  if (perPacket <= 0) {
    throw ArgumentError.value(maxPayloadSize, 'maxPayloadSize');
  }
  final out = <Packet>[];
  var seq = sequenceNumber;
  for (var off = 0; off < frame.length; off += perPacket) {
    final end = off + perPacket < frame.length ? off + perPacket : frame.length;
    final payload = Uint8List(4 + end - off)
      ..[0] = 0
      ..[1] = _auHeaderBits
      ..[2] = (frame.length >> 5) & 0xff
      ..[3] = (frame.length << 3) & 0xff
      ..setRange(4, 4 + end - off, frame, off);
    out.add(buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: seq,
      marker: end == frame.length,
      payload: payload,
    ));
    seq = (seq + 1) & 0xffff;
  }
  return out;
}

/// An AAC access unit taken out of RTP.
class AacFrame {
  const AacFrame(this.data, this.timestamp);
  final Uint8List data;
  final int timestamp;
}

/// Unpacks AAC-hbr packets: several AUs in one packet, or one AU in
/// fragments (a lost fragment drops the AU).
class AacDepacketizer {
  AacDepacketizer({this.samplesPerFrame = 1024});

  /// Timestamp step between AUs packed in one packet (1024 for AAC-LC).
  final int samplesPerFrame;

  BytesBuilder? _frag;
  int _fragSize = 0;
  int _fragTs = 0;
  int? _lastSeq;

  /// Feed one packet; returns the AUs it completes. Throws
  /// [FormatException] on a payload that isn't AAC-hbr.
  List<AacFrame> push(Packet packet) {
    final p = packet.payload;
    final seq = packet.header.sequenceNumber;
    final prevSeq = _lastSeq;
    _lastSeq = seq;
    if (p.length < 2) return const [];
    final headerBits = (p[0] << 8) | p[1];
    if (headerBits % _auHeaderBits != 0) {
      throw FormatException('AU-headers-length $headerBits is not AAC-hbr');
    }
    final n = headerBits ~/ _auHeaderBits;
    final dataStart = 2 + n * 2;
    if (n == 0 || dataStart > p.length) {
      throw const FormatException('AU headers past the payload end');
    }
    final sizes = [
      for (var i = 0; i < n; i++) (p[2 + 2 * i] << 5) | (p[3 + 2 * i] >> 3),
    ];
    final ts = packet.header.timestamp;
    if (n == 1) {
      final size = sizes[0];
      final avail = p.length - dataStart;
      if (avail < size || _frag != null) {
        return _fragment(
            p, dataStart, size, ts, seq, prevSeq, packet.header.marker);
      }
      if (avail > size) {
        throw const FormatException('AU data longer than its AU-size');
      }
      return [AacFrame(Uint8List.sublistView(p, dataStart), ts)];
    }
    _frag = null;
    final out = <AacFrame>[];
    var o = dataStart;
    for (var i = 0; i < n; i++) {
      if (o + sizes[i] > p.length) {
        throw FormatException('AU $i past the payload end');
      }
      out.add(AacFrame(Uint8List.sublistView(p, o, o + sizes[i]),
          (ts + i * samplesPerFrame) & 0xffffffff));
      o += sizes[i];
    }
    return out;
  }

  List<AacFrame> _fragment(Uint8List p, int start, int size, int ts, int seq,
      int? prevSeq, bool marker) {
    final continues = _frag != null &&
        _fragSize == size &&
        _fragTs == ts &&
        prevSeq != null &&
        seq == (prevSeq + 1) & 0xffff;
    if (!continues) {
      _frag = BytesBuilder(copy: false);
      _fragSize = size;
      _fragTs = ts;
    }
    final frag = _frag!..add(Uint8List.sublistView(p, start));
    if (!marker) return const [];
    _frag = null;
    if (frag.length != size) return const []; // lost a middle fragment
    return [AacFrame(frag.takeBytes(), ts)];
  }

  void reset() {
    _frag = null;
    _lastSeq = null;
  }
}
