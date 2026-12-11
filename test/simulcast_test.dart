// W8 — simulcast receive (RID).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/webrtc/rtp_demux.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _fp =
    'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';

// Chrome-style simulcast publish offer: VP8 + RTX, three RIDs, l paused.
const _offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0\r\n'
    'm=video 9 UDP/TLS/RTP/SAVPF 96 97\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:rmte\r\na=ice-pwd:0123456789abcdef012345\r\n'
    'a=fingerprint:sha-256 $_fp\r\n'
    'a=setup:actpass\r\na=mid:0\r\na=sendonly\r\na=rtcp-mux\r\n'
    'a=msid:pub-stream cam\r\n'
    'a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid\r\n'
    'a=extmap:10 urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id\r\n'
    'a=extmap:11 urn:ietf:params:rtp-hdrext:sdes:repaired-rtp-stream-id\r\n'
    'a=rtpmap:96 VP8/90000\r\n'
    'a=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\n'
    'a=rid:h send\r\na=rid:m send\r\na=rid:l send\r\n'
    'a=simulcast:send h;m;~l\r\n';

Uint8List _rtp({
  required int ssrc,
  int pt = 96,
  String? rid,
  String? repairedRid,
}) {
  final ext = <int>[];
  void add(int id, String v) {
    final b = utf8.encode(v);
    ext.addAll([(id << 4) | (b.length - 1), ...b]);
  }

  add(1, '0'); // mid
  if (rid != null) add(10, rid);
  if (repairedRid != null) add(11, repairedRid);
  while (ext.length % 4 != 0) {
    ext.add(0);
  }
  return Uint8List.fromList([
    0x90, pt, 0, 1, 0, 0, 0, 0, //
    (ssrc >> 24) & 0xff, (ssrc >> 16) & 0xff, (ssrc >> 8) & 0xff, ssrc & 0xff,
    0xBE, 0xDE, 0, ext.length ~/ 4, ...ext,
    1, 2, 3, 4,
  ]);
}

Uint8List _rtpNoExt(int ssrc) => Uint8List.fromList([
      0x80, 96, 0, 2, 0, 0, 0, 0, //
      (ssrc >> 24) & 0xff, (ssrc >> 16) & 0xff, (ssrc >> 8) & 0xff, ssrc & 0xff,
      9, 9,
    ]);

RTCPeerConnection _pc({bool simulcast = true}) {
  final pc = RTCPeerConnection(RTCConfiguration(
    defaultVideoCodecs: [Vp8Codec()],
    acceptSimulcast: simulcast,
  ));
  addTearDown(pc.close);
  return pc;
}

Map<String, dynamic> _answerSection(String sdp) => parseSdp(sdp).mediaList[0];

void main() {
  group('SDP', () {
    test('simulcast is not accepted by default', () async {
      final pc = _pc(simulcast: false);
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      final m = _answerSection((await pc.createAnswer()).sdp);
      expect(m['rids'], isNull);
      expect(m['simulcast'], isNull);
    });

    test('when accepted, the answer mirrors RIDs as recv', () async {
      final pc = _pc();
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      final m = _answerSection((await pc.createAnswer()).sdp);
      final rids = (m['rids'] as List).cast<Map>();
      expect(rids.map((r) => r['id']), ['h', 'm', 'l']);
      expect(rids.map((r) => r['direction']), everyElement('recv'));
      expect((m['simulcast'] as Map)['dir1'], 'recv');
      expect((m['simulcast'] as Map)['list1'], 'h;m;~l');
    });

    test('accepting simulcast also accepts the RID extensions', () async {
      final pc = _pc();
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      final m = _answerSection((await pc.createAnswer()).sdp);
      final uris = (m['ext'] as List).cast<Map>().map((e) => e['uri']);
      expect(uris, containsAll([
        SdpRtpExtension.ridUri,
        SdpRtpExtension.repairedRidUri,
      ]));
    });
  });

  group('tracks', () {
    test('onTrack fires once per RID', () async {
      final pc = _pc();
      final events = <RTCTrackEvent>[];
      pc.onTrack = events.add;
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      expect(events.map((e) => e.rid), ['h', 'm', 'l']);
      expect(events.map((e) => e.receiver).toSet(), hasLength(1));
      expect(events.first.receiver.rids, ['h', 'm', 'l']);
    });

    test('without simulcast there is one track and no RID', () async {
      final pc = _pc(simulcast: false);
      final events = <RTCTrackEvent>[];
      pc.onTrack = events.add;
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      expect(events.map((e) => e.rid), [null]);
    });
  });

  group('packets', () {
    late RTCPeerConnection pc;
    late RtcUdpTransport transport;
    late RtcPeerTransport peer;
    late RTCRtpReceiver receiver;

    setUp(() async {
      pc = _pc();
      transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
      peer = RtcPeerTransport(
        remoteAddress: InternetAddress.loopbackIPv4,
        remotePort: 9,
        dtlsSession: DtlsSession(serverCert: pc.certificate, sendRaw: (_) {}),
      );
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      await pc.setLocalDescription(await pc.createAnswer());
      receiver = pc.getTransceivers().single.receiver;
    });

    Future<Map<String, List<int>>> collect(void Function() act) async {
      final got = <String, List<int>>{'h': [], 'm': [], 'l': [], 'all': []};
      int ssrcOf(Uint8List p) =>
          (p[8] << 24) | (p[9] << 16) | (p[10] << 8) | p[11];
      final subs = [
        for (final rid in ['h', 'm', 'l'])
          receiver.onRtpForRid(rid).listen((p) => got[rid]!.add(ssrcOf(p))),
        receiver.onRtp.listen((p) => got['all']!.add(ssrcOf(p))),
      ];
      act();
      await Future<void>.delayed(Duration.zero);
      for (final s in subs) {
        await s.cancel();
      }
      return got;
    }

    test('each layer reaches its RID stream; all reach onRtp', () async {
      final got = await collect(() {
        transport.onRtp!(peer, _rtp(ssrc: 0xA, rid: 'h'));
        transport.onRtp!(peer, _rtp(ssrc: 0xB, rid: 'm'));
        transport.onRtp!(peer, _rtp(ssrc: 0xC, rid: 'l'));
      });
      expect(got['h'], [0xA]);
      expect(got['m'], [0xB]);
      expect(got['l'], [0xC]);
      expect(got['all'], [0xA, 0xB, 0xC]);
    });

    test('the SSRC-to-RID binding survives packets without extensions',
        () async {
      final got = await collect(() {
        transport.onRtp!(peer, _rtp(ssrc: 0xA, rid: 'h'));
        transport.onRtp!(peer, _rtpNoExt(0xA));
      });
      expect(got['h'], [0xA, 0xA]);
    });

    test('RTX packets go to the RID they repair', () async {
      final got = await collect(() {
        transport.onRtp!(peer, _rtp(ssrc: 0xB, rid: 'm'));
        transport.onRtp!(peer, _rtp(ssrc: 0xB0, pt: 97, repairedRid: 'm'));
        transport.onRtp!(peer, _rtpNoExt(0xB0));
      });
      expect(got['m'], [0xB, 0xB0, 0xB0]);
    });

    test('unknown RIDs reach onRtp only', () async {
      final x = <Uint8List>[];
      final sub = receiver.onRtpForRid('x').listen(x.add);
      final got = await collect(() {
        transport.onRtp!(peer, _rtp(ssrc: 0xD, rid: 'x'));
      });
      await sub.cancel();
      expect(got['all'], [0xD]);
      expect([...got['h']!, ...got['m']!, ...got['l']!], isEmpty);
      expect(x, isEmpty, reason: 'x is not a negotiated RID');
    });
  });

  test('RtpDemuxer exposes the RID of the last routed packet', () {
    final offer = parseSdp(_offer);
    final t = RTCRtpTransceiver(
      kind: MediaKind.video,
      codecs: [Vp8Codec()],
      direction: RTCRtpTransceiverDirection.recvonly,
    )..mid = '0';
    final d = RtpDemuxer()..configure(transceivers: [t], remote: offer);
    expect(d.routeRtp(_rtp(ssrc: 1, rid: 'm')), same(t));
    expect(d.lastRid, 'm');
    expect(d.routeRtp(_rtpNoExt(1)), same(t));
    expect(d.lastRid, 'm');
    expect(d.routeRtp(_rtpNoExt(2)), same(t));
    expect(d.lastRid, isNull);
    d.routeRtp(_rtp(ssrc: 1, rid: 'm'));
    expect(d.routeRtp(Uint8List(4)), isNull);
    expect(d.lastRid, isNull, reason: 'a failed route clears lastRid');
  });
}
