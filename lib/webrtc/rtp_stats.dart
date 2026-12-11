// Per-SSRC RTP statistics (W3C `inbound-rtp`, `outbound-rtp`,
// `remote-inbound-rtp`), computed as in RFC 3550 §6.4 / §A.3 / §A.8.

import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/rtcp/packets.dart';

import 'rtc_stats.dart';

class _Inbound {
  final String kind;
  final int clockRate;
  String? mid;
  String? rid;
  int packets = 0;
  int bytes = 0;
  int? baseExt;
  int maxSeq = 0;
  int cycles = 0;
  double jitter = 0; // RTP timestamp units
  double? lastTransit;
  _Inbound(this.kind, this.clockRate);

  int get maxExt => cycles + maxSeq;
}

class _Outbound {
  final String kind;
  final int clockRate;
  String? mid;
  int packets = 0;
  int bytes = 0;
  _Outbound(this.kind, this.clockRate);
}

class _RemoteInbound {
  double fractionLost = 0;
  int packetsLost = 0;
  int jitter = 0;
  double? roundTripTime;
}

/// Collects per-SSRC counters for `RTCPeerConnection.getStats()`.
class RtpStatsCollector {
  final int Function() _nowMicros;

  RtpStatsCollector({int Function()? nowMicros})
      : _nowMicros = nowMicros ?? _wallClockMicros;

  static int _wallClockMicros() => DateTime.now().microsecondsSinceEpoch;

  final Map<int, _Inbound> _inbound = {};
  final Map<int, _Outbound> _outbound = {};
  final Map<int, _RemoteInbound> _remote = {};

  /// Middle 32 bits of the NTP time of each SR we sent → local send time.
  final Map<int, int> _sentSr = {};

  /// Record a received (decrypted) RTP packet.
  void onRtpReceived(Uint8List rtp,
      {required String kind,
      required int clockRate,
      String? mid,
      String? rid}) {
    final h = _header(rtp);
    if (h == null) return;
    final s = _inbound.putIfAbsent(h.ssrc, () => _Inbound(kind, clockRate))
      ..mid ??= mid
      ..rid ??= rid
      ..packets += 1
      ..bytes += rtp.length - h.size;

    // Extended highest sequence number (RFC 3550 §A.1).
    final seq = h.seq;
    if (s.baseExt == null) {
      s.baseExt = seq;
      s.maxSeq = seq;
    } else if (seq < s.maxSeq && s.maxSeq - seq > 0x8000) {
      s.cycles += 0x10000; // wrapped forward
      s.maxSeq = seq;
    } else if (seq > s.maxSeq && seq - s.maxSeq > 0x8000) {
      // A late packet from before the last wrap.
      final ext = s.cycles - 0x10000 + seq;
      if (ext < s.baseExt!) s.baseExt = ext;
    } else if (seq > s.maxSeq) {
      s.maxSeq = seq;
    } else {
      final ext = s.cycles + seq;
      if (ext < s.baseExt!) s.baseExt = ext;
    }

    // Interarrival jitter (RFC 3550 §A.8).
    final arrival = _nowMicros() * s.clockRate / 1e6;
    final transit = arrival - h.timestamp;
    final last = s.lastTransit;
    if (last != null) {
      final d = (transit - last).abs();
      s.jitter += (d - s.jitter) / 16;
    }
    s.lastTransit = transit;
  }

  /// Record an RTP packet that was actually sent.
  void onRtpSent(Uint8List rtp,
      {required String kind, required int clockRate, String? mid}) {
    final h = _header(rtp);
    if (h == null) return;
    _outbound.putIfAbsent(h.ssrc, () => _Outbound(kind, clockRate))
      ..mid ??= mid
      ..packets += 1
      ..bytes += rtp.length - h.size;
  }

  /// Record RTCP we sent (sender reports are remembered for RTT).
  void onRtcpSent(Uint8List rtcp) {
    for (final p in _parse(rtcp)) {
      if (p is SenderReport) {
        _sentSr[(p.ntpTime >> 16) & 0xffffffff] = _nowMicros();
        if (_sentSr.length > 64) _sentSr.remove(_sentSr.keys.first);
      }
    }
  }

  /// Record RTCP received from the remote: report blocks about our SSRCs.
  void onRtcpReceived(Uint8List rtcp) {
    for (final p in _parse(rtcp)) {
      final blocks = switch (p) {
        SenderReport(:final reports) => reports,
        ReceiverReport(:final reports) => reports,
        _ => const <ReceptionReport>[],
      };
      for (final b in blocks) {
        final r = _remote.putIfAbsent(b.ssrc, _RemoteInbound.new)
          ..fractionLost = b.fractionLost / 256
          ..packetsLost = b.totalLost.toSigned(24)
          ..jitter = b.jitter;
        final sentAt = _sentSr[b.lastSenderReport];
        if (b.lastSenderReport != 0 && sentAt != null) {
          r.roundTripTime =
              (_nowMicros() - sentAt) / 1e6 - b.delay / 65536;
        }
      }
    }
  }

  /// Current records.
  List<RTCStats> snapshot() => [
        for (final e in _inbound.entries)
          RTCStats(type: 'inbound-rtp', id: 'inbound-rtp-${e.key}', values: {
            'ssrc': e.key,
            'kind': e.value.kind,
            'mid': e.value.mid,
            'rid': e.value.rid,
            'packetsReceived': e.value.packets,
            'bytesReceived': e.value.bytes,
            'packetsLost':
                e.value.maxExt - e.value.baseExt! + 1 - e.value.packets,
            'jitter': e.value.jitter / e.value.clockRate,
          }),
        for (final e in _outbound.entries)
          RTCStats(type: 'outbound-rtp', id: 'outbound-rtp-${e.key}', values: {
            'ssrc': e.key,
            'kind': e.value.kind,
            'mid': e.value.mid,
            'packetsSent': e.value.packets,
            'bytesSent': e.value.bytes,
          }),
        for (final e in _remote.entries)
          RTCStats(
              type: 'remote-inbound-rtp',
              id: 'remote-inbound-rtp-${e.key}',
              values: {
                'ssrc': e.key,
                'fractionLost': e.value.fractionLost,
                'packetsLost': e.value.packetsLost,
                'jitter': _outbound[e.key] == null
                    ? null
                    : e.value.jitter / _outbound[e.key]!.clockRate,
                'roundTripTime': e.value.roundTripTime,
              }),
      ];

  static List<RtcpPacket> _parse(Uint8List b) {
    try {
      return parseRtcp(b);
    } on RtcpFormatException {
      return const [];
    }
  }

  static ({int ssrc, int seq, int timestamp, int size})? _header(
      Uint8List b) {
    if (b.length < 12 || (b[0] >> 6) != 2) return null;
    var size = 12 + 4 * (b[0] & 0x0f);
    if ((b[0] & 0x10) != 0) {
      if (size + 4 > b.length) return null;
      size += 4 + ((b[size + 2] << 8) | b[size + 3]) * 4;
    }
    if (size > b.length) return null;
    return (
      ssrc: ((b[8] << 24) | (b[9] << 16) | (b[10] << 8) | b[11]) & 0xffffffff,
      seq: (b[2] << 8) | b[3],
      timestamp:
          ((b[4] << 24) | (b[5] << 16) | (b[6] << 8) | b[7]) & 0xffffffff,
      size: size,
    );
  }
}
