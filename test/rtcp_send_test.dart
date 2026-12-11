// W6 — RTCP send API on RTCRtpSender / RTCRtpReceiver.

import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/rtcp.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0\r\n'
    'm=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:xyz1\r\na=ice-pwd:0123456789abcdef012345\r\n'
    'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n'
    'a=setup:actpass\r\na=mid:0\r\na=sendonly\r\na=rtcp-mux\r\n'
    'a=rtpmap:96 VP8/90000\r\n';

void main() {
  group('hooks', () {
    test('receiver.sendRtcp marshals packets into one compound datagram',
        () async {
      final r = RTCRtpReceiver();
      Uint8List? sent;
      r.rtcpHook = (b) async {
        sent = b;
        return true;
      };
      final pli = PictureLossIndication(senderSsrc: 1, mediaSsrc: 2);
      final nack = TransportLayerNack(
          senderSsrc: 1, mediaSsrc: 2, pairs: [NackPair(5, 1)]);
      expect(await r.sendRtcp([pli, nack]), isTrue);
      expect(sent, marshalRtcp([pli, nack]));
    });

    test('sender.sendRtcp marshals packets into one compound datagram',
        () async {
      final s = RTCRtpSender();
      Uint8List? sent;
      s.rtcpHook = (b) async {
        sent = b;
        return true;
      };
      final sr = SenderReport(ssrc: 9, ntpTime: 1, rtpTime: 2);
      final sdes = SourceDescription.cname(9, 'c');
      expect(await s.sendRtcp([sr, sdes]), isTrue);
      expect(parseRtcp(sent!).map((p) => p.runtimeType),
          [SenderReport, SourceDescription]);
    });

    test('raw bytes are passed through unchanged', () async {
      final r = RTCRtpReceiver();
      Uint8List? sent;
      r.rtcpHook = (b) async {
        sent = b;
        return true;
      };
      final raw = Uint8List.fromList([0x80, 0xcc, 0, 1, 0, 0, 0, 1]);
      expect(await r.sendRtcpBytes(raw), isTrue);
      expect(sent, same(raw));
    });

    test('without a connection nothing is sent', () async {
      expect(
          await RTCRtpReceiver()
              .sendRtcp([PictureLossIndication(senderSsrc: 1, mediaSsrc: 2)]),
          isFalse);
      expect(await RTCRtpSender().sendRtcpBytes(Uint8List(8)), isFalse);
    });

    test('an empty packet list is not sent', () async {
      final r = RTCRtpReceiver();
      var calls = 0;
      r.rtcpHook = (b) async {
        calls++;
        return true;
      };
      expect(await r.sendRtcp(const []), isFalse);
      expect(calls, 0);
    });
  });

  group('RTCPeerConnection wiring', () {
    test('hooks are installed when DTLS completes, for every transceiver',
        () async {
      final pc = RTCPeerConnection(
          RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
      addTearDown(pc.close);
      final transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      await pc.setLocalDescription(await pc.createAnswer());
      final t = pc.getTransceivers().single;
      expect(t.receiver.rtcpHook, isNull);
      expect(t.sender.rtcpHook, isNull);

      final peer = RtcPeerTransport(
        remoteAddress: InternetAddress.loopbackIPv4,
        remotePort: 9,
        dtlsSession: DtlsSession(serverCert: pc.certificate, sendRaw: (_) {}),
      );
      transport.onSecure!(peer);
      expect(t.receiver.rtcpHook, isNotNull);
      expect(t.sender.rtcpHook, isNotNull);
      // The fake peer has no SRTP context, so the transport refuses to send.
      expect(
          await t.receiver
              .sendRtcp([PictureLossIndication(senderSsrc: 1, mediaSsrc: 2)]),
          isFalse);
    });
  });
}
