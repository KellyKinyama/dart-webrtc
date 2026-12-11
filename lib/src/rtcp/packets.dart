// RTCP packets (RFC 3550, 4585, 5104, draft-alvestrand-rmcat-remb,
// draft-holmer-rmcat-transport-wide-cc-extensions): parse and marshal.
//
// Malformed input only ever raises [RtcpFormatException]; invalid field
// values passed to `marshal` raise [ArgumentError].

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Raised by [parseRtcp] for input that is not well-formed RTCP.
class RtcpFormatException implements Exception {
  final String message;
  const RtcpFormatException(this.message);
  @override
  String toString() => 'RtcpFormatException: $message';
}

/// Common interface of every RTCP packet.
abstract class RtcpPacket {
  /// Wire encoding of this packet (a single, 32-bit aligned RTCP packet).
  Uint8List marshal();

  /// SSRCs this packet is about (pion's `DestinationSSRC`).
  List<int> get destinationSsrcs;
}

const _ptSR = 200;
const _ptRR = 201;
const _ptSDES = 202;
const _ptBYE = 203;
const _ptRTPFB = 205;
const _ptPSFB = 206;

const _fmtNack = 1;
const _fmtTwcc = 15;
const _fmtPli = 1;
const _fmtFir = 4;
const _fmtAfb = 15;

/// Parse a (possibly compound) RTCP datagram.
List<RtcpPacket> parseRtcp(Uint8List data) {
  if (data.isEmpty) throw const RtcpFormatException('empty packet');
  final out = <RtcpPacket>[];
  var o = 0;
  while (o < data.length) {
    if (data.length - o < 4) {
      throw const RtcpFormatException('truncated header');
    }
    if (data[o] >> 6 != 2) {
      throw RtcpFormatException('unsupported version ${data[o] >> 6}');
    }
    final len = (((data[o + 2] << 8) | data[o + 3]) + 1) * 4;
    if (o + len > data.length) {
      throw const RtcpFormatException('length exceeds buffer');
    }
    out.add(_parseOne(Uint8List.sublistView(data, o, o + len)));
    o += len;
  }
  return out;
}

/// Encode [packets] as one compound RTCP datagram.
Uint8List marshalRtcp(Iterable<RtcpPacket> packets) {
  final b = BytesBuilder(copy: false);
  for (final p in packets) {
    b.add(p.marshal());
  }
  return b.toBytes();
}

RtcpPacket _parseOne(Uint8List p) {
  final count = p[0] & 0x1f;
  final pt = p[1];

  // TWCC parses by its own symbol counts: real-world senders get the
  // padding count wrong, so it is ignored there.
  if (pt == _ptRTPFB && count == _fmtTwcc) return TransportLayerCC._parse(p);

  var end = p.length;
  if ((p[0] & 0x20) != 0) {
    final pad = p[end - 1];
    if (pad == 0 || pad > end - 4) {
      throw RtcpFormatException('invalid padding $pad');
    }
    end -= pad;
  }
  final q = Uint8List.sublistView(p, 0, end);

  switch (pt) {
    case _ptSR:
      return SenderReport._parse(q, count);
    case _ptRR:
      return ReceiverReport._parse(q, count);
    case _ptSDES:
      return SourceDescription._parse(q, count);
    case _ptBYE:
      return Goodbye._parse(q, count);
    case _ptRTPFB when count == _fmtNack:
      return TransportLayerNack._parse(q);
    case _ptPSFB when count == _fmtPli:
      return PictureLossIndication._parse(q);
    case _ptPSFB when count == _fmtFir:
      return FullIntraRequest._parse(q);
    case _ptPSFB when count == _fmtAfb && ReceiverEstimatedMaximumBitrate._is(q):
      return ReceiverEstimatedMaximumBitrate._parse(q);
  }
  return RawRtcpPacket(Uint8List.fromList(p));
}

// ---- byte helpers -----------------------------------------------------

int _u16(Uint8List b, int o) => (b[o] << 8) | b[o + 1];
int _u24(Uint8List b, int o) => (b[o] << 16) | (b[o + 1] << 8) | b[o + 2];
int _u32(Uint8List b, int o) =>
    ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) &
    0xffffffff;

void _need(bool ok, String what) {
  if (!ok) throw RtcpFormatException(what);
}

void _check(bool ok, String what) {
  if (!ok) throw ArgumentError(what);
}

/// Writes a packet whose total size is known up front.
class _Writer {
  final Uint8List bytes;
  final ByteData _view;
  int o = 0;

  _Writer(int size) : this._(Uint8List(size));
  _Writer._(this.bytes) : _view = ByteData.sublistView(bytes);

  /// Header for a packet of [bytes.length] bytes.
  void header(int countOrFmt, int pt, {bool padding = false}) {
    u8(0x80 | (padding ? 0x20 : 0) | (countOrFmt & 0x1f));
    u8(pt);
    u16(bytes.length ~/ 4 - 1);
  }

  void u8(int v) => bytes[o++] = v & 0xff;
  void u16(int v) {
    _view.setUint16(o, v & 0xffff);
    o += 2;
  }

  void u24(int v) {
    u8(v >> 16);
    u8(v >> 8);
    u8(v);
  }

  void u32(int v) {
    _view.setUint32(o, v & 0xffffffff);
    o += 4;
  }

  void u64(int v) {
    u32((v >> 32) & 0xffffffff);
    u32(v & 0xffffffff);
  }

  void add(List<int> b) {
    bytes.setRange(o, o + b.length, b);
    o += b.length;
  }
}

// ---- reports ----------------------------------------------------------

/// One report block of an SR/RR (RFC 3550 §6.4.1).
class ReceptionReport {
  final int ssrc;

  /// Fraction of packets lost since the last report, in 1/256 units.
  final int fractionLost;

  /// Cumulative number of packets lost (24 bits).
  final int totalLost;

  /// Extended highest sequence number received.
  final int lastSequenceNumber;

  /// Interarrival jitter, in RTP timestamp units.
  final int jitter;

  /// Middle 32 bits of the last SR's NTP timestamp (LSR).
  final int lastSenderReport;

  /// Delay since the last SR, in 1/65536 s (DLSR).
  final int delay;

  const ReceptionReport({
    required this.ssrc,
    this.fractionLost = 0,
    this.totalLost = 0,
    this.lastSequenceNumber = 0,
    this.jitter = 0,
    this.lastSenderReport = 0,
    this.delay = 0,
  });

  static const _size = 24;

  static ReceptionReport _parse(Uint8List b, int o) => ReceptionReport(
        ssrc: _u32(b, o),
        fractionLost: b[o + 4],
        totalLost: _u24(b, o + 5),
        lastSequenceNumber: _u32(b, o + 8),
        jitter: _u32(b, o + 12),
        lastSenderReport: _u32(b, o + 16),
        delay: _u32(b, o + 20),
      );

  void _write(_Writer w) {
    _check(fractionLost >= 0 && fractionLost <= 0xff, 'fractionLost');
    _check(totalLost >= 0 && totalLost <= 0xffffff, 'totalLost');
    w
      ..u32(ssrc)
      ..u8(fractionLost)
      ..u24(totalLost)
      ..u32(lastSequenceNumber)
      ..u32(jitter)
      ..u32(lastSenderReport)
      ..u32(delay);
  }
}

List<ReceptionReport> _parseReports(Uint8List q, int start, int count) {
  _need(start + ReceptionReport._size * count <= q.length,
      'report count $count exceeds packet');
  return [
    for (var i = 0; i < count; i++)
      ReceptionReport._parse(q, start + ReceptionReport._size * i),
  ];
}

void _checkReports(List<ReceptionReport> reports, Uint8List ext) {
  _check(reports.length <= 31, 'at most 31 reception reports');
  _check(ext.length % 4 == 0, 'profile extensions must be 32-bit aligned');
}

/// Sender report (RFC 3550 §6.4.1).
class SenderReport implements RtcpPacket {
  final int ssrc;

  /// 64-bit NTP timestamp (as a two's-complement Dart int).
  final int ntpTime;
  final int rtpTime;
  final int packetCount;
  final int octetCount;
  final List<ReceptionReport> reports;

  /// Profile-specific extension bytes following the report blocks.
  final Uint8List profileExtensions;

  SenderReport({
    required this.ssrc,
    this.ntpTime = 0,
    this.rtpTime = 0,
    this.packetCount = 0,
    this.octetCount = 0,
    this.reports = const [],
    Uint8List? profileExtensions,
  }) : profileExtensions = profileExtensions ?? Uint8List(0);

  static SenderReport _parse(Uint8List q, int count) {
    _need(q.length >= 28, 'sender report too short');
    final start = 28;
    final reports = _parseReports(q, start, count);
    return SenderReport(
      ssrc: _u32(q, 4),
      ntpTime: (_u32(q, 8) << 32) | _u32(q, 12),
      rtpTime: _u32(q, 16),
      packetCount: _u32(q, 20),
      octetCount: _u32(q, 24),
      reports: reports,
      profileExtensions: Uint8List.fromList(
          q.sublist(start + ReceptionReport._size * count)),
    );
  }

  @override
  Uint8List marshal() {
    _checkReports(reports, profileExtensions);
    final w = _Writer(
        28 + ReceptionReport._size * reports.length + profileExtensions.length)
      ..header(reports.length, _ptSR)
      ..u32(ssrc)
      ..u64(ntpTime)
      ..u32(rtpTime)
      ..u32(packetCount)
      ..u32(octetCount);
    for (final r in reports) {
      r._write(w);
    }
    w.add(profileExtensions);
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [...reports.map((r) => r.ssrc), ssrc];
}

/// Receiver report (RFC 3550 §6.4.2).
class ReceiverReport implements RtcpPacket {
  final int ssrc;
  final List<ReceptionReport> reports;
  final Uint8List profileExtensions;

  ReceiverReport({
    required this.ssrc,
    this.reports = const [],
    Uint8List? profileExtensions,
  }) : profileExtensions = profileExtensions ?? Uint8List(0);

  static ReceiverReport _parse(Uint8List q, int count) {
    _need(q.length >= 8, 'receiver report too short');
    final reports = _parseReports(q, 8, count);
    return ReceiverReport(
      ssrc: _u32(q, 4),
      reports: reports,
      profileExtensions:
          Uint8List.fromList(q.sublist(8 + ReceptionReport._size * count)),
    );
  }

  @override
  Uint8List marshal() {
    _checkReports(reports, profileExtensions);
    final w = _Writer(
        8 + ReceptionReport._size * reports.length + profileExtensions.length)
      ..header(reports.length, _ptRR)
      ..u32(ssrc);
    for (final r in reports) {
      r._write(w);
    }
    w.add(profileExtensions);
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [for (final r in reports) r.ssrc];
}

// ---- SDES / BYE -------------------------------------------------------

/// SDES item types (RFC 3550 §6.5).
abstract final class SdesItemType {
  static const end = 0;
  static const cname = 1;
  static const name = 2;
  static const email = 3;
  static const phone = 4;
  static const loc = 5;
  static const tool = 6;
  static const note = 7;
  static const priv = 8;
}

class SdesItem {
  final int type;
  final String text;
  const SdesItem(this.type, this.text);
}

class SdesChunk {
  final int source;
  final List<SdesItem> items;
  const SdesChunk(this.source, this.items);

  int get _size {
    var n = 4;
    for (final i in items) {
      n += 2 + utf8.encode(i.text).length;
    }
    // At least one null octet, then pad to 32 bits.
    return n + (4 - n % 4);
  }
}

/// Source description (RFC 3550 §6.5).
class SourceDescription implements RtcpPacket {
  final List<SdesChunk> chunks;
  const SourceDescription(this.chunks);

  /// A single chunk carrying only a CNAME.
  factory SourceDescription.cname(int ssrc, String cname) =>
      SourceDescription([
        SdesChunk(ssrc, [SdesItem(SdesItemType.cname, cname)]),
      ]);

  static SourceDescription _parse(Uint8List q, int count) {
    final chunks = <SdesChunk>[];
    var o = 4;
    for (var c = 0; c < count; c++) {
      _need(o + 4 <= q.length, 'truncated SDES chunk');
      final source = _u32(q, o);
      o += 4;
      final items = <SdesItem>[];
      for (;;) {
        _need(o < q.length, 'unterminated SDES chunk');
        final type = q[o];
        if (type == SdesItemType.end) {
          o = (o + 4) & ~3; // skip the null octet(s) to the next word
          break;
        }
        _need(o + 2 <= q.length, 'truncated SDES item');
        final len = q[o + 1];
        _need(o + 2 + len <= q.length, 'truncated SDES item');
        items.add(SdesItem(type,
            utf8.decode(q.sublist(o + 2, o + 2 + len), allowMalformed: true)));
        o += 2 + len;
      }
      chunks.add(SdesChunk(source, items));
    }
    return SourceDescription(chunks);
  }

  @override
  Uint8List marshal() {
    _check(chunks.length <= 31, 'at most 31 SDES chunks');
    var size = 4;
    for (final c in chunks) {
      size += c._size;
    }
    final w = _Writer(size)..header(chunks.length, _ptSDES);
    for (final c in chunks) {
      final start = w.o;
      w.u32(c.source);
      for (final i in c.items) {
        _check(i.type > 0 && i.type <= 0xff, 'SDES item type');
        final text = utf8.encode(i.text);
        _check(text.length <= 0xff, 'SDES item longer than 255 bytes');
        w
          ..u8(i.type)
          ..u8(text.length)
          ..add(text);
      }
      w.o = start + c._size; // null terminator + padding are already zero
    }
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [for (final c in chunks) c.source];
}

/// BYE (RFC 3550 §6.6).
class Goodbye implements RtcpPacket {
  final List<int> sources;
  final String? reason;
  const Goodbye({required this.sources, this.reason});

  static Goodbye _parse(Uint8List q, int count) {
    var o = 4 + 4 * count;
    _need(o <= q.length, 'BYE source count exceeds packet');
    final sources = [for (var i = 0; i < count; i++) _u32(q, 4 + 4 * i)];
    String? reason;
    if (o < q.length) {
      final len = q[o];
      _need(o + 1 + len <= q.length, 'truncated BYE reason');
      reason = utf8.decode(q.sublist(o + 1, o + 1 + len), allowMalformed: true);
    }
    return Goodbye(sources: sources, reason: reason);
  }

  @override
  Uint8List marshal() {
    _check(sources.length <= 31, 'at most 31 BYE sources');
    final text = reason == null ? null : utf8.encode(reason!);
    _check(text == null || text.length <= 0xff, 'BYE reason too long');
    var size = 4 + 4 * sources.length;
    if (text != null) size += (1 + text.length + 3) & ~3;
    final w = _Writer(size)..header(sources.length, _ptBYE);
    for (final s in sources) {
      w.u32(s);
    }
    if (text != null) {
      w
        ..u8(text.length)
        ..add(text);
    }
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => sources;
}

// ---- feedback ---------------------------------------------------------

/// One generic NACK FCI entry (RFC 4585 §6.2.1).
class NackPair {
  /// First lost sequence number.
  final int packetId;

  /// Bitmask of further losses: bit i means `packetId + i + 1` was lost.
  final int lostPackets;

  const NackPair(this.packetId, [this.lostPackets = 0]);

  /// Sequence numbers this pair reports lost.
  List<int> get sequenceNumbers => [
        packetId,
        for (var i = 0; i < 16; i++)
          if ((lostPackets >> i) & 1 == 1) (packetId + i + 1) & 0xffff,
      ];

  /// Pack lost sequence numbers (in send order) into as few pairs as the
  /// order allows. Handles 16-bit wrap-around.
  static List<NackPair> fromSequenceNumbers(Iterable<int> seqs) {
    final out = <NackPair>[];
    int? pid;
    var blp = 0;
    for (final raw in seqs) {
      final s = raw & 0xffff;
      if (pid != null) {
        final diff = (s - pid) & 0xffff;
        if (diff == 0) continue;
        if (diff <= 16) {
          blp |= 1 << (diff - 1);
          continue;
        }
        out.add(NackPair(pid, blp));
      }
      pid = s;
      blp = 0;
    }
    if (pid != null) out.add(NackPair(pid, blp));
    return out;
  }
}

/// Generic NACK (RTPFB fmt 1, RFC 4585 §6.2.1).
class TransportLayerNack implements RtcpPacket {
  final int senderSsrc;
  final int mediaSsrc;
  final List<NackPair> pairs;
  const TransportLayerNack({
    required this.senderSsrc,
    required this.mediaSsrc,
    required this.pairs,
  });

  /// Every sequence number reported lost, in packet order.
  List<int> get lostSequenceNumbers =>
      [for (final p in pairs) ...p.sequenceNumbers];

  static TransportLayerNack _parse(Uint8List q) {
    _need(q.length >= 12 && (q.length - 12) % 4 == 0, 'malformed NACK');
    return TransportLayerNack(
      senderSsrc: _u32(q, 4),
      mediaSsrc: _u32(q, 8),
      pairs: [
        for (var o = 12; o < q.length; o += 4)
          NackPair(_u16(q, o), _u16(q, o + 2)),
      ],
    );
  }

  @override
  Uint8List marshal() {
    final w = _Writer(12 + 4 * pairs.length)
      ..header(_fmtNack, _ptRTPFB)
      ..u32(senderSsrc)
      ..u32(mediaSsrc);
    for (final p in pairs) {
      w
        ..u16(p.packetId)
        ..u16(p.lostPackets);
    }
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [mediaSsrc];
}

/// Picture loss indication (PSFB fmt 1, RFC 4585 §6.3.1).
class PictureLossIndication implements RtcpPacket {
  final int senderSsrc;
  final int mediaSsrc;
  const PictureLossIndication(
      {required this.senderSsrc, required this.mediaSsrc});

  static PictureLossIndication _parse(Uint8List q) {
    _need(q.length >= 12, 'PLI too short');
    return PictureLossIndication(
        senderSsrc: _u32(q, 4), mediaSsrc: _u32(q, 8));
  }

  @override
  Uint8List marshal() => (_Writer(12)
        ..header(_fmtPli, _ptPSFB)
        ..u32(senderSsrc)
        ..u32(mediaSsrc))
      .bytes;

  @override
  List<int> get destinationSsrcs => [mediaSsrc];
}

/// One FIR FCI entry (RFC 5104 §4.3.1).
class FirEntry {
  final int ssrc;
  final int sequenceNumber;
  const FirEntry(this.ssrc, this.sequenceNumber);
}

/// Full intra request (PSFB fmt 4, RFC 5104 §4.3.1).
class FullIntraRequest implements RtcpPacket {
  final int senderSsrc;

  /// Always 0 on the wire per RFC 5104; kept for round-tripping.
  final int mediaSsrc;
  final List<FirEntry> entries;
  const FullIntraRequest({
    required this.senderSsrc,
    this.mediaSsrc = 0,
    required this.entries,
  });

  static FullIntraRequest _parse(Uint8List q) {
    _need(q.length >= 12 && (q.length - 12) % 8 == 0, 'malformed FIR');
    return FullIntraRequest(
      senderSsrc: _u32(q, 4),
      mediaSsrc: _u32(q, 8),
      entries: [
        for (var o = 12; o < q.length; o += 8) FirEntry(_u32(q, o), q[o + 4]),
      ],
    );
  }

  @override
  Uint8List marshal() {
    final w = _Writer(12 + 8 * entries.length)
      ..header(_fmtFir, _ptPSFB)
      ..u32(senderSsrc)
      ..u32(mediaSsrc);
    for (final e in entries) {
      w
        ..u32(e.ssrc)
        ..u8(e.sequenceNumber)
        ..u24(0);
    }
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [for (final e in entries) e.ssrc];
}

/// Receiver estimated maximum bitrate (PSFB fmt 15 "REMB",
/// draft-alvestrand-rmcat-remb).
class ReceiverEstimatedMaximumBitrate implements RtcpPacket {
  final int senderSsrc;

  /// Bits per second. Encoded as an 18-bit mantissa and 6-bit exponent, so
  /// precision is lost (rounded down) for large values.
  final double bitrate;
  final List<int> ssrcs;

  const ReceiverEstimatedMaximumBitrate({
    required this.senderSsrc,
    required this.bitrate,
    this.ssrcs = const [],
  });

  static const _mantissaBits = 18;
  // Mantissa all ones, exponent 63. Doubles: 2^63 overflows a Dart int.
  static final double _max = 0x3ffff * math.pow(2.0, 63).toDouble();

  static bool _is(Uint8List q) =>
      q.length >= 20 &&
      q[12] == 0x52 && // R
      q[13] == 0x45 && // E
      q[14] == 0x4D && // M
      q[15] == 0x42; // B

  static ReceiverEstimatedMaximumBitrate _parse(Uint8List q) {
    final n = q[16];
    _need(20 + 4 * n <= q.length, 'REMB SSRC count exceeds packet');
    final exp = q[17] >> 2;
    final mantissa = ((q[17] & 0x3) << 16) | (q[18] << 8) | q[19];
    return ReceiverEstimatedMaximumBitrate(
      senderSsrc: _u32(q, 4),
      bitrate: mantissa * math.pow(2.0, exp).toDouble(),
      ssrcs: [for (var i = 0; i < n; i++) _u32(q, 20 + 4 * i)],
    );
  }

  @override
  Uint8List marshal() {
    _check(!bitrate.isNaN && bitrate >= 0, 'bitrate must be >= 0');
    _check(ssrcs.length <= 0xff, 'at most 255 SSRCs');
    var b = math.min(bitrate, _max);
    var exp = 0;
    while (b >= (1 << _mantissaBits)) {
      b /= 2;
      exp++;
    }
    final mantissa = b.floor();
    final w = _Writer(20 + 4 * ssrcs.length)
      ..header(_fmtAfb, _ptPSFB)
      ..u32(senderSsrc)
      ..u32(0)
      ..add(const [0x52, 0x45, 0x4D, 0x42])
      ..u8(ssrcs.length)
      ..u8((exp << 2) | (mantissa >> 16))
      ..u16(mantissa);
    for (final s in ssrcs) {
      w.u32(s);
    }
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => ssrcs;
}

// ---- transport-wide congestion control --------------------------------

/// TWCC packet status symbols.
abstract final class TccSymbol {
  static const notReceived = 0;
  static const smallDelta = 1;
  static const largeDelta = 2;

  /// Two-bit vectors only: received, but no delta follows.
  static const receivedWithoutDelta = 3;
}

/// A TWCC packet status chunk.
sealed class TccChunk {
  const TccChunk();

  /// Status symbols this chunk describes, in order.
  List<int> get symbols;

  /// 16-bit wire encoding.
  int toBits();
}

/// Run-length chunk: [runLength] packets with the same [symbol].
class TccRunLengthChunk extends TccChunk {
  final int symbol;
  final int runLength;
  const TccRunLengthChunk(this.symbol, this.runLength);

  @override
  List<int> get symbols => List.filled(runLength, symbol);

  @override
  int toBits() {
    _check(symbol >= 0 && symbol <= 3, 'TWCC symbol');
    _check(runLength >= 0 && runLength <= 0x1fff, 'TWCC run length');
    return (symbol << 13) | runLength;
  }
}

/// Status vector chunk: up to 14 one-bit or 7 two-bit symbols.
class TccStatusVectorChunk extends TccChunk {
  final bool isTwoBit;
  @override
  final List<int> symbols;

  const TccStatusVectorChunk.oneBit(this.symbols) : isTwoBit = false;
  const TccStatusVectorChunk.twoBit(this.symbols) : isTwoBit = true;

  @override
  int toBits() {
    final capacity = isTwoBit ? 7 : 14;
    _check(symbols.length <= capacity, 'too many symbols for a status vector');
    var bits = 0x8000 | (isTwoBit ? 0x4000 : 0);
    for (var i = 0; i < symbols.length; i++) {
      final s = symbols[i];
      if (isTwoBit) {
        _check(s >= 0 && s <= 3, 'TWCC symbol');
        bits |= s << (12 - 2 * i);
      } else {
        _check(s == TccSymbol.notReceived || s == TccSymbol.smallDelta,
            'one-bit vectors only carry notReceived / smallDelta');
        bits |= s << (13 - i);
      }
    }
    return bits;
  }

  static TccStatusVectorChunk _fromBits(int bits) {
    if ((bits & 0x4000) != 0) {
      return TccStatusVectorChunk.twoBit(
          [for (var i = 0; i < 7; i++) (bits >> (12 - 2 * i)) & 0x3]);
    }
    return TccStatusVectorChunk.oneBit(
        [for (var i = 0; i < 14; i++) (bits >> (13 - i)) & 0x1]);
  }
}

/// Receive delta of one packet, in microseconds (multiples of 250 µs).
class TccRecvDelta {
  /// [TccSymbol.smallDelta] (1 byte, 0..63.75 ms) or
  /// [TccSymbol.largeDelta] (2 bytes, signed).
  final int symbol;
  final int deltaMicros;
  const TccRecvDelta(this.symbol, this.deltaMicros);
}

/// Transport-wide congestion control feedback (RTPFB fmt 15).
class TransportLayerCC implements RtcpPacket {
  final int senderSsrc;
  final int mediaSsrc;
  final int baseSequenceNumber;
  final int packetStatusCount;

  /// 24-bit reference time, in multiples of 64 ms.
  final int referenceTime;
  final int fbPktCount;
  final List<TccChunk> chunks;
  final List<TccRecvDelta> recvDeltas;

  const TransportLayerCC({
    required this.senderSsrc,
    required this.mediaSsrc,
    required this.baseSequenceNumber,
    required this.packetStatusCount,
    required this.referenceTime,
    required this.fbPktCount,
    required this.chunks,
    required this.recvDeltas,
  });

  static const _scale = 250;

  static TransportLayerCC _parse(Uint8List p) {
    _need(p.length >= 20, 'TWCC too short');
    final count = _u16(p, 14);
    final chunks = <TccChunk>[];
    var o = 20;
    var described = 0;
    while (described < count) {
      _need(o + 2 <= p.length, 'truncated TWCC chunk list');
      final bits = _u16(p, o);
      o += 2;
      final TccChunk chunk = (bits & 0x8000) == 0
          ? TccRunLengthChunk((bits >> 13) & 0x3, bits & 0x1fff)
          : TccStatusVectorChunk._fromBits(bits);
      chunks.add(chunk);
      described += chunk is TccRunLengthChunk
          ? chunk.runLength
          : chunk.symbols.length;
    }

    final deltas = <TccRecvDelta>[];
    var seen = 0;
    for (final c in chunks) {
      for (final s in c.symbols) {
        if (seen++ >= count) break;
        if (s == TccSymbol.smallDelta) {
          _need(o + 1 <= p.length, 'truncated TWCC deltas');
          deltas.add(TccRecvDelta(s, p[o] * _scale));
          o += 1;
        } else if (s == TccSymbol.largeDelta) {
          _need(o + 2 <= p.length, 'truncated TWCC deltas');
          deltas.add(TccRecvDelta(s, _u16(p, o).toSigned(16) * _scale));
          o += 2;
        }
      }
    }
    return TransportLayerCC(
      senderSsrc: _u32(p, 4),
      mediaSsrc: _u32(p, 8),
      baseSequenceNumber: _u16(p, 12),
      packetStatusCount: count,
      referenceTime: _u24(p, 16),
      fbPktCount: p[19],
      chunks: chunks,
      recvDeltas: deltas,
    );
  }

  @override
  Uint8List marshal() {
    var deltaBytes = 0;
    for (final d in recvDeltas) {
      final v = d.deltaMicros ~/ _scale;
      if (d.symbol == TccSymbol.smallDelta) {
        _check(v >= 0 && v <= 0xff, 'small delta out of range');
        deltaBytes += 1;
      } else if (d.symbol == TccSymbol.largeDelta) {
        _check(v >= -0x8000 && v <= 0x7fff, 'large delta out of range');
        deltaBytes += 2;
      } else {
        throw ArgumentError('recv delta symbol must be small or large');
      }
    }
    final content = 20 + 2 * chunks.length + deltaBytes;
    final pad = (4 - content % 4) % 4;
    final w = _Writer(content + pad)
      ..header(_fmtTwcc, _ptRTPFB, padding: pad > 0)
      ..u32(senderSsrc)
      ..u32(mediaSsrc)
      ..u16(baseSequenceNumber)
      ..u16(packetStatusCount)
      ..u24(referenceTime)
      ..u8(fbPktCount);
    for (final c in chunks) {
      w.u16(c.toBits());
    }
    for (final d in recvDeltas) {
      final v = d.deltaMicros ~/ _scale;
      if (d.symbol == TccSymbol.smallDelta) {
        w.u8(v);
      } else {
        w.u16(v);
      }
    }
    if (pad > 0) w.bytes[w.bytes.length - 1] = pad;
    return w.bytes;
  }

  @override
  List<int> get destinationSsrcs => [mediaSsrc];
}

// ---- unknown ----------------------------------------------------------

/// Any packet type/format this library doesn't model (APP, XR, other
/// feedback formats). Kept byte-for-byte.
class RawRtcpPacket implements RtcpPacket {
  final Uint8List bytes;
  const RawRtcpPacket(this.bytes);

  /// RTCP packet type (byte 1).
  int get packetType => bytes[1];

  @override
  Uint8List marshal() => Uint8List.fromList(bytes);

  @override
  List<int> get destinationSsrcs => const [];
}
