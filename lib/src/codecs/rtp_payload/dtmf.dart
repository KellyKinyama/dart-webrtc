// RFC 4733 telephone-event RTP payload (DTMF).
//
//    0                   1                   2                   3
//    0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
//   +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//   |     event     |E|R| volume    |          duration             |
//   +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//
// An event keeps the RTP timestamp of its start; the growing duration says
// how long it has lasted. The first packet has the marker bit, the last has
// E=1 and is sent three times. An event longer than the 16-bit duration
// field goes on in a new segment (§2.5.1.3).
//
// Ported from rtp-packet (https://github.com/colocohen/rtp-packet,
// src/dtmf.js), Apache License 2.0; see NOTICE.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

const String _tones = '0123456789*#ABCD';

/// One telephone-event payload (RFC 4733 §2.3).
class TelephoneEvent {
  const TelephoneEvent({
    required this.event,
    required this.end,
    required this.volume,
    required this.duration,
  });

  /// Event code: 0-9, `*` 10, `#` 11, A-D 12-15 for DTMF.
  final int event;

  /// The E bit: this is the event's last packet.
  final bool end;

  /// Power level in -dBm0, 0..63.
  final int volume;

  /// Duration in RTP clock ticks.
  final int duration;

  /// The DTMF tone character, or null for events other than 0-15.
  String? get tone => event < 16 ? _tones[event] : null;

  /// Event code of a DTMF tone character (`0`-`9`, `*`, `#`, `A`-`D`), or
  /// null for any other.
  static int? codeForTone(String tone) {
    final i = _tones.indexOf(tone.toUpperCase());
    return tone.length == 1 && i >= 0 ? i : null;
  }

  /// Parses a payload; null when it is shorter than 4 bytes.
  static TelephoneEvent? parse(Uint8List payload) {
    if (payload.length < 4) return null;
    return TelephoneEvent(
      event: payload[0],
      end: payload[1] & 0x80 != 0,
      volume: payload[1] & 0x3f,
      duration: (payload[2] << 8) | payload[3],
    );
  }

  Uint8List toBytes() => Uint8List.fromList([
        event & 0xff,
        (end ? 0x80 : 0) | (volume & 0x3f),
        (duration >> 8) & 0xff,
        duration & 0xff,
      ]);
}

/// Sends DTMF tones as RFC 4733 events.
///
/// DTMF shares the audio stream's SSRC and sequence numbers: pass
/// [nextSequenceNumber] to take them from the audio packetizer, or
/// [initialSequenceNumber] for a counter of its own. The caller paces the
/// packets (typically one [update] every 50 ms).
class DtmfPacketizer {
  DtmfPacketizer({
    required this.ssrc,
    required this.payloadType,
    this.clockRate = 8000,
    int Function()? nextSequenceNumber,
    int initialSequenceNumber = 0,
  })  : _nextSeq = nextSequenceNumber,
        _seq = initialSequenceNumber & 0xffff;

  final int ssrc;
  final int payloadType;

  /// Clock rate of the paired audio codec (`telephone-event/<rate>`).
  final int clockRate;

  final int Function()? _nextSeq;
  int _seq;
  int? _event;
  int _eventTs = 0;
  int _elapsed = 0;
  bool _first = false;

  /// Whether an event is in progress.
  bool get active => _event != null;

  int _takeSeq() {
    final f = _nextSeq;
    if (f != null) return f() & 0xffff;
    final s = _seq;
    _seq = (_seq + 1) & 0xffff;
    return s;
  }

  /// Starts an event for [tone] at RTP [timestamp] (from the audio clock).
  void startEvent(String tone, int timestamp) {
    final code = TelephoneEvent.codeForTone(tone);
    if (code == null) {
      throw ArgumentError.value(tone, 'tone', 'not a DTMF tone');
    }
    _event = code;
    _eventTs = timestamp & 0xffffffff;
    _elapsed = 0;
    _first = true;
  }

  int _ticks(Duration d) => (d.inMicroseconds * clockRate / 1e6).round();

  void _nextSegment() {
    while (_elapsed > 0xffff) {
      _eventTs = (_eventTs + 0xffff) & 0xffffffff;
      _elapsed -= 0xffff;
    }
  }

  Packet _packet(bool end, int volume) {
    final p = buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: _eventTs,
      sequenceNumber: _takeSeq(),
      marker: _first,
      payload: TelephoneEvent(
        event: _event!,
        end: end,
        volume: volume,
        duration: _elapsed < 0xffff ? _elapsed : 0xffff,
      ).toBytes(),
    );
    _first = false;
    return p;
  }

  /// One progress packet, [elapsed] after the previous one (or the start).
  Packet update(Duration elapsed, {int volume = 10}) {
    if (_event == null) throw StateError('no DTMF event in progress');
    if (elapsed.isNegative) throw ArgumentError.value(elapsed, 'elapsed');
    if (_elapsed >= 0xffff) _nextSegment();
    _elapsed += _ticks(elapsed);
    return _packet(false, volume);
  }

  /// Ends the event [elapsed] after the last packet: three identical E=1
  /// packets, preceded by a full-segment report when the end falls in a new
  /// segment.
  List<Packet> endEvent([Duration elapsed = Duration.zero, int volume = 10]) {
    if (_event == null) throw StateError('no DTMF event in progress');
    if (elapsed.isNegative) throw ArgumentError.value(elapsed, 'elapsed');
    if (_elapsed >= 0xffff) _nextSegment();
    _elapsed += _ticks(elapsed);
    final out = <Packet>[];
    if (_elapsed > 0xffff) {
      out.add(_packet(false, volume));
      _nextSegment();
    }
    for (var i = 0; i < 3; i++) {
      out.add(_packet(true, volume));
    }
    _event = null;
    return out;
  }
}

/// A received DTMF tone.
class DtmfTone {
  const DtmfTone(this.event, this.volume, this.duration, this.timestamp);

  final int event;
  final int volume;

  /// Whole duration in RTP ticks (segments of a long event added up).
  final int duration;

  /// RTP timestamp of the tone's start.
  final int timestamp;

  String get tone => _tones[event];

  @override
  String toString() => 'DtmfTone($tone, $duration ticks @ $timestamp)';
}

/// Reports each DTMF tone once, when its end arrives (the end packet's
/// retransmissions are ignored); long events' segments are joined.
class DtmfDepacketizer {
  int? _lastEndTs;
  int? _segTs;
  int _segEvent = -1;
  int _segDur = 0;
  int _carry = 0;

  /// Feed one telephone-event packet; returns the tone when it ends.
  DtmfTone? push(Packet packet) {
    final ev = TelephoneEvent.parse(packet.payload);
    if (ev == null || ev.event > 15) return null;
    final ts = packet.header.timestamp;
    final segTs = _segTs;
    if (ts != segTs) {
      final gap = segTs == null ? 0 : (ts - segTs) & 0xffffffff;
      if (segTs != null &&
          ev.event == _segEvent &&
          _segDur == 0xffff &&
          gap >= 0xffff &&
          gap < 0x20000) {
        _carry += gap;
      } else {
        _carry = 0;
      }
      _segTs = ts;
      _segEvent = ev.event;
    }
    _segDur = ev.duration;
    if (!ev.end || _lastEndTs == ts) return null;
    _lastEndTs = ts;
    return DtmfTone(
        ev.event, ev.volume, _carry + ev.duration, (ts - _carry) & 0xffffffff);
  }

  /// Forgets all state (e.g. on an SSRC change).
  void reset() {
    _lastEndTs = _segTs = null;
    _segEvent = -1;
    _segDur = 0;
    _carry = 0;
  }
}
