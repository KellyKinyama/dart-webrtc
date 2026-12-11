// Shared helper: build an RTP [Packet] (no CSRCs / extensions) from parts.

import 'dart:typed_data';

import '../../rtp/packet.dart';

/// A minimal RTP packet with `rawData` / `headerSize` populated (the SRTP
/// path reads `rawData`).
Packet buildRtpPacket({
  required int payloadType,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  required bool marker,
  required Uint8List payload,
}) {
  final raw = Uint8List(12 + payload.length);
  raw[0] = 0x80; // V=2
  raw[1] = (marker ? 0x80 : 0x00) | (payloadType & 0x7f);
  ByteData.sublistView(raw)
    ..setUint16(2, sequenceNumber & 0xffff)
    ..setUint32(4, timestamp & 0xffffffff)
    ..setUint32(8, ssrc & 0xffffffff);
  raw.setRange(12, raw.length, payload);
  return Packet.unmarshal(raw);
}

/// Tracks sequence continuity while a frame is being reassembled.
class FrameAssembly {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  int? _lastSeq;
  bool _active = false;

  bool get active => _active;

  /// Start a new frame with packet [seq].
  void start(int seq) {
    _buf.clear();
    _active = true;
    _lastSeq = seq;
  }

  /// Continue with packet [seq]; returns false (and aborts) on a gap.
  bool next(int seq) {
    final last = _lastSeq;
    if (!_active || last == null || seq != (last + 1) & 0xffff) {
      abort();
      return false;
    }
    _lastSeq = seq;
    return true;
  }

  void add(List<int> bytes) => _buf.add(bytes);

  Uint8List finish() {
    _active = false;
    return _buf.takeBytes();
  }

  void abort() {
    _active = false;
    _buf.clear();
  }
}
