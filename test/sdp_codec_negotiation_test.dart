// W3 — codec descriptors and payload-type re-mapping.
//
// Answers must reuse the *offer's* payload types for every codec, including
// Opus / AV1 / G.722, and must respect fmtp parameters that change the
// bitstream (H.264 profile + packetization-mode, VP9 profile-id).

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _identity = IceDtlsParams(
  iceUfrag: 'abcd',
  icePwd: '0123456789abcdef0123456789ab',
  fingerprintHash:
      '12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF',
);

const _fp =
    'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n';

/// Trimmed Chrome-style offer: audio first (Opus at 111), then video with
/// several VP9 / H.264 variants and AV1, in Chrome's real ordering.
const _chromeOffer = 'v=0\r\n'
    'o=- 4611731400430051336 2 IN IP4 127.0.0.1\r\n'
    's=-\r\n'
    't=0 0\r\n'
    'a=group:BUNDLE 0 1\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111 63 9 0 8 13 110 126\r\n'
    'c=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:xyz1\r\n'
    'a=ice-pwd:0123456789abcdef012345\r\n'
    '$_fp'
    'a=setup:actpass\r\n'
    'a=mid:0\r\n'
    'a=sendonly\r\n'
    'a=rtcp-mux\r\n'
    'a=rtpmap:111 opus/48000/2\r\n'
    'a=rtcp-fb:111 transport-cc\r\n'
    'a=fmtp:111 minptime=10;useinbandfec=1\r\n'
    'a=rtpmap:63 red/48000/2\r\n'
    'a=fmtp:63 111/111\r\n'
    'a=rtpmap:9 G722/8000\r\n'
    'a=rtpmap:0 PCMU/8000\r\n'
    'a=rtpmap:8 PCMA/8000\r\n'
    'a=rtpmap:13 CN/8000\r\n'
    'a=rtpmap:110 telephone-event/48000\r\n'
    'a=rtpmap:126 telephone-event/8000\r\n'
    'm=video 9 UDP/TLS/RTP/SAVPF 96 97 100 98 102 104 106 107 45\r\n'
    'c=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:xyz1\r\n'
    'a=ice-pwd:0123456789abcdef012345\r\n'
    '$_fp'
    'a=setup:actpass\r\n'
    'a=mid:1\r\n'
    'a=sendonly\r\n'
    'a=rtcp-mux\r\n'
    'a=rtpmap:96 VP8/90000\r\n'
    'a=rtpmap:97 rtx/90000\r\n'
    'a=fmtp:97 apt=96\r\n'
    'a=rtpmap:100 VP9/90000\r\n'
    'a=fmtp:100 profile-id=2\r\n'
    'a=rtpmap:98 VP9/90000\r\n'
    'a=fmtp:98 profile-id=0\r\n'
    'a=rtpmap:102 H264/90000\r\n'
    'a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f\r\n'
    'a=rtpmap:104 H264/90000\r\n'
    'a=fmtp:104 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42e01f\r\n'
    'a=rtpmap:106 H264/90000\r\n'
    'a=fmtp:106 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n'
    'a=rtpmap:107 rtx/90000\r\n'
    'a=fmtp:107 apt=106\r\n'
    'a=rtpmap:45 AV1/90000\r\n'
    'a=fmtp:45 level-idx=5;profile=0;tier=0\r\n';

/// Answer [_chromeOffer] accepting only [codecs]; returns the parsed answer.
Map<String, dynamic> _answer(List<SdpCodec> codecs) {
  final text = SdpAnswerBuilder(
    offer: parseSdp(_chromeOffer),
    identity: _identity,
    supportedCodecs: codecs,
  ).toSdp();
  return parseSdp(text);
}

/// The single primary payload type chosen for media section [index]
/// (null if the section was rejected).
int? _pickedPt(Map<String, dynamic> answer, int index) {
  final m = answer.mediaList[index];
  if (m['port'] == 0) return null;
  return m.payloadTypeList.first;
}

String? _fmtpFor(Map<String, dynamic> media, int pt) {
  for (final f in (media['fmtp'] as List? ?? const []).cast<Map>()) {
    if (f['payload'] == pt) return f['config']?.toString();
  }
  return null;
}

void main() {
  group('Opus', () {
    test('is answered at the offer payload type, not its default', () {
      final answer = _answer([OpusCodec(payloadType: 100)]);
      final audio = answer.mediaList[0];
      expect(_pickedPt(answer, 0), 111);
      expect(audio.rtpmapFor(111)?['codec'], 'opus');
      expect(audio.rtpmapFor(111)?['rate'], 48000);
      expect('${audio.rtpmapFor(111)?['encoding']}', '2');
      expect(_fmtpFor(audio, 111), contains('useinbandfec=1'));
    });

    test('stereo flag is preserved through payload-type re-mapping', () {
      final answer = _answer([OpusCodec(payloadType: 100, stereo: true)]);
      final fmtp = _fmtpFor(answer.mediaList[0], 111)!;
      expect(fmtp, contains('stereo=1'));
      expect(fmtp, contains('sprop-stereo=1'));
    });

    test('preference order wins over offer order', () {
      // Offer lists Opus first; we prefer PCMA.
      final answer = _answer([PcmaCodec(), OpusCodec()]);
      expect(_pickedPt(answer, 0), 8);
    });
  });

  group('G.722 and AV1', () {
    test('G.722 is answered at the offer payload type', () {
      final answer = _answer([G722Codec(payloadType: 120)]);
      expect(_pickedPt(answer, 0), 9);
      expect(answer.mediaList[0].rtpmapFor(9)?['codec'], 'G722');
    });

    test('AV1 is answered at the offer payload type', () {
      final answer = _answer([Av1Codec(payloadType: 35)]);
      expect(_pickedPt(answer, 1), 45);
      expect(answer.mediaList[1].rtpmapFor(45)?['codec'], 'AV1');
    });
  });

  group('fmtp-aware matching', () {
    test('H.264 picks the entry with matching profile and packetization-mode',
        () {
      // 102 is baseline 42001f (different profile-iop),
      // 104 is 42e01f but packetization-mode=0, 106 is the real match.
      final answer =
          _answer([H264Codec(profileLevelId: '42e01f', packetizationMode: 1)]);
      expect(_pickedPt(answer, 1), 106);
      expect(_fmtpFor(answer.mediaList[1], 106),
          contains('packetization-mode=1'));
    });

    test('H.264 echoes the paired RTX for the matched payload type', () {
      final answer = _answer([H264Codec()]);
      final video = answer.mediaList[1];
      expect(video.payloadTypeList, [106, 107]);
      expect(_fmtpFor(video, 107), 'apt=106');
    });

    test('VP9 picks the entry with matching profile-id', () {
      // Offer lists profile-id=2 (PT 100) before profile-id=0 (PT 98).
      final answer = _answer([Vp9Codec(profileId: 0)]);
      expect(_pickedPt(answer, 1), 98);
    });

    test('a section with no fmtp-compatible entry is rejected', () {
      final answer = _answer([H264Codec(profileLevelId: '640c1f')]);
      expect(_pickedPt(answer, 1), isNull);
    });

    test('PCMU still matches an rtpmap without a channel count', () {
      final answer = _answer([PcmuCodec()]);
      expect(_pickedPt(answer, 0), 0);
    });

    test('channel count must match (stereo entry skipped for a mono codec)',
        () {
      const offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 98 99\r\n'
          'a=mid:0\r\n'
          'a=rtpmap:98 L16/16000/2\r\n'
          'a=rtpmap:99 L16/16000\r\n';
      final answer = parseSdp(SdpAnswerBuilder(
        offer: parseSdp(offer),
        identity: _identity,
        supportedCodecs: [_L16MonoCodec()],
      ).toSdp());
      expect(_pickedPt(answer, 0), 99);
    });
  });

  group('withPayloadType', () {
    test('built-in codecs keep their type and parameters', () {
      final h = H264Codec(profileLevelId: '640c1f', packetizationMode: 0)
          .withPayloadType(120);
      expect(h.payloadType, 120);
      expect(h.profileLevelId, '640c1f');
      expect(h.packetizationMode, 0);

      final o = OpusCodec(stereo: true).withPayloadType(109);
      expect(o.payloadType, 109);
      expect(o.stereo, isTrue);

      final r = RtxCodec(payloadType: 97, apt: 96).withPayloadType(99);
      expect(r.payloadType, 99);
      expect(r.apt, 96);
    });

    test('third-party subclasses are re-mapped without being overridden', () {
      final c = _IsacCodec().withPayloadType(103);
      expect(c.payloadType, 103);
      expect(c.name, 'ISAC');
      expect(c.clockRate, 16000);

      final media = <String, dynamic>{};
      c.applyTo(media);
      expect(media['payloads'], '103');
    });
  });

  group('RTCPeerConnection', () {
    test('answers a browser offer with Opus at the offered payload type',
        () async {
      final pc = RTCPeerConnection(RTCConfiguration(
        defaultAudioCodecs: [OpusCodec()],
        defaultVideoCodecs: [Vp8Codec()],
      ));
      addTearDown(pc.close);
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _chromeOffer));
      final answer = parseSdp((await pc.createAnswer()).sdp);
      expect(_pickedPt(answer, 0), 111);
      expect(_pickedPt(answer, 1), 96);
    });
  });
}

/// A codec dart-webrtc doesn't know about, defined by a consumer.
class _IsacCodec extends SdpCodec {
  @override
  int get payloadType => 104;
  @override
  String get name => 'ISAC';
  @override
  int get clockRate => 16000;
}

class _L16MonoCodec extends SdpCodec {
  @override
  int get payloadType => 120;
  @override
  String get name => 'L16';
  @override
  int get clockRate => 16000;
  @override
  int? get channels => 1;
}
