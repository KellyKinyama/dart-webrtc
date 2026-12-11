// AV1 RTP payload (AOM "RTP Payload Format For AV1"): aggregation header,
// temporal-unit packetization and reassembly, keyframe detection.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

/// Encode [value] as unsigned LEB128.
Uint8List writeLeb128(int value) {
  final out = <int>[];
  var v = value;
  do {
    var b = v & 0x7f;
    v >>= 7;
    if (v != 0) b |= 0x80;
    out.add(b);
  } while (v != 0);
  return Uint8List.fromList(out);
}

/// Decode unsigned LEB128 at [offset]; returns (value, bytes read). Throws
/// [FormatException] if truncated.
(int, int) readLeb128(Uint8List b, int offset) {
  var value = 0;
  for (var i = 0; i < 8; i++) {
    if (offset + i >= b.length) {
      throw const FormatException('truncated LEB128');
    }
    final byte = b[offset + i];
    value |= (byte & 0x7f) << (7 * i);
    if ((byte & 0x80) == 0) return (value, i + 1);
  }
  throw const FormatException('LEB128 too long');
}

/// The one-byte AV1 aggregation header.
class Av1AggregationHeader {
  /// Z: the first OBU element continues one from the previous packet.
  final bool continuesFromPrevious;

  /// Y: the last OBU element continues in the next packet.
  final bool continuesInNext;

  /// W: number of OBU elements (0 = every element is length-prefixed).
  final int obuCount;

  /// N: first packet of a coded video sequence.
  final bool newCodedVideoSequence;

  const Av1AggregationHeader({
    required this.continuesFromPrevious,
    required this.continuesInNext,
    required this.obuCount,
    required this.newCodedVideoSequence,
  });

  factory Av1AggregationHeader.parse(int b) => Av1AggregationHeader(
        continuesFromPrevious: (b & 0x80) != 0,
        continuesInNext: (b & 0x40) != 0,
        obuCount: (b >> 4) & 0x03,
        newCodedVideoSequence: (b & 0x08) != 0,
      );

  int toByte() =>
      (continuesFromPrevious ? 0x80 : 0) |
      (continuesInNext ? 0x40 : 0) |
      ((obuCount & 0x03) << 4) |
      (newCodedVideoSequence ? 0x08 : 0);
}

const _obuSequenceHeader = 1;
const _obuTemporalDelimiter = 2;

/// True if the RTP [payload] starts a new coded video sequence (N bit),
/// i.e. carries a keyframe with its sequence header.
bool av1IsKeyframe(Uint8List payload) =>
    payload.isNotEmpty &&
    Av1AggregationHeader.parse(payload[0]).newCodedVideoSequence;

/// OBUs of a low-overhead temporal unit, re-encoded without size fields
/// (the RTP form). Temporal delimiters are dropped.
List<Uint8List> _rtpObus(Uint8List tu) {
  final out = <Uint8List>[];
  var o = 0;
  while (o < tu.length) {
    final header = tu[o];
    final ext = (header & 0x04) != 0;
    final hasSize = (header & 0x02) != 0;
    final headerLen = ext ? 2 : 1;
    if (o + headerLen > tu.length) {
      throw const FormatException('truncated OBU header');
    }
    var p = o + headerLen;
    int payloadLen;
    if (hasSize) {
      final (len, n) = readLeb128(tu, p);
      p += n;
      payloadLen = len;
    } else {
      payloadLen = tu.length - p;
    }
    if (p + payloadLen > tu.length) {
      throw const FormatException('truncated OBU');
    }
    final type = (header >> 3) & 0x0f;
    if (type != _obuTemporalDelimiter) {
      out.add(Uint8List.fromList([
        header & ~0x02, // size field removed
        if (ext) tu[o + 1],
        ...tu.sublist(p, p + payloadLen),
      ]));
    }
    o = p + payloadLen;
  }
  return out;
}

/// Packetize one low-overhead AV1 temporal unit (OBUs with size fields).
/// Every OBU element is length-prefixed (W = 0); large OBUs are fragmented
/// with the Z / Y bits.
List<Packet> packetizeAv1TemporalUnit({
  required Uint8List temporalUnit,
  required int ssrc,
  required int timestamp,
  required int startSeq,
  int payloadType = 45,
  int maxPayloadSize = 1200,
}) {
  if (maxPayloadSize < 3) {
    throw ArgumentError.value(maxPayloadSize, 'maxPayloadSize', 'must be >= 3');
  }
  final obus = _rtpObus(temporalUnit);
  if (obus.isEmpty) return const [];
  final newSequence = obus.any((o) => ((o[0] >> 3) & 0x0f) == _obuSequenceHeader);

  final payloads = <(Av1AggregationHeader, List<int>)>[];
  var z = false;
  var body = <int>[];
  var obuIndex = 0;
  var obuOffset = 0;
  while (obuIndex < obus.length) {
    final obu = obus[obuIndex];
    final remaining = obu.length - obuOffset;
    final space = maxPayloadSize - 1 - body.length;
    final whole = writeLeb128(remaining).length + remaining;
    if (whole <= space) {
      body
        ..addAll(writeLeb128(remaining))
        ..addAll(obu.sublist(obuOffset));
      obuIndex++;
      obuOffset = 0;
      continue;
    }
    // Fragment: largest n with leb(n) + n <= space.
    var n = space - writeLeb128(space).length;
    while (n > 0 && writeLeb128(n).length + n > space) {
      n--;
    }
    if (n > 0) {
      body
        ..addAll(writeLeb128(n))
        ..addAll(obu.sublist(obuOffset, obuOffset + n));
      obuOffset += n;
    }
    payloads.add((
      Av1AggregationHeader(
        continuesFromPrevious: z,
        continuesInNext: n > 0,
        obuCount: 0,
        newCodedVideoSequence: false,
      ),
      body,
    ));
    z = n > 0;
    body = <int>[];
  }
  payloads.add((
    Av1AggregationHeader(
      continuesFromPrevious: z,
      continuesInNext: false,
      obuCount: 0,
      newCodedVideoSequence: false,
    ),
    body,
  ));

  final out = <Packet>[];
  for (var i = 0; i < payloads.length; i++) {
    final (h, b) = payloads[i];
    final header = Av1AggregationHeader(
      continuesFromPrevious: h.continuesFromPrevious,
      continuesInNext: h.continuesInNext,
      obuCount: 0,
      newCodedVideoSequence: newSequence && i == 0,
    );
    out.add(buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: (startSeq + i) & 0xffff,
      marker: i == payloads.length - 1,
      payload: Uint8List.fromList([header.toByte(), ...b]),
    ));
  }
  return out;
}

/// Reassembles AV1 temporal units (low-overhead format, size fields
/// restored) from RTP packets; a lost packet drops the temporal unit.
class Av1Depacketizer {
  final List<List<int>> _obus = [];
  List<int>? _partial;
  int? _lastSeq;
  bool _broken = false;

  Uint8List? push(Packet packet) {
    final seq = packet.header.sequenceNumber;
    final last = _lastSeq;
    if (last != null && seq != (last + 1) & 0xffff) _broken = true;
    _lastSeq = seq;
    try {
      _consume(packet.payload);
    } on FormatException {
      _broken = true;
    }
    if (!packet.header.marker) return null;

    final ok = !_broken && _partial == null;
    final tu = BytesBuilder(copy: false);
    if (ok) {
      for (final obu in _obus) {
        final ext = (obu[0] & 0x04) != 0;
        final headerLen = ext ? 2 : 1;
        tu
          ..add([obu[0] | 0x02, if (ext) obu[1]])
          ..add(writeLeb128(obu.length - headerLen))
          ..add(obu.sublist(headerLen));
      }
    }
    _obus.clear();
    _partial = null;
    _broken = false;
    return ok ? tu.takeBytes() : null;
  }

  void _consume(Uint8List p) {
    if (p.isEmpty) throw const FormatException('empty AV1 payload');
    final h = Av1AggregationHeader.parse(p[0]);
    if (h.continuesFromPrevious && _partial == null) _broken = true;
    if (!h.continuesFromPrevious && _partial != null) {
      _broken = true;
      _partial = null;
    }
    var o = 1;
    var index = 0;
    while (o < p.length) {
      index++;
      final lastElement = h.obuCount != 0 && index == h.obuCount;
      int len;
      if (lastElement) {
        len = p.length - o;
      } else {
        final (l, n) = readLeb128(p, o);
        o += n;
        len = l;
      }
      if (o + len > p.length) throw const FormatException('truncated element');
      final element = p.sublist(o, o + len);
      o += len;

      final isFirst = index == 1;
      final isLast = o >= p.length;
      final List<int> obu;
      if (isFirst && h.continuesFromPrevious && _partial != null) {
        obu = _partial!..addAll(element);
        _partial = null;
      } else {
        obu = [...element];
      }
      if (isLast && h.continuesInNext) {
        _partial = obu;
      } else if (obu.isNotEmpty) {
        _obus.add(obu);
      }
      if (lastElement) break;
    }
  }
}
