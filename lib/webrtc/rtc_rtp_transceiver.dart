// Browser-shaped transceiver / sender / receiver wrappers.
//
// https://www.w3.org/TR/webrtc/#rtcrtptransceiver-interface

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart' show SdpCodec;
import 'package:pure_dart_webrtc/src/rtcp/packets.dart'
    show RtcpPacket, marshalRtcp;

import 'media_stream.dart';

/// Transceiver direction (`a=sendrecv` etc.). Mirrors the browser enum.
enum RTCRtpTransceiverDirection {
  sendrecv,
  sendonly,
  recvonly,
  inactive,
  stopped,
}

/// Pluggable callback used by the parent [RTCPeerConnection] to push
/// outbound RTP packets through the bound [RtcUdpTransport].
typedef SendRtpFn = Future<bool> Function(Uint8List rtpBytes);

/// Callback used by [RTCPeerConnection] to send an RTCP compound packet.
typedef SendRtcpFn = Future<bool> Function(Uint8List rtcpBytes);

Future<bool> _sendRtcp(SendRtcpFn? hook, List<RtcpPacket> packets) async {
  if (hook == null || packets.isEmpty) return false;
  return hook(marshalRtcp(packets));
}

/// Outbound side of an [RTCRtpTransceiver].
class RTCRtpSender {
  MediaStreamTrack? track;

  /// SSRC advertised for this sender (`a=ssrc`) and stamped on every
  /// packet passed to [send].
  final int ssrc;

  /// `msid` stream ids (from `addTrack(track, stream)` /
  /// `addTransceiver(streams:)`). Empty means the connection-wide id.
  final List<String> streamIds;

  /// Hook installed by [RTCPeerConnection.bind]. When null, [send] returns
  /// false (no transport).
  SendRtpFn? sendHook;

  /// RTCP hook installed by [RTCPeerConnection] once DTLS completes.
  SendRtcpFn? rtcpHook;

  final StreamController<Uint8List> _rtcpController =
      StreamController<Uint8List>.broadcast();

  RTCRtpSender({this.track, int? ssrc, this.streamIds = const []})
      : ssrc = ssrc ?? _randomSsrc();

  static final Random _random = Random.secure();
  static int _randomSsrc() {
    int v;
    do {
      v = _random.nextInt(1 << 32);
    } while (v == 0);
    return v;
  }

  /// Send sender-side RTCP (SR, SDES, BYE) as one compound packet.
  /// Returns false if the connection isn't keyed yet or [packets] is empty.
  Future<bool> sendRtcp(List<RtcpPacket> packets) =>
      _sendRtcp(rtcpHook, packets);

  /// Send an already-encoded RTCP compound packet.
  Future<bool> sendRtcpBytes(Uint8List rtcp) async {
    final fn = rtcpHook;
    return fn == null ? false : fn(rtcp);
  }

  /// Inbound RTCP feedback about this sender's stream (receiver reports,
  /// NACK, PLI, FIR, REMB, TWCC), routed by SSRC. The SSRC is learnt from
  /// the first packet passed to [send].
  Stream<Uint8List> get onRtcp => _rtcpController.stream;

  /// Used by [RTCPeerConnection] to deliver routed RTCP feedback.
  void deliverRtcp(Uint8List bytes) {
    if (!_rtcpController.isClosed) _rtcpController.add(bytes);
  }

  void dispose() {
    _rtcpController.close();
  }

  Future<void> replaceTrack(MediaStreamTrack? newTrack) async {
    track = newTrack;
  }

  /// Encrypt and send a raw RTP packet through the bound transport.
  /// The packet's SSRC is replaced by [ssrc] (on a copy, so a buffer can be
  /// fanned out to several senders). Returns false if the connection isn't
  /// yet keyed.
  Future<bool> send(Uint8List rtpBytes) async {
    final fn = sendHook;
    if (fn == null) return false;
    var out = rtpBytes;
    if (out.length >= 12 &&
        ((out[8] << 24) | (out[9] << 16) | (out[10] << 8) | out[11]) != ssrc) {
      out = Uint8List.fromList(out)
        ..[8] = (ssrc >> 24) & 0xff
        ..[9] = (ssrc >> 16) & 0xff
        ..[10] = (ssrc >> 8) & 0xff
        ..[11] = ssrc & 0xff;
    }
    return fn(out);
  }
}

/// Inbound side of an [RTCRtpTransceiver]. Populated when the remote
/// description introduces the track.
class RTCRtpReceiver {
  MediaStreamTrack? track;

  /// RTCP hook installed by [RTCPeerConnection] once DTLS completes.
  SendRtcpFn? rtcpHook;

  final StreamController<Uint8List> _rtpController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Uint8List> _rtcpController =
      StreamController<Uint8List>.broadcast();

  RTCRtpReceiver({this.track});

  /// Send receiver-side RTCP toward the remote sender (RR, NACK, PLI, FIR,
  /// REMB, TWCC) as one compound packet. Returns false if the connection
  /// isn't keyed yet or [packets] is empty.
  Future<bool> sendRtcp(List<RtcpPacket> packets) =>
      _sendRtcp(rtcpHook, packets);

  /// Send an already-encoded RTCP compound packet.
  Future<bool> sendRtcpBytes(Uint8List rtcp) async {
    final fn = rtcpHook;
    return fn == null ? false : fn(rtcp);
  }

  /// Inbound decrypted RTP packets routed to this receiver.
  Stream<Uint8List> get onRtp => _rtpController.stream;

  /// Simulcast RIDs the remote sends on this receiver (empty when not
  /// simulcast). Set by `RTCPeerConnection`.
  List<String> rids = const [];

  final Map<String, StreamController<Uint8List>> _ridControllers = {};

  /// RTP of one simulcast layer (including its RTX). Every packet is also
  /// delivered on [onRtp].
  Stream<Uint8List> onRtpForRid(String rid) => (_ridControllers[rid] ??=
          StreamController<Uint8List>.broadcast())
      .stream;

  /// Used by [RTCPeerConnection] to deliver one simulcast layer's RTP.
  void deliverRtpForRid(String rid, Uint8List bytes) {
    final c = _ridControllers[rid];
    if (c != null && !c.isClosed) c.add(bytes);
  }

  /// Inbound decrypted RTCP packets routed to this receiver.
  Stream<Uint8List> get onRtcp => _rtcpController.stream;

  /// Used by [RTCPeerConnection] to deliver decrypted RTP.
  void deliverRtp(Uint8List bytes) {
    if (!_rtpController.isClosed) _rtpController.add(bytes);
  }

  /// Used by [RTCPeerConnection] to deliver decrypted RTCP.
  void deliverRtcp(Uint8List bytes) {
    if (!_rtcpController.isClosed) _rtcpController.add(bytes);
  }

  void dispose() {
    _rtpController.close();
    _rtcpController.close();
    for (final c in _ridControllers.values) {
      c.close();
    }
  }
}

/// Bidirectional pairing of a sender and a receiver, scoped to one
/// `m=` section / mid.
class RTCRtpTransceiver {
  /// `mid` assigned by the local offer; null until [setLocalDescription] runs.
  String? mid;

  final MediaKind kind;
  final RTCRtpSender sender;
  final RTCRtpReceiver receiver;
  RTCRtpTransceiverDirection direction;
  RTCRtpTransceiverDirection? currentDirection;

  /// Codecs this side prefers to negotiate, in priority order: the
  /// [setCodecPreferences] list if set, otherwise the construction list.
  List<SdpCodec> get codecs => _preferences ?? _defaultCodecs;

  /// RTP header extensions agreed for this section (URI → id). Set by
  /// `RTCPeerConnection` when an answer is applied; empty before that.
  Map<String, int> negotiatedExtensions = const {};

  final List<SdpCodec> _defaultCodecs;
  List<SdpCodec>? _preferences;

  bool _stopped = false;

  RTCRtpTransceiver({
    required this.kind,
    required List<SdpCodec> codecs,
    this.direction = RTCRtpTransceiverDirection.sendrecv,
    MediaStreamTrack? sendTrack,
    List<String> streamIds = const [],
  })  : _defaultCodecs = codecs,
        sender = RTCRtpSender(track: sendTrack, streamIds: streamIds),
        receiver = RTCRtpReceiver();

  /// Whether [setCodecPreferences] is in effect.
  bool get hasCodecPreferences => _preferences != null;

  /// Restrict and order the codecs negotiated for this transceiver, used by
  /// both offers and answers from the next negotiation on (like the
  /// browser, this does not fire negotiation-needed). An empty list
  /// restores the defaults.
  void setCodecPreferences(List<SdpCodec> codecs) {
    _preferences = codecs.isEmpty ? null : List.unmodifiable(codecs);
  }

  bool get stopped => _stopped;

  void stop() {
    _stopped = true;
    direction = RTCRtpTransceiverDirection.stopped;
    receiver.dispose();
    sender.dispose();
  }
}
