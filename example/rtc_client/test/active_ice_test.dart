import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart';
import 'package:test/test.dart';

/// Two pure-Dart RTCPeerConnections: one passive (the library's default,
/// like a Dart SFU / WHIP server), one active via [TurnIceAgent]. Before
/// the active role existed neither side initiated ICE or DTLS, so they
/// never connected.
void main() {
  late InternetAddress host;

  setUpAll(() async {
    // The agent pairs non-loopback host candidates; use the first address
    // that can actually be bound (skips disconnected adapters).
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final a in [for (final i in ifs) ...i.addresses]) {
      try {
        (await RawDatagramSocket.bind(a, 0)).close();
        host = a;
        return;
      } on SocketException {
        continue;
      }
    }
    fail('no bindable non-loopback IPv4 address');
  });

  RTCPeerConnection newPc() =>
      RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));

  Future<void> connected(RTCPeerConnection pc) {
    if (pc.connectionState == RTCPeerConnectionState.connected) {
      return Future.value();
    }
    final c = Completer<void>();
    pc.onConnectionStateChange = (s) {
      if (s == RTCPeerConnectionState.connected && !c.isCompleted) {
        c.complete();
      } else if (s == RTCPeerConnectionState.failed && !c.isCompleted) {
        c.completeError(StateError('connection failed'));
      }
    };
    return c.future.timeout(const Duration(seconds: 15));
  }

  Uint8List rtpPacket(int pt, int seq, List<int> payload) {
    final b = Uint8List(12 + payload.length);
    b[0] = 0x80;
    b[1] = pt & 0x7f;
    b[2] = seq >> 8;
    b[3] = seq & 0xff;
    b.setRange(12, b.length, payload);
    return b;
  }

  /// Sends from [from] until [to] receives a packet carrying [marker].
  Future<void> expectMedia(
      RTCRtpTransceiver from, RTCRtpTransceiver to, int marker) async {
    final got = Completer<void>();
    final sub = to.receiver.onRtp.listen((p) {
      if (p.isNotEmpty && p.last == marker && !got.isCompleted) {
        got.complete();
      }
    });
    final pt = from.codecs.first.payloadType;
    var seq = 1;
    final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      from.sender.send(rtpPacket(pt, seq++, [1, 2, 3, marker]));
    });
    try {
      await got.future.timeout(const Duration(seconds: 5));
    } finally {
      timer.cancel();
      await sub.cancel();
    }
  }

  test('active offerer connects to a passive answerer', () async {
    final active = newPc();
    final passive = newPc();
    addTearDown(active.close);
    addTearDown(passive.close);

    final aTx = active.addTransceiver(trackOrKind: MediaKind.audio);
    await active.bindWithIceAgent(TurnIceAgent(), announceAddresses: [host]);
    await passive.bind(host, 0);

    final offer = await active.createOffer();
    await active.setLocalDescription(offer);
    await passive.setRemoteDescription(offer);
    final answer = await passive.createAnswer();
    await passive.setLocalDescription(answer);
    expect(answer.sdp, contains('a=setup:passive'));

    final bothUp = Future.wait([connected(active), connected(passive)]);
    await active.setRemoteDescription(answer);
    await bothUp;

    final pTx = passive.getTransceivers().single;
    await expectMedia(aTx, pTx, 0xA1);
    await expectMedia(pTx, aTx, 0xB2);
  });

  test('passive offerer connects to an active answerer', () async {
    final passive = newPc();
    final active = newPc();
    addTearDown(active.close);
    addTearDown(passive.close);

    final pTx = passive.addTransceiver(trackOrKind: MediaKind.audio);
    await passive.bind(host, 0);
    await active.bindWithIceAgent(TurnIceAgent(), announceAddresses: [host]);

    final offer = await passive.createOffer();
    await passive.setLocalDescription(offer);
    await active.setRemoteDescription(offer);
    final answer = await active.createAnswer();
    expect(answer.sdp, contains('a=setup:active'));

    final bothUp = Future.wait([connected(active), connected(passive)]);
    await active.setLocalDescription(answer);
    await passive.setRemoteDescription(answer);
    await bothUp;

    final aTx = active.getTransceivers().single;
    await expectMedia(pTx, aTx, 0xC3);
    await expectMedia(aTx, pTx, 0xD4);
  });
}
