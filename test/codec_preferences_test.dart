// W9 — RTCRtpTransceiver.setCodecPreferences.

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _fp =
    'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n';

String _section(String type, String mid, String pts, String lines) =>
    'm=$type 9 UDP/TLS/RTP/SAVPF $pts\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:xyz1\r\na=ice-pwd:0123456789abcdef012345\r\n$_fp'
    'a=setup:actpass\r\na=mid:$mid\r\na=sendonly\r\na=rtcp-mux\r\n$lines';

final _offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0 1\r\n'
    '${_section('audio', '0', '111 0', 'a=rtpmap:111 opus/48000/2\r\na=rtpmap:0 PCMU/8000\r\n')}'
    '${_section('video', '1', '96 102', 'a=rtpmap:96 VP8/90000\r\n'
        'a=rtpmap:102 H264/90000\r\n'
        'a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n')}';

int? _picked(String sdp, int index) {
  final m = parseSdp(sdp).mediaList[index];
  return m['port'] == 0 ? null : m.payloadTypeList.first;
}

Future<RTCPeerConnection> _answering() async {
  final pc = RTCPeerConnection(RTCConfiguration(
    defaultAudioCodecs: [OpusCodec(), PcmuCodec()],
    defaultVideoCodecs: [Vp8Codec(), H264Codec()],
  ));
  addTearDown(pc.close);
  await pc.setRemoteDescription(
      RTCSessionDescription(RTCSdpType.offer, _offer));
  return pc;
}

void main() {
  test('without preferences the answer is unchanged (VP8 first)', () async {
    final pc = await _answering();
    final answer = (await pc.createAnswer()).sdp;
    expect(_picked(answer, 0), 111);
    expect(_picked(answer, 1), 96);
  });

  test('preferences on one transceiver steer only its section', () async {
    final pc = await _answering();
    final video = pc.getTransceivers()[1];
    video.setCodecPreferences([H264Codec()]);
    final answer = (await pc.createAnswer()).sdp;
    expect(_picked(answer, 1), 102);
    expect(_picked(answer, 0), 111, reason: 'audio keeps its defaults');
  });

  test('preferences on one transceiver do not leak into another', () async {
    // Two video sections: A prefers H.264, B keeps its defaults (VP8 first).
    final offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
        'a=group:BUNDLE a b\r\n'
        '${_section('video', 'a', '96 102', 'a=rtpmap:96 VP8/90000\r\na=rtpmap:102 H264/90000\r\na=fmtp:102 packetization-mode=1;profile-level-id=42e01f\r\n')}'
        '${_section('video', 'b', '96 102', 'a=rtpmap:96 VP8/90000\r\na=rtpmap:102 H264/90000\r\na=fmtp:102 packetization-mode=1;profile-level-id=42e01f\r\n')}';
    final pc = RTCPeerConnection(
        RTCConfiguration(defaultVideoCodecs: [Vp8Codec(), H264Codec()]));
    addTearDown(pc.close);
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, offer));
    pc.getTransceivers()[0].setCodecPreferences([H264Codec()]);
    final answer = (await pc.createAnswer()).sdp;
    expect(_picked(answer, 0), 102);
    expect(_picked(answer, 1), 96);
  });

  test('a preference with no match in the offer rejects the section',
      () async {
    final pc = await _answering();
    pc.getTransceivers()[1]
        .setCodecPreferences([H264Codec(profileLevelId: '640c1f')]);
    expect(_picked((await pc.createAnswer()).sdp, 1), isNull);
  });

  test('an empty list restores the default codecs', () async {
    final pc = await _answering();
    final t = pc.getTransceivers()[0]..setCodecPreferences([PcmuCodec()]);
    expect(_picked((await pc.createAnswer()).sdp, 0), 0);
    t.setCodecPreferences(const []);
    expect(_picked((await pc.createAnswer()).sdp, 0), 111);
  });

  test('preferences reorder the codecs in an offer', () async {
    final pc = RTCPeerConnection();
    addTearDown(pc.close);
    final t = pc.addTransceiver(
        trackOrKind: MediaKind.video, codecs: [Vp8Codec(), Vp9Codec()]);
    t.setCodecPreferences([Vp9Codec(), Vp8Codec()]);
    expect(t.codecs.first, isA<Vp9Codec>());
    final offer = parseSdp((await pc.createOffer()).sdp);
    expect(offer.mediaList.single.payloadTypeList, [98, 96]);
  });
}
