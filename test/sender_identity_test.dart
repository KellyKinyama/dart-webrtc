// W4 — sender identity: SSRC, CNAME, msid stream / track ids.

import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

Map<String, dynamic> _section(String sdp, int i) => parseSdp(sdp).mediaList[i];

/// `{attribute: value}` of the a=ssrc lines for [ssrc] in [m].
Map<String, String> _ssrcAttrs(Map<String, dynamic> m, int ssrc) => {
      for (final s in (m['ssrcs'] as List? ?? const []).cast<Map>())
        if ('${s['id']}' == '$ssrc') '${s['attribute']}': '${s['value']}',
    };

Uint8List _rtp(int ssrc) => Uint8List.fromList([
      0x80, 96, 0, 1, 0, 0, 0, 0, //
      (ssrc >> 24) & 0xff, (ssrc >> 16) & 0xff, (ssrc >> 8) & 0xff, ssrc & 0xff,
      1, 2, 3,
    ]);

int _ssrcOf(Uint8List p) =>
    (p[8] << 24) | (p[9] << 16) | (p[10] << 8) | p[11];

const _fp =
    'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n';

String _remoteOffer(String direction) =>
    'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=group:BUNDLE 0\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:xyz1\r\na=ice-pwd:0123456789abcdef012345\r\n$_fp'
    'a=setup:actpass\r\na=mid:0\r\na=$direction\r\na=rtcp-mux\r\n'
    'a=rtpmap:111 opus/48000/2\r\n';

void main() {
  group('RTCRtpSender', () {
    test('every sender gets its own non-zero SSRC', () {
      final ssrcs = {for (var i = 0; i < 200; i++) RTCRtpSender().ssrc};
      expect(ssrcs, hasLength(200));
      expect(ssrcs, everyElement(isNot(0)));
    });

    test('send() stamps the sender SSRC on a copy of the packet', () async {
      final s = RTCRtpSender(ssrc: 0xCAFE);
      Uint8List? sent;
      s.sendHook = (b) async {
        sent = b;
        return true;
      };
      final original = _rtp(0x1234);
      expect(await s.send(original), isTrue);
      expect(_ssrcOf(sent!), 0xCAFE);
      expect(_ssrcOf(original), 0x1234, reason: 'caller buffer untouched');
      expect(sent!.sublist(12), [1, 2, 3]);
    });

    test('a packet already carrying the sender SSRC is passed through',
        () async {
      final s = RTCRtpSender(ssrc: 0xCAFE);
      Uint8List? sent;
      s.sendHook = (b) async {
        sent = b;
        return true;
      };
      final p = _rtp(0xCAFE);
      await s.send(p);
      expect(sent, same(p));
    });
  });

  group('offers', () {
    test('a sending section carries msid stream/track ids and a=ssrc lines',
        () async {
      final pc = RTCPeerConnection(
          RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
      addTearDown(pc.close);
      final track = MediaStreamTrack(kind: MediaKind.video, id: 'cam-track');
      final stream = MediaStream(id: 'galene-stream-1', tracks: [track]);
      final sender = pc.addTrack(track, stream);

      final m = _section((await pc.createOffer()).sdp, 0);
      expect(m['msid'], 'galene-stream-1 cam-track');
      final attrs = _ssrcAttrs(m, sender.ssrc);
      expect(attrs['cname'], pc.cname);
      expect(attrs['msid'], 'galene-stream-1 cam-track');
    });

    test('senders in different streams get different msid stream ids',
        () async {
      final pc = RTCPeerConnection(RTCConfiguration(
        defaultAudioCodecs: [OpusCodec()],
        defaultVideoCodecs: [Vp8Codec()],
      ));
      addTearDown(pc.close);
      final a = MediaStreamTrack(kind: MediaKind.audio);
      final v = MediaStreamTrack(kind: MediaKind.video);
      pc.addTransceiver(
          trackOrKind: a, streams: [MediaStream(id: 'up-1')]);
      pc.addTransceiver(
          trackOrKind: v, streams: [MediaStream(id: 'up-2')]);
      final sdp = (await pc.createOffer()).sdp;
      expect(_section(sdp, 0)['msid'], startsWith('up-1 '));
      expect(_section(sdp, 1)['msid'], startsWith('up-2 '));
    });

    test('all senders of a connection share one CNAME', () async {
      final pc = RTCPeerConnection(RTCConfiguration(
        defaultAudioCodecs: [OpusCodec()],
        defaultVideoCodecs: [Vp8Codec()],
      ));
      addTearDown(pc.close);
      final s1 = pc.addTrack(MediaStreamTrack(kind: MediaKind.audio));
      final s2 = pc.addTrack(MediaStreamTrack(kind: MediaKind.video));
      final sdp = (await pc.createOffer()).sdp;
      expect(_ssrcAttrs(_section(sdp, 0), s1.ssrc)['cname'], pc.cname);
      expect(_ssrcAttrs(_section(sdp, 1), s2.ssrc)['cname'], pc.cname);
      expect(pc.cname, isNotEmpty);
    });

    test('receive-only sections advertise no SSRC', () async {
      final pc = RTCPeerConnection(
          RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
      addTearDown(pc.close);
      pc.addTransceiver(
          trackOrKind: MediaKind.video,
          direction: RTCRtpTransceiverDirection.recvonly);
      expect(_section((await pc.createOffer()).sdp, 0)['ssrcs'], isNull);
    });

    test('without streams the connection-wide stream id is kept', () async {
      final pc = RTCPeerConnection(
          RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
      addTearDown(pc.close);
      pc.addTransceiver(trackOrKind: MediaKind.video);
      final offer = parseSdp((await pc.createOffer()).sdp);
      final token = (offer['msidSemantic'] as Map)['token'];
      expect('${offer.mediaList.single['msid']}', startsWith('$token '));
    });
  });

  group('answers', () {
    test('a sendrecv answer advertises the matched sender', () async {
      final pc =
          RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
      addTearDown(pc.close);
      final track = MediaStreamTrack(kind: MediaKind.audio, id: 'mic');
      final sender = pc.addTrack(track, MediaStream(id: 'down-7'));
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _remoteOffer('sendrecv')));
      final m = _section((await pc.createAnswer()).sdp, 0);
      expect(m['msid'], 'down-7 mic');
      expect(_ssrcAttrs(m, sender.ssrc)['cname'], pc.cname);
    });

    test('a recvonly answer advertises no SSRC', () async {
      final pc =
          RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
      addTearDown(pc.close);
      pc.addTrack(MediaStreamTrack(kind: MediaKind.audio));
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _remoteOffer('sendonly')));
      expect(_section((await pc.createAnswer()).sdp, 0)['ssrcs'], isNull);
    });
  });
}
