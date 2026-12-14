// RFC 2198 RED: redundant audio. Each packet carries the current frame and
// copies of the previous ones, so a lost packet is repaired from the next.
//
//   redundant block header (4 bytes each): F=1 | PT(7) | ts offset(14) | length(10)
//   primary block header (1 byte, last):   F=0 | PT(7)
//   ...then the blocks' data in the same order.
//
// Ported from rtp-packet (https://github.com/colocohen/rtp-packet,
// src/red.js), Apache License 2.0; see NOTICE.

import 'dart:collection';
import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

const int _maxTsOffset = 0x3fff;
const int _maxBlockLength = 0x3ff;

/// One block of a RED payload.
class RedBlock {
  const RedBlock({
    required this.payloadType,
    required this.timestampOffset,
    required this.data,
    required this.primary,
  });

  /// Payload type of the wrapped codec.
  final int payloadType;

  /// How far before the packet's timestamp this block's frame starts (0 for
  /// the primary).
  final int timestampOffset;
  final Uint8List data;
  final bool primary;
}

/// Parses a RED payload into its blocks in wire order (the primary last);
/// null when it is malformed.
List<RedBlock>? parseRed(Uint8List p) {
  final headers = <(int, int, int)>[]; // pt, tsOffset, length (-1 primary)
  var o = 0;
  while (true) {
    if (o >= p.length) return null;
    final b0 = p[o];
    if (b0 & 0x80 == 0) {
      headers.add((b0 & 0x7f, 0, -1));
      o += 1;
      break;
    }
    if (o + 4 > p.length) return null;
    headers.add((
      b0 & 0x7f,
      (p[o + 1] << 6) | (p[o + 2] >> 2),
      ((p[o + 2] & 0x03) << 8) | p[o + 3],
    ));
    o += 4;
  }
  final blocks = <RedBlock>[];
  for (final (pt, off, len) in headers) {
    final primary = len < 0;
    final n = primary ? p.length - o : len;
    if (o + n > p.length) return null;
    blocks.add(RedBlock(
      payloadType: pt,
      timestampOffset: off,
      data: Uint8List.sublistView(p, o, o + n),
      primary: primary,
    ));
    o += n;
  }
  return blocks;
}

/// Wraps audio frames in RED: one packet per frame, carrying up to
/// [redundancy] previous frames. A previous frame whose offset or length
/// doesn't fit RED's fields is left out.
class RedPacketizer {
  RedPacketizer({
    required this.ssrc,
    required this.payloadType,
    required this.innerPayloadType,
    this.redundancy = 1,
    int initialSequenceNumber = 0,
  }) : _seq = initialSequenceNumber & 0xffff {
    if (redundancy < 0) throw ArgumentError.value(redundancy, 'redundancy');
  }

  final int ssrc;

  /// The RED payload type (`a=rtpmap:<pt> red/<rate>`).
  final int payloadType;

  /// The wrapped codec's payload type.
  final int innerPayloadType;

  /// Previous frames per packet (Chrome uses 1).
  final int redundancy;

  int _seq;
  bool _sentFirst = false;
  final _history = Queue<(int, Uint8List)>(); // timestamp, frame

  /// RED packet for [frame] with RTP [timestamp] (wrapped codec's clock).
  Packet packetize(Uint8List frame, int timestamp) {
    timestamp &= 0xffffffff;
    final blocks = <(int, Uint8List)>[];
    for (final (ts, data) in _history) {
      final off = (timestamp - ts) & 0xffffffff;
      if (off > _maxTsOffset || data.length > _maxBlockLength) continue;
      blocks.add((off, data));
    }
    final b = BytesBuilder(copy: false);
    for (final (off, data) in blocks) {
      b.add([
        0x80 | (innerPayloadType & 0x7f),
        (off >> 6) & 0xff,
        ((off & 0x3f) << 2) | ((data.length >> 8) & 0x03),
        data.length & 0xff,
      ]);
    }
    b.addByte(innerPayloadType & 0x7f);
    for (final (_, data) in blocks) {
      b.add(data);
    }
    b.add(frame);
    if (redundancy > 0) {
      // A copy: the caller may reuse its buffer for the next frame.
      _history.addLast((timestamp, Uint8List.fromList(frame)));
      while (_history.length > redundancy) {
        _history.removeFirst();
      }
    }
    final packet = buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: _seq,
      marker: !_sentFirst,
      payload: b.takeBytes(),
    );
    _seq = (_seq + 1) & 0xffff;
    _sentFirst = true;
    return packet;
  }
}

/// A frame taken out of a RED packet.
class RedFrame {
  const RedFrame(this.payloadType, this.timestamp, this.data,
      {required this.recovered, required this.marker});

  final int payloadType;
  final int timestamp;
  final Uint8List data;

  /// Taken from a redundant block: its own packet never arrived.
  final bool recovered;

  /// The RED packet's marker bit (primary frames only).
  final bool marker;
}

/// Unwraps RED packets: returns the primary frame plus any redundant copy
/// of a frame not delivered before, oldest first, each timestamp once.
class RedDepacketizer {
  RedDepacketizer({this.historySize = 64});

  /// How many delivered timestamps are remembered for deduplication.
  final int historySize;

  final _seen = <int>{}; // insertion-ordered

  /// Feed one RED packet. Throws [FormatException] if it is malformed.
  List<RedFrame> push(Packet packet) {
    if (packet.payload.isEmpty) return const [];
    final blocks = parseRed(packet.payload);
    if (blocks == null) throw const FormatException('malformed RED payload');
    final byTs = <int, RedBlock>{};
    for (final blk in blocks) {
      final ts = (packet.header.timestamp - blk.timestampOffset) & 0xffffffff;
      // The primary is last in wire order, so it wins a tie with a copy.
      if (!_seen.contains(ts)) byTs[ts] = blk;
    }
    // Oldest first, wrap-safe (offsets are at most 14 bits).
    final keys = byTs.keys.toList()
      ..sort((a, b) => ((a - b + 0x80000000) & 0xffffffff) - 0x80000000);
    final out = <RedFrame>[];
    for (final ts in keys) {
      final blk = byTs[ts]!;
      _seen.add(ts);
      while (_seen.length > historySize) {
        _seen.remove(_seen.first);
      }
      out.add(RedFrame(blk.payloadType, ts, blk.data,
          recovered: !blk.primary,
          marker: blk.primary && packet.header.marker));
    }
    return out;
  }

  void reset() => _seen.clear();
}
