// W15 — per-SSRC RTP stats (RFC 3550 loss / jitter / RTT).

import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/rtcp.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/webrtc/rtp_stats.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

Uint8List _rtp({required int ssrc, required int seq, int ts = 0, int len = 10}) =>
    Uint8List.fromList([
      0x80, 96, (seq >> 8) & 0xff, seq & 0xff, //
      (ts >> 24) & 0xff, (ts >> 16) & 0xff, (ts >> 8) & 0xff, ts & 0xff,
      (ssrc >> 24) & 0xff, (ssrc >> 16) & 0xff, (ssrc >> 8) & 0xff, ssrc & 0xff,
      ...List.filled(len, 0),
    ]);

/// Collector with a manual clock (microseconds).
(RtpStatsCollector, void Function(int)) _collector() {
  var now = 0;
  return (RtpStatsCollector(nowMicros: () => now), (int us) => now = us);
}

Map<String, Object?> _values(RtpStatsCollector c, String id) =>
    c.snapshot().firstWhere((s) => s.id == id).values;

void main() {
  group('inbound', () {
    test('counts packets and payload bytes, and loss from sequence gaps',
        () {
      final (c, _) = _collector();
      for (final seq in [1, 2, 4, 5]) {
        c.onRtpReceived(_rtp(ssrc: 7, seq: seq, len: 10),
            kind: 'video', clockRate: 90000, mid: '0');
      }
      final v = _values(c, 'inbound-rtp-7');
      expect(v['packetsReceived'], 4);
      expect(v['bytesReceived'], 40);
      expect(v['packetsLost'], 1);
      expect(v['kind'], 'video');
      expect(v['mid'], '0');
    });

    test('sequence wrap-around is not loss', () {
      final (c, _) = _collector();
      for (final seq in [65534, 65535, 0, 1]) {
        c.onRtpReceived(_rtp(ssrc: 7, seq: seq),
            kind: 'audio', clockRate: 48000);
      }
      expect(_values(c, 'inbound-rtp-7')['packetsLost'], 0);
    });

    test('a late packet from before the wrap is not counted as a new cycle',
        () {
      final (c, _) = _collector();
      for (final seq in [65535, 0, 1, 65534, 2]) {
        c.onRtpReceived(_rtp(ssrc: 7, seq: seq),
            kind: 'audio', clockRate: 48000);
      }
      // 65534..2 is 5 packets, all received.
      expect(_values(c, 'inbound-rtp-7')['packetsLost'], 0);
    });

    test('jitter follows RFC 3550 §A.8', () {
      final (c, setNow) = _collector();
      // 90 kHz: 10 ms = 900 ticks. Packets every 10 ms of media time;
      // arrivals at 0, 10, 25 ms -> transit deltas 0, then 450 ticks.
      const times = [0, 10000, 25000];
      for (var i = 0; i < times.length; i++) {
        setNow(times[i]);
        c.onRtpReceived(_rtp(ssrc: 9, seq: i, ts: i * 900),
            kind: 'video', clockRate: 90000);
      }
      // J1 = 0 + (0 - 0)/16 = 0; J2 = 0 + (450 - 0)/16 = 28.125 ticks.
      final jitter = _values(c, 'inbound-rtp-9')['jitter'] as double;
      expect(jitter, closeTo(28.125 / 90000, 1e-9));
    });

    test('the simulcast RID is reported', () {
      final (c, _) = _collector();
      c.onRtpReceived(_rtp(ssrc: 3, seq: 1),
          kind: 'video', clockRate: 90000, rid: 'h');
      expect(_values(c, 'inbound-rtp-3')['rid'], 'h');
    });
  });

  group('outbound and remote-inbound', () {
    test('counts sent packets and payload bytes per SSRC', () {
      final (c, _) = _collector();
      c.onRtpSent(_rtp(ssrc: 5, seq: 1, len: 100),
          kind: 'video', clockRate: 90000);
      c.onRtpSent(_rtp(ssrc: 5, seq: 2, len: 50),
          kind: 'video', clockRate: 90000);
      final v = _values(c, 'outbound-rtp-5');
      expect(v['packetsSent'], 2);
      expect(v['bytesSent'], 150);
    });

    test('receiver reports feed remote-inbound loss and jitter', () {
      final (c, _) = _collector();
      c.onRtpSent(_rtp(ssrc: 5, seq: 1), kind: 'audio', clockRate: 48000);
      c.onRtcpReceived(ReceiverReport(ssrc: 99, reports: [
        ReceptionReport(
            ssrc: 5, fractionLost: 64, totalLost: 12, jitter: 480),
      ]).marshal());
      final v = _values(c, 'remote-inbound-rtp-5');
      expect(v['fractionLost'], 0.25);
      expect(v['packetsLost'], 12);
      expect(v['jitter'], closeTo(0.01, 1e-12));
    });

    test('round-trip time from LSR / DLSR of a sender report we sent', () {
      final (c, setNow) = _collector();
      c.onRtpSent(_rtp(ssrc: 5, seq: 1), kind: 'video', clockRate: 90000);
      const ntp = 0x1122334455667788;
      setNow(1000000); // 1 s
      c.onRtcpSent(SenderReport(ssrc: 5, ntpTime: ntp).marshal());
      setNow(1100000); // reply 100 ms later, remote held it for 20 ms
      c.onRtcpReceived(ReceiverReport(ssrc: 99, reports: [
        ReceptionReport(
          ssrc: 5,
          lastSenderReport: (ntp >> 16) & 0xffffffff,
          delay: (0.020 * 65536).round(),
        ),
      ]).marshal());
      expect(_values(c, 'remote-inbound-rtp-5')['roundTripTime'] as double,
          closeTo(0.080, 0.0001));
    });

    test('an unknown LSR yields no round-trip time', () {
      final (c, _) = _collector();
      c.onRtpSent(_rtp(ssrc: 5, seq: 1), kind: 'video', clockRate: 90000);
      c.onRtcpReceived(ReceiverReport(ssrc: 99, reports: [
        ReceptionReport(ssrc: 5, lastSenderReport: 1234, delay: 10),
      ]).marshal());
      expect(_values(c, 'remote-inbound-rtp-5')['roundTripTime'], isNull);
    });

    test('LSR 0 means "no SR received" even if we sent one with those bits',
        () {
      final (c, setNow) = _collector();
      c.onRtpSent(_rtp(ssrc: 5, seq: 1), kind: 'video', clockRate: 90000);
      setNow(1000);
      c.onRtcpSent(SenderReport(ssrc: 5, ntpTime: 0).marshal());
      setNow(5000);
      c.onRtcpReceived(ReceiverReport(ssrc: 99, reports: [
        ReceptionReport(ssrc: 5, lastSenderReport: 0),
      ]).marshal());
      expect(_values(c, 'remote-inbound-rtp-5')['roundTripTime'], isNull);
    });

    test('malformed RTCP is ignored', () {
      final (c, _) = _collector();
      c.onRtcpReceived(Uint8List.fromList([1, 2, 3]));
      c.onRtcpSent(Uint8List.fromList([1, 2, 3]));
      expect(c.snapshot(), isEmpty);
    });
  });

  test('RTCPeerConnection.getStats includes per-SSRC records', () async {
    const offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
        'a=group:BUNDLE 0\r\n'
        'm=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\n'
        'a=ice-ufrag:rmte\r\na=ice-pwd:0123456789abcdef012345\r\n'
        'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n'
        'a=setup:actpass\r\na=mid:0\r\na=sendrecv\r\na=rtcp-mux\r\n'
        'a=ssrc:4242 cname:x\r\na=rtpmap:96 VP8/90000\r\n';
    final pc =
        RTCPeerConnection(RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
    addTearDown(pc.close);
    final transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, offer));
    await pc.setLocalDescription(await pc.createAnswer());
    final peer = RtcPeerTransport(
      remoteAddress: InternetAddress.loopbackIPv4,
      remotePort: 9,
      dtlsSession: DtlsSession(serverCert: pc.certificate, sendRaw: (_) {}),
    );
    transport.onRtp!(peer, _rtp(ssrc: 4242, seq: 1));
    transport.onRtp!(peer, _rtp(ssrc: 4242, seq: 3));
    final sender = pc.getTransceivers().single.sender;
    transport.onRtcp!(peer, ReceiverReport(ssrc: 4242, reports: [
      ReceptionReport(ssrc: sender.ssrc, totalLost: 2),
    ]).marshal());

    final report = await pc.getStats();
    final inbound = report['inbound-rtp-4242']!.values;
    expect(inbound['packetsReceived'], 2);
    expect(inbound['packetsLost'], 1);
    expect(inbound['mid'], '0');
    expect(report['remote-inbound-rtp-${sender.ssrc}']!.values['packetsLost'],
        2);
  });
}
