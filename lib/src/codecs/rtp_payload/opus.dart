// Opus RTP payload (RFC 7587): one Opus packet per RTP packet.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

/// Wrap one encoded Opus frame in an RTP packet (marker clear; the payload
/// is the frame itself, so depacketizing is `packet.payload`).
Packet packetizeOpusFrame({
  required Uint8List frame,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  int payloadType = 111,
}) =>
    buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: sequenceNumber,
      marker: false,
      payload: frame,
    );
