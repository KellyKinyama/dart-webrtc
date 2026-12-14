// H.265/HEVC RTP payload (RFC 7798): single NAL unit packets, aggregation
// packets (AP, type 48) and fragmentation units (FU, type 49).
//
// HEVC NAL header (2 bytes): F(1) | Type(6) | LayerId(6) | TID(3).
//
// Ported from rtp-packet (https://github.com/colocohen/rtp-packet,
// src/h265.js), Apache License 2.0; see NOTICE.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import '../h264/h264_rtp.dart' show splitAnnexB;
import 'rtp_build.dart';

const int _nalAp = 48;
const int _nalFu = 49;

int _nalType(Uint8List nal) => (nal[0] >> 1) & 0x3f;

/// IRAP pictures (BLA, IDR, CRA: NAL types 16-23) start a decodable stream.
bool _isIrap(int type) => type >= 16 && type <= 23;

/// Packetizes ONE H.265 access unit (NAL units without start codes; use
/// [splitAnnexB] for an Annex-B stream). Each NAL unit up to
/// [maxPayloadSize] bytes is a single-NAL packet, a larger one is sent as
/// FUs; the AU's last packet has the marker bit. With [aggregate], NAL units
/// that fit are packed into APs (e.g. VPS/SPS/PPS before an IDR).
List<Packet> packetizeH265AccessUnit({
  required List<Uint8List> nalus,
  required int ssrc,
  required int timestamp,
  required int startSeq,
  int payloadType = 98,
  int maxPayloadSize = 1200,
  bool aggregate = false,
}) {
  if (maxPayloadSize < 4) {
    throw ArgumentError.value(maxPayloadSize, 'maxPayloadSize');
  }
  final nals = nalus.where((n) => n.length >= 2).toList();
  final payloads = <Uint8List>[];
  var i = 0;
  while (i < nals.length) {
    if (aggregate) {
      // Greedily take the run of NAL units that fits in one AP.
      var size = 2, j = i;
      while (j < nals.length && size + 2 + nals[j].length <= maxPayloadSize) {
        size += 2 + nals[j].length;
        j++;
      }
      if (j - i >= 2) {
        payloads.add(buildH265Ap(nals.sublist(i, j)));
        i = j;
        continue;
      }
    }
    final nal = nals[i++];
    if (nal.length <= maxPayloadSize) {
      payloads.add(nal);
    } else {
      payloads.addAll(_fragment(nal, maxPayloadSize));
    }
  }
  final out = <Packet>[];
  var seq = startSeq & 0xffff;
  for (var k = 0; k < payloads.length; k++) {
    out.add(buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: seq,
      marker: k == payloads.length - 1,
      payload: payloads[k],
    ));
    seq = (seq + 1) & 0xffff;
  }
  return out;
}

/// An aggregation packet payload holding [nalus] (RFC 7798 §4.4.2): its
/// header has the lowest LayerId and TID of the NAL units, and F if any
/// has it.
Uint8List buildH265Ap(List<Uint8List> nalus) {
  var f = 0, layerId = 63, tid = 7, size = 2;
  for (final n in nalus) {
    if (n.length < 2 || n.length > 0xffff) {
      throw ArgumentError('a NAL unit of ${n.length} bytes cannot go in an AP');
    }
    f |= n[0] & 0x80;
    final lid = ((n[0] & 0x01) << 5) | (n[1] >> 3);
    if (lid < layerId) layerId = lid;
    if ((n[1] & 0x07) < tid) tid = n[1] & 0x07;
    size += 2 + n.length;
  }
  final out = Uint8List(size)
    ..[0] = f | (_nalAp << 1) | (layerId >> 5)
    ..[1] = ((layerId & 0x1f) << 3) | tid;
  var o = 2;
  for (final n in nalus) {
    out[o] = n.length >> 8;
    out[o + 1] = n.length & 0xff;
    out.setRange(o + 2, o + 2 + n.length, n);
    o += 2 + n.length;
  }
  return out;
}

List<Uint8List> _fragment(Uint8List nal, int maxPayloadSize) {
  final hi = (nal[0] & 0x81) | (_nalFu << 1);
  final lo = nal[1];
  final type = _nalType(nal);
  final per = maxPayloadSize - 3;
  final out = <Uint8List>[];
  for (var off = 2; off < nal.length; off += per) {
    final end = off + per < nal.length ? off + per : nal.length;
    out.add(Uint8List(3 + end - off)
      ..[0] = hi
      ..[1] = lo
      ..[2] = (off == 2 ? 0x80 : 0) | (end == nal.length ? 0x40 : 0) | type
      ..setRange(3, 3 + end - off, nal, off));
  }
  return out;
}

/// Whether an H.265 RTP payload starts an IRAP picture (keyframe): an IRAP
/// NAL unit, an AP holding one, or the first FU of one.
bool h265IsKeyframe(Uint8List payload) {
  if (payload.length < 2) return false;
  final type = _nalType(payload);
  if (type < _nalAp) return _isIrap(type);
  if (type == _nalAp) {
    var o = 2;
    while (o + 2 <= payload.length) {
      final size = (payload[o] << 8) | payload[o + 1];
      o += 2;
      if (o + size > payload.length) return false;
      if (size >= 2 && _isIrap((payload[o] >> 1) & 0x3f)) return true;
      o += size;
    }
    return false;
  }
  if (type == _nalFu && payload.length >= 3) {
    return payload[2] & 0x80 != 0 && _isIrap(payload[2] & 0x3f);
  }
  return false;
}

/// An H.265 access unit taken out of RTP.
class H265AccessUnit {
  H265AccessUnit(this.nalus, this.timestamp, this.keyframe);

  /// NAL units without start codes.
  final List<Uint8List> nalus;
  final int timestamp;

  /// Contains an IRAP picture.
  final bool keyframe;

  /// The NAL units as an Annex-B stream (4-byte start codes).
  Uint8List get annexB {
    final b = BytesBuilder(copy: false);
    for (final n in nalus) {
      b
        ..add(const [0, 0, 0, 1])
        ..add(n);
    }
    return b.takeBytes();
  }
}

/// Reassembles H.265 access units: splits APs, joins FUs and returns the
/// AU on its marker packet. A gap in a FU drops that NAL unit; a new
/// timestamp drops an unfinished AU.
class H265Depacketizer {
  final _nalus = <Uint8List>[];
  BytesBuilder? _fu;
  int? _fuSeq;
  int? _ts;
  bool _key = false;

  /// Feed one packet; returns the access unit when its marker arrives.
  /// Throws [FormatException] on a malformed payload.
  H265AccessUnit? push(Packet packet) {
    final p = packet.payload;
    if (p.length < 2) return null;
    final ts = packet.header.timestamp;
    final seq = packet.header.sequenceNumber;
    if (_ts != null && ts != _ts) _clear();
    _ts = ts;
    final type = _nalType(p);
    if (type == _nalAp) {
      var o = 2;
      while (o + 2 <= p.length) {
        final size = (p[o] << 8) | p[o + 1];
        o += 2;
        if (o + size > p.length) {
          throw const FormatException('H.265 AP truncated');
        }
        if (size >= 2) _add(Uint8List.sublistView(p, o, o + size));
        o += size;
      }
    } else if (type == _nalFu) {
      if (p.length < 3) throw const FormatException('H.265 FU truncated');
      final fu = p[2];
      if (fu & 0x80 != 0) {
        _fu = BytesBuilder(copy: false)
          ..add([(p[0] & 0x81) | ((fu & 0x3f) << 1), p[1]]);
      } else if (_fu == null ||
          _fuSeq == null ||
          seq != (_fuSeq! + 1) & 0xffff) {
        _fu = null; // its start (or a middle) was lost
      }
      final b = _fu;
      if (b != null) {
        b.add(Uint8List.sublistView(p, 3));
        _fuSeq = seq;
        if (fu & 0x40 != 0) {
          _add(b.takeBytes());
          _fu = null;
        }
      }
    } else if (type < _nalAp) {
      _add(p);
    } else {
      throw FormatException('unsupported H.265 NAL type $type');
    }
    if (!packet.header.marker || _nalus.isEmpty) return null;
    final au = H265AccessUnit(List.of(_nalus), ts, _key);
    _clear();
    _ts = null;
    return au;
  }

  void _add(Uint8List nal) {
    _nalus.add(nal);
    if (_isIrap(_nalType(nal))) _key = true;
  }

  void _clear() {
    _nalus.clear();
    _fu = null;
    _key = false;
  }

  void reset() {
    _clear();
    _ts = null;
  }
}
