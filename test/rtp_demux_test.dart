// W2 — inbound RTP/RTCP routing per transceiver.
//
// Unit tests for [RtpDemuxer] (no sockets, no DTLS) plus integration tests
// that drive RTCPeerConnection through its bound transport callbacks.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/webrtc/rtp_demux.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Packet builders
// ---------------------------------------------------------------------------

Uint8List _rtp({
  required int ssrc,
  required int pt,
  int seq = 1,
  String? mid,
  int midId = 1,
  bool twoByteExt = false,
}) {
  final ext = <int>[];
  if (mid != null) {
    final m = utf8.encode(mid);
    if (twoByteExt) {
      ext.addAll([midId, m.length, ...m]);
    } else {
      ext.addAll([(midId << 4) | (m.length - 1), ...m]);
    }
    while (ext.length % 4 != 0) {
      ext.add(0);
    }
  }
  final b = BytesBuilder()
    ..add([
      0x80 | (mid != null ? 0x10 : 0),
      pt & 0x7f,
      (seq >> 8) & 0xff,
      seq & 0xff,
      0, 0, 0, 0, //
      ..._u32(ssrc),
    ]);
  if (mid != null) {
    final words = ext.length ~/ 4;
    b
      ..add(twoByteExt ? [0x10, 0x00] : [0xBE, 0xDE])
      ..add([words >> 8, words & 0xff])
      ..add(ext);
  }
  b.add([1, 2, 3, 4]);
  return b.toBytes();
}

List<int> _u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];

/// Sender report from [ssrc], optionally with one report block about
/// [reportAbout].
Uint8List _sr(int ssrc, {int? reportAbout}) {
  final rc = reportAbout == null ? 0 : 1;
  final body = <int>[
    ..._u32(ssrc),
    ...List.filled(20, 0), // NTP(8) RTP ts(4) packets(4) octets(4)
    if (reportAbout != null) ...[..._u32(reportAbout), ...List.filled(20, 0)],
  ];
  return _rtcp(0x80 | rc, 200, body);
}

Uint8List _rr(int sender, int about) =>
    _rtcp(0x81, 201, [..._u32(sender), ..._u32(about), ...List.filled(20, 0)]);

Uint8List _sdes(int ssrc) {
  final chunk = <int>[..._u32(ssrc), 1, 3, 0x61, 0x62, 0x63, 0];
  while (chunk.length % 4 != 0) {
    chunk.add(0);
  }
  return _rtcp(0x81, 202, chunk);
}

Uint8List _pli(int sender, int media) =>
    _rtcp(0x81, 206, [..._u32(sender), ..._u32(media)]);

Uint8List _nack(int sender, int media) =>
    _rtcp(0x81, 205, [..._u32(sender), ..._u32(media), 0, 5, 0, 0]);

Uint8List _fir(int sender, int target) => _rtcp(
    0x84, 206, [..._u32(sender), ..._u32(0), ..._u32(target), 1, 0, 0, 0]);

Uint8List _remb(int sender, List<int> ssrcs) => _rtcp(0x8F, 206, [
      ..._u32(sender),
      ..._u32(0),
      ...ascii.encode('REMB'),
      ssrcs.length, 0x04, 0x00, 0x00, // 1 Mbps-ish
      for (final s in ssrcs) ..._u32(s),
    ]);

Uint8List _rtcp(int b0, int pt, List<int> body) {
  final len = (4 + body.length) ~/ 4 - 1;
  return Uint8List.fromList([b0, pt, len >> 8, len & 0xff, ...body]);
}

Uint8List _cat(List<Uint8List> parts) {
  final b = BytesBuilder();
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

// ---------------------------------------------------------------------------
// SDP fixtures
// ---------------------------------------------------------------------------

const _identity = IceDtlsParams(
  iceUfrag: 'abcd',
  icePwd: '0123456789abcdef0123456789ab',
  fingerprintHash:
      '12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF',
);

const _audioSsrc = 0x11111111;
const _videoSsrc = 0x22222222;
const _rtxSsrc = 0x33333333;

/// A browser-style send-only offer: audio (mid 0, Opus 111) and video
/// (mid 1, VP8 96 + RTX 97). [ssrcLines] / [midExt] toggle which routing
/// hints are present.
String _offer({
  bool ssrcLines = true,
  bool midExt = true,
  bool twoVideo = false,
}) {
  String section(String type, String mid, String pts, List<String> extra) =>
      'm=$type 9 UDP/TLS/RTP/SAVPF $pts\r\n'
      'c=IN IP4 0.0.0.0\r\n'
      'a=ice-ufrag:xyz1\r\na=ice-pwd:0123456789abcdef012345\r\n'
      'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n'
      'a=setup:actpass\r\na=mid:$mid\r\na=sendonly\r\na=rtcp-mux\r\n'
      '${midExt ? 'a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid\r\n' : ''}'
      '${extra.join()}';
  final video = [
    'a=rtpmap:96 VP8/90000\r\n',
    'a=rtpmap:97 rtx/90000\r\n',
    'a=fmtp:97 apt=96\r\n',
  ];
  return 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
      'a=group:BUNDLE 0 1${twoVideo ? ' 2' : ''}\r\n'
      '${section('audio', '0', '111', [
            'a=rtpmap:111 opus/48000/2\r\n',
            if (ssrcLines) 'a=ssrc:$_audioSsrc cname:c\r\n',
          ])}'
      '${section('video', '1', '96 97', [
            ...video,
            // RTX SSRC is announced only through the FID group.
            if (ssrcLines) 'a=ssrc-group:FID $_videoSsrc $_rtxSsrc\r\n',
            if (ssrcLines) 'a=ssrc:$_videoSsrc cname:c\r\n',
          ])}'
      '${twoVideo ? section('video', '2', '96 97', video) : ''}';
}

/// Remote offer + our answer, with one recvonly transceiver per section.
({RtpDemuxer demux, List<RTCRtpTransceiver> ts}) _setup({
  String? offer,
  List<SdpCodec>? codecs,
}) {
  final offerMap = parseSdp(offer ?? _offer());
  final answerMap = parseSdp(SdpAnswerBuilder(
    offer: offerMap,
    identity: _identity,
    supportedCodecs: codecs ?? [OpusCodec(), Vp8Codec()],
  ).toSdp());
  final ts = <RTCRtpTransceiver>[];
  for (final m in offerMap.mediaList) {
    ts.add(RTCRtpTransceiver(
      kind: m['type'] == 'video' ? MediaKind.video : MediaKind.audio,
      codecs: const [],
      direction: RTCRtpTransceiverDirection.recvonly,
    )..mid = m['mid'].toString());
  }
  final demux = RtpDemuxer()
    ..configure(transceivers: ts, local: answerMap, remote: offerMap);
  return (demux: demux, ts: ts);
}

void main() {
  group('RtpDemuxer RTP', () {
    test('routes by the mid header extension (one-byte form)', () {
      final s = _setup();
      // SSRC not announced anywhere: only the mid ext can identify it.
      expect(s.demux.routeRtp(_rtp(ssrc: 0xABCD, pt: 96, mid: '1')),
          same(s.ts[1]));
      expect(s.demux.routeRtp(_rtp(ssrc: 0xABCE, pt: 111, mid: '0')),
          same(s.ts[0]));
    });

    test('routes by the mid header extension (two-byte form)', () {
      // Two video sections share PT 96, so only the extension can decide.
      final s = _setup(offer: _offer(ssrcLines: false, twoVideo: true));
      expect(
          s.demux.routeRtp(
              _rtp(ssrc: 0xABCD, pt: 96, mid: '2', twoByteExt: true)),
          same(s.ts[2]));
    });

    test('routes by a=ssrc and by the FID group when there is no mid ext', () {
      final s = _setup(offer: _offer(midExt: false));
      expect(s.demux.routeRtp(_rtp(ssrc: _audioSsrc, pt: 111)), same(s.ts[0]));
      expect(s.demux.routeRtp(_rtp(ssrc: _videoSsrc, pt: 96)), same(s.ts[1]));
      expect(s.demux.routeRtp(_rtp(ssrc: _rtxSsrc, pt: 97)), same(s.ts[1]));
    });

    test('routes by a payload type unique to one section', () {
      final s = _setup(offer: _offer(midExt: false, ssrcLines: false));
      expect(s.demux.routeRtp(_rtp(ssrc: 7, pt: 111)), same(s.ts[0]));
      expect(s.demux.routeRtp(_rtp(ssrc: 8, pt: 96)), same(s.ts[1]));
    });

    test('learns the SSRC from the first routed packet', () {
      // PT 96 is shared by two video sections: without learning, the
      // second packet would be ambiguous.
      final s = _setup(offer: _offer(ssrcLines: false, twoVideo: true));
      expect(s.demux.routeRtp(_rtp(ssrc: 0x5555, pt: 96, mid: '2')),
          same(s.ts[2]));
      // Later packets drop the extension (browsers stop sending mid once
      // the SSRC is bound); they must still reach the same transceiver.
      expect(s.demux.routeRtp(_rtp(ssrc: 0x5555, pt: 96, seq: 2)),
          same(s.ts[2]));
    });

    test('the mid extension overrides a stale SSRC binding', () {
      final s = _setup(offer: _offer(ssrcLines: false));
      s.demux.routeRtp(_rtp(ssrc: 0x5555, pt: 96, mid: '1'));
      expect(s.demux.routeRtp(_rtp(ssrc: 0x5555, pt: 111, mid: '0')),
          same(s.ts[0]));
    });

    test('ambiguous packets are not routed', () {
      final s = _setup(
          offer: _offer(midExt: false, ssrcLines: false, twoVideo: true));
      expect(s.demux.routeRtp(_rtp(ssrc: 9, pt: 96)), isNull);
    });

    test('rejected sections never receive packets', () {
      // Only VP8 supported: the audio section is answered with port 0.
      final s = _setup(codecs: [Vp8Codec()]);
      expect(s.demux.routeRtp(_rtp(ssrc: _audioSsrc, pt: 111)), isNull);
      expect(s.demux.routeRtp(_rtp(ssrc: 1, pt: 111, mid: '0')), isNull);
      expect(s.demux.receiving, [same(s.ts[1])]);
    });

    test('send-only transceivers never receive packets', () {
      final s = _setup();
      s.ts[0].direction = RTCRtpTransceiverDirection.sendonly;
      s.demux.configure(
          transceivers: s.ts,
          local: parseSdp(SdpAnswerBuilder(
            offer: parseSdp(_offer()),
            identity: _identity,
            supportedCodecs: [OpusCodec(), Vp8Codec()],
          ).toSdp()),
          remote: parseSdp(_offer()));
      expect(s.demux.routeRtp(_rtp(ssrc: _audioSsrc, pt: 111)), isNull);
    });

    test('malformed packets are not routed and do not throw', () {
      final s = _setup();
      expect(s.demux.routeRtp(Uint8List(4)), isNull);
      // Extension bit set but extension header truncated.
      final bad = _rtp(ssrc: 1, pt: 96, mid: '1').sublist(0, 14);
      expect(s.demux.routeRtp(bad), isNull);
    });
  });

  group('RtpDemuxer RTCP', () {
    test('sender reports and SDES go to the receiver of that SSRC', () {
      final s = _setup();
      final r = s.demux.routeRtcp(_cat([_sr(_videoSsrc), _sdes(_videoSsrc)]));
      expect(r.toReceiver.keys, [same(s.ts[1])]);
      expect(r.toReceiver[s.ts[1]], hasLength(2));
      expect(r.toSender, isEmpty);
      expect(r.unrouted, isEmpty);
    });

    test('feedback goes to the sender owning the media SSRC', () {
      final s = _setup();
      s.demux.noteSentRtp(s.ts[1], _rtp(ssrc: 0xD00D, pt: 96));
      s.demux.noteSentRtp(s.ts[0], _rtp(ssrc: 0xA0D0, pt: 111));
      final r = s.demux.routeRtcp(_cat([
        _pli(1, 0xD00D),
        _nack(1, 0xD00D),
        _fir(1, 0xD00D),
        _rr(1, 0xA0D0),
        _remb(1, [0xD00D]),
      ]));
      expect(r.toSender[s.ts[1]], hasLength(4));
      expect(r.toSender[s.ts[0]], hasLength(1));
      expect(r.unrouted, isEmpty);
    });

    test('report blocks inside an SR also reach our sender', () {
      final s = _setup();
      s.demux.noteSentRtp(s.ts[1], _rtp(ssrc: 0xD00D, pt: 96));
      final r = s.demux.routeRtcp(_sr(_videoSsrc, reportAbout: 0xD00D));
      expect(r.toReceiver.keys, [same(s.ts[1])]);
      expect(r.toSender.keys, [same(s.ts[1])]);
    });

    test('unknown SSRCs and unknown packet types are unrouted', () {
      final s = _setup();
      final xr = _rtcp(0x80, 207, _u32(5));
      final r = s.demux.routeRtcp(_cat([_pli(1, 0xEEEE), xr]));
      expect(r.unrouted, hasLength(2));
    });

    test('a malformed compound packet is unrouted as a whole', () {
      final s = _setup();
      final good = _sr(_videoSsrc);
      final bad = Uint8List.fromList([...good, 0x80, 200, 0, 50]);
      final r = s.demux.routeRtcp(bad);
      expect(r.toReceiver, isEmpty);
      expect(r.unrouted, [bad]);
    });
  });

  group('RTCPeerConnection routing', () {
    late RTCPeerConnection pc;
    late RtcUdpTransport transport;
    late RtcPeerTransport peer;

    Future<void> negotiate(
        {String? offer, RTCConfiguration? config}) async {
      pc = RTCPeerConnection(config ??
          RTCConfiguration(
            defaultAudioCodecs: [OpusCodec()],
            defaultVideoCodecs: [Vp8Codec()],
          ));
      transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
      peer = RtcPeerTransport(
        remoteAddress: InternetAddress.loopbackIPv4,
        remotePort: 9,
        dtlsSession: DtlsSession(serverCert: pc.certificate, sendRaw: (_) {}),
      );
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, offer ?? _offer()));
      await pc.setLocalDescription(await pc.createAnswer());
    }

    tearDown(() => pc.close());

    Future<List<Uint8List>> collect(Stream<Uint8List> s, void Function() act) async {
      final got = <Uint8List>[];
      final sub = s.listen(got.add);
      act();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      return got;
    }

    test('each receiver sees only its own RTP', () async {
      await negotiate();
      final a = _rtp(ssrc: _audioSsrc, pt: 111);
      final v = _rtp(ssrc: _videoSsrc, pt: 96);
      final ts = pc.getTransceivers();
      final audio = <Uint8List>[];
      final video = <Uint8List>[];
      final subs = [
        ts[0].receiver.onRtp.listen(audio.add),
        ts[1].receiver.onRtp.listen(video.add),
      ];
      transport.onRtp!(peer, a);
      transport.onRtp!(peer, v);
      await Future<void>.delayed(Duration.zero);
      for (final s in subs) {
        await s.cancel();
      }
      expect(audio, [a]);
      expect(video, [v]);
    });

    test('a rejected section does not get duplicated packets (WHIP case)',
        () async {
      // Like whip_server: only VP8 configured, so audio is rejected.
      await negotiate(
          config: RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
      final v = _rtp(ssrc: _videoSsrc, pt: 96);
      final ts = pc.getTransceivers();
      final audio = await collect(ts[0].receiver.onRtp,
          () => transport.onRtp!(peer, v));
      final video = await collect(ts[1].receiver.onRtp,
          () => transport.onRtp!(peer, v));
      expect(audio, isEmpty);
      expect(video, [v]);
    });

    test('unroutable RTP goes to onUnhandledRtp when set', () async {
      await negotiate(
          offer: _offer(midExt: false, ssrcLines: false, twoVideo: true));
      final unhandled = <Uint8List>[];
      pc.onUnhandledRtp = unhandled.add;
      final p = _rtp(ssrc: 9, pt: 96);
      final v1 = await collect(pc.getTransceivers()[1].receiver.onRtp,
          () => transport.onRtp!(peer, p));
      expect(unhandled, [p]);
      expect(v1, isEmpty);
    });

    test('unroutable RTP falls back to all receiving transceivers', () async {
      await negotiate(
          offer: _offer(midExt: false, ssrcLines: false, twoVideo: true));
      final p = _rtp(ssrc: 9, pt: 96);
      final ts = pc.getTransceivers();
      final v1 = <Uint8List>[];
      final v2 = <Uint8List>[];
      final subs = [
        ts[1].receiver.onRtp.listen(v1.add),
        ts[2].receiver.onRtp.listen(v2.add),
      ];
      transport.onRtp!(peer, p);
      await Future<void>.delayed(Duration.zero);
      for (final s in subs) {
        await s.cancel();
      }
      expect(v1, [p]);
      expect(v2, [p]);
    });

    test('RTCRtpDemuxPolicy.broadcast keeps the legacy behaviour', () async {
      await negotiate(
          config: RTCConfiguration(
        defaultAudioCodecs: [OpusCodec()],
        defaultVideoCodecs: [Vp8Codec()],
        rtpDemux: RTCRtpDemuxPolicy.broadcast,
      ));
      final a = _rtp(ssrc: _audioSsrc, pt: 111);
      final video = await collect(pc.getTransceivers()[1].receiver.onRtp,
          () => transport.onRtp!(peer, a));
      expect(video, [a]);
    });

    test('feedback reaches the sender (and its receiver) only', () async {
      await negotiate();
      final ts = pc.getTransceivers();
      // Install send hooks, then send on the video sender to bind its SSRC.
      transport.onSecure!(peer);
      await ts[1].sender.send(_rtp(ssrc: 0xD00D, pt: 96));

      final senderV = <Uint8List>[];
      final recvV = <Uint8List>[];
      final recvA = <Uint8List>[];
      final subs = [
        ts[1].sender.onRtcp.listen(senderV.add),
        ts[1].receiver.onRtcp.listen(recvV.add),
        ts[0].receiver.onRtcp.listen(recvA.add),
      ];
      final pli = _pli(1, 0xD00D);
      transport.onRtcp!(peer, pli);
      await Future<void>.delayed(Duration.zero);
      for (final s in subs) {
        await s.cancel();
      }
      expect(senderV, [pli]);
      expect(recvV, [pli]);
      expect(recvA, isEmpty);
    });

    test('a sender report for video is not delivered to audio', () async {
      await negotiate();
      final ts = pc.getTransceivers();
      final sr = _sr(_videoSsrc);
      final audio = await collect(
          ts[0].receiver.onRtcp, () => transport.onRtcp!(peer, sr));
      final video = await collect(
          ts[1].receiver.onRtcp, () => transport.onRtcp!(peer, sr));
      expect(audio, isEmpty);
      expect(video, [sr]);
    });
  });
}
