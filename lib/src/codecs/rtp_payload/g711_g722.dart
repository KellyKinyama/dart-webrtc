// G.711 (PCMU/PCMA) and G.722 RTP payloads (RFC 3551 §4.5.14, §4.5.2):
// the payload is the codec's octets, one RTP tick per octet at 8 kHz.
//
// Ported from rtp-packet (https://github.com/colocohen/rtp-packet,
// src/g711.js and src/g722.js), Apache License 2.0; see NOTICE.

import 'dart:typed_data';

import '../../rtp/packet.dart';
import 'rtp_build.dart';

/// Static payload type of PCMU (G.711 µ-law), RFC 3551 §6.
const int pcmuPayloadType = 0;

/// Static payload type of PCMA (G.711 A-law), RFC 3551 §6.
const int pcmaPayloadType = 8;

/// Static payload type of G.722, RFC 3551 §6.
const int g722PayloadType = 9;

/// RTP clock rate of G.711 and G.722. For G.722 this is 8000 although it
/// samples at 16 kHz (an RFC 1890 error that RFC 3551 §4.5.2 keeps), so its
/// timestamp also advances by one per octet.
const int g711ClockRate = 8000;

/// Wraps a block of octet-per-tick audio (G.711 µ-law/A-law or G.722) in
/// RTP packets.
///
/// A block of [maxPayloadSize] bytes or fewer (20 ms is 160) is one packet.
/// A larger block is split on byte boundaries, each packet's timestamp
/// advanced by the octets before it. [marker] marks the start of a
/// talkspurt and goes on the first packet only.
List<Packet> packetizeOctetAudio({
  required Uint8List data,
  required int payloadType,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  bool marker = false,
  int maxPayloadSize = 1200,
}) {
  if (maxPayloadSize < 1) {
    throw ArgumentError.value(maxPayloadSize, 'maxPayloadSize');
  }
  if (data.length <= maxPayloadSize) {
    return [
      buildRtpPacket(
        payloadType: payloadType,
        ssrc: ssrc,
        timestamp: timestamp,
        sequenceNumber: sequenceNumber,
        marker: marker,
        payload: data,
      ),
    ];
  }
  final out = <Packet>[];
  var seq = sequenceNumber;
  for (var off = 0; off < data.length; off += maxPayloadSize) {
    final end =
        off + maxPayloadSize < data.length ? off + maxPayloadSize : data.length;
    out.add(buildRtpPacket(
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: (timestamp + off) & 0xffffffff,
      sequenceNumber: seq,
      marker: marker && off == 0,
      payload: Uint8List.sublistView(data, off, end),
    ));
    seq = (seq + 1) & 0xffff;
  }
  return out;
}

/// [packetizeOctetAudio] for G.711: [aLaw] selects PCMA (payload type 8)
/// over PCMU (0) unless [payloadType] is given.
List<Packet> packetizeG711({
  required Uint8List data,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  bool aLaw = false,
  int? payloadType,
  bool marker = false,
  int maxPayloadSize = 1200,
}) =>
    packetizeOctetAudio(
      data: data,
      payloadType: payloadType ?? (aLaw ? pcmaPayloadType : pcmuPayloadType),
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: sequenceNumber,
      marker: marker,
      maxPayloadSize: maxPayloadSize,
    );

/// [packetizeOctetAudio] for G.722 (payload type 9 unless given).
List<Packet> packetizeG722({
  required Uint8List data,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  int payloadType = g722PayloadType,
  bool marker = false,
  int maxPayloadSize = 1200,
}) =>
    packetizeOctetAudio(
      data: data,
      payloadType: payloadType,
      ssrc: ssrc,
      timestamp: timestamp,
      sequenceNumber: sequenceNumber,
      marker: marker,
      maxPayloadSize: maxPayloadSize,
    );
