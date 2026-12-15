// RTP send / receive helpers for VP8 video and Opus audio over a pure-Dart
// RTCPeerConnection.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_usermedia/dart_usermedia.dart' as um;
import 'package:media_codecs/media_codecs.dart' as mc;
import 'package:pure_dart_webrtc/rtp_codecs.dart' show packetizeVp8Frame;
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';

import 'capture.dart';

/// Packetizes and sends one media stream through an [RTCRtpSender].
///
/// Packets are sent strictly in sequence order: the SRTP sender treats a
/// lower sequence number as a 16-bit wrap and bumps its rollover counter,
/// after which the receiver rejects every packet — so frames must never be
/// sent concurrently.
class RtpSendStream {
  RtpSendStream(this.sender, {required this.payloadType})
      : _seq = Random.secure().nextInt(0x10000),
        _tsBase = Random.secure().nextInt(0x80000000);

  final RTCRtpSender sender;
  final int payloadType;
  int _seq;
  final int _tsBase;
  Future<void> _chain = Future<void>.value();

  /// Packets sent (for stats / UI).
  int packetsSent = 0;

  /// Sends one VP8 frame (split into ≤1200-byte packets).
  void sendVp8(EncodedVideoFrame f) {
    final pkts = packetizeVp8Frame(
      frame: f.data,
      ssrc: sender.ssrc,
      timestamp: (_tsBase + f.timestamp90k) & 0xffffffff,
      startSeq: _seq,
      payloadType: payloadType,
    );
    _seq = (_seq + pkts.length) & 0xffff;
    _enqueue([for (final p in pkts) p.rawData]);
  }

  /// Sends one Opus packet.
  void sendOpus(EncodedAudioPacket p) {
    final b = Uint8List(12 + p.data.length);
    final ts = (_tsBase + p.timestamp48k) & 0xffffffff;
    b[0] = 0x80;
    b[1] = payloadType & 0x7f;
    b[2] = _seq >> 8;
    b[3] = _seq & 0xff;
    b[4] = ts >> 24;
    b[5] = (ts >> 16) & 0xff;
    b[6] = (ts >> 8) & 0xff;
    b[7] = ts & 0xff;
    b.setRange(12, b.length, p.data); // SSRC is stamped by the sender
    _seq = (_seq + 1) & 0xffff;
    _enqueue([b]);
  }

  void _enqueue(List<Uint8List> packets) {
    _chain = _chain.then((_) async {
      for (final p in packets) {
        try {
          if (await sender.send(p)) packetsSent++;
        } catch (_) {
          // Not keyed yet / closed: drop; the next keyframe recovers.
        }
      }
    });
  }
}

/// Parsed RTP header fields.
class RtpInfo {
  RtpInfo(this.payloadType, this.sequence, this.timestamp, this.marker,
      this.payloadOffset);
  final int payloadType;
  final int sequence;
  final int timestamp;
  final bool marker;
  final int payloadOffset;

  /// Null for anything shorter than a valid header.
  static RtpInfo? parse(Uint8List rtp) {
    if (rtp.length < 12 || (rtp[0] >> 6) != 2) return null;
    final cc = rtp[0] & 0x0f;
    var off = 12 + cc * 4;
    if ((rtp[0] & 0x10) != 0) {
      if (off + 4 > rtp.length) return null;
      off += 4 + ((rtp[off + 2] << 8) | rtp[off + 3]) * 4;
    }
    var end = rtp.length;
    if ((rtp[0] & 0x20) != 0 && end > off) end -= rtp[end - 1]; // padding
    if (off > end) return null;
    return RtpInfo(
      rtp[1] & 0x7f,
      (rtp[2] << 8) | rtp[3],
      (rtp[4] << 24) | (rtp[5] << 16) | (rtp[6] << 8) | rtp[7],
      (rtp[1] & 0x80) != 0,
      off,
    );
  }
}

/// Reassembles VP8 frames from RTP (RFC 7741). Frames with a missing packet
/// are dropped, and so is everything after them until the next keyframe
/// (a decoder fed a broken reference only produces garbage).
class Vp8FrameAssembler {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  int? _ts;
  int? _nextSeq;
  bool _broken = false;
  bool _needKeyframe = true;

  /// Whether the assembler is waiting for a keyframe (ask the sender for
  /// one, e.g. with an RTCP PLI).
  bool get needsKeyframe => _needKeyframe;

  /// Feeds one RTP packet; returns a complete frame on its last packet.
  Uint8List? add(Uint8List rtp) {
    final h = RtpInfo.parse(rtp);
    if (h == null || h.payloadOffset >= rtp.length) return null;
    if (_nextSeq != null && h.sequence != _nextSeq) _broken = true;
    _nextSeq = (h.sequence + 1) & 0xffff;

    // Strip the VP8 payload descriptor.
    var off = h.payloadOffset;
    final desc = rtp[off++];
    final start = (desc & 0x10) != 0 && (desc & 0x07) == 0;
    if ((desc & 0x80) != 0) {
      if (off >= rtp.length) return null;
      final x = rtp[off++];
      if ((x & 0x80) != 0) off += (off < rtp.length && (rtp[off] & 0x80) != 0) ? 2 : 1;
      if ((x & 0x40) != 0) off++;
      if ((x & 0x30) != 0) off++;
    }
    if (off > rtp.length) return null;

    if (start || _ts != h.timestamp) {
      _buf.clear();
      _broken = !start;
      _ts = h.timestamp;
    }
    _buf.add(Uint8List.sublistView(rtp, off));
    if (!h.marker) return null;

    final frame = _buf.toBytes();
    _buf.clear();
    _ts = null;
    if (_broken || frame.isEmpty) {
      _needKeyframe = true;
      return null;
    }
    final key = (frame[0] & 0x01) == 0;
    if (_needKeyframe && !key) return null;
    _needKeyframe = false;
    return frame;
  }
}

/// Decodes inbound Opus RTP and plays it on the default output device.
///
/// Packets are played as they arrive (no reordering); a short gap is
/// concealed with Opus PLC. The device buffer is capped so latency can't
/// build up: when it holds more than [maxLatency], new audio is dropped.
class OpusPlayback {
  OpusPlayback({this.maxLatency = const Duration(milliseconds: 160)});

  final Duration maxLatency;
  final mc.OpusDecoder _decoder = mc.OpusDecoder(sampleRate: 48000);
  um.AudioPlayer? _player;
  int? _nextSeq;
  bool _closed = false;

  /// Feeds one RTP packet.
  void add(Uint8List rtp) {
    if (_closed) return;
    final h = RtpInfo.parse(rtp);
    if (h == null) return;
    final player = _player ??= um.AudioPlayer(sampleRate: 48000);
    final maxFrames = maxLatency.inMicroseconds * 48 ~/ 1000;

    final expected = _nextSeq;
    _nextSeq = (h.sequence + 1) & 0xffff;
    if (expected != null) {
      final gap = (h.sequence - expected) & 0xffff;
      if (gap > 0x8000) return; // late / duplicate
      for (var i = 0; i < gap && i < 3; i++) {
        if (player.bufferedFrames < maxFrames) {
          player.write(_decoder.decodeLost(960));
        }
      }
    }
    final Int16List pcm;
    try {
      pcm = _decoder.decode(Uint8List.sublistView(rtp, h.payloadOffset));
    } catch (_) {
      return; // corrupt packet
    }
    if (player.bufferedFrames < maxFrames) player.write(pcm);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _player?.close();
  }
}
