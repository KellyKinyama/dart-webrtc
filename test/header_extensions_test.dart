// W7 — configurable RTP header extensions + negotiated ids.

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _identity = IceDtlsParams(
  iceUfrag: 'rmte',
  icePwd: '0123456789abcdef0123456789ab',
  fingerprintHash:
      'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99',
);

Map<String, int> _ext(Map<String, dynamic> m) => {
      for (final e in (m['ext'] as List? ?? const []).cast<Map>())
        '${e['uri']}': e['value'] as int,
    };

/// Browser-style offer: audio (mid, audio-level, an unknown URI) and video
/// (mid, rid, repaired-rid, dependency descriptor).
final _offer = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0 1\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:rmte\r\na=ice-pwd:0123456789abcdef012345\r\n'
    'a=fingerprint:sha-256 ${_identity.fingerprintHash}\r\n'
    'a=setup:actpass\r\na=mid:0\r\na=sendonly\r\na=rtcp-mux\r\n'
    'a=extmap:1 ${SdpRtpExtension.midUri}\r\n'
    'a=extmap:5 ${SdpRtpExtension.audioLevelUri}\r\n'
    'a=extmap:7 urn:example:unknown\r\n'
    'a=rtpmap:111 opus/48000/2\r\n'
    'm=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:rmte\r\na=ice-pwd:0123456789abcdef012345\r\n'
    'a=fingerprint:sha-256 ${_identity.fingerprintHash}\r\n'
    'a=setup:actpass\r\na=mid:1\r\na=sendonly\r\na=rtcp-mux\r\n'
    'a=extmap:1 ${SdpRtpExtension.midUri}\r\n'
    'a=extmap:10 ${SdpRtpExtension.ridUri}\r\n'
    'a=extmap:11 ${SdpRtpExtension.repairedRidUri}\r\n'
    'a=extmap:12 ${SdpRtpExtension.dependencyDescriptorUri}\r\n'
    'a=rtpmap:96 VP8/90000\r\n';

const _videoExts = [
  SdpRtpExtension(id: 1, uri: SdpRtpExtension.midUri),
  SdpRtpExtension(id: 4, uri: SdpRtpExtension.ridUri),
  SdpRtpExtension(id: 5, uri: SdpRtpExtension.repairedRidUri),
  SdpRtpExtension(id: 6, uri: SdpRtpExtension.dependencyDescriptorUri),
];
const _audioExts = [
  SdpRtpExtension(id: 1, uri: SdpRtpExtension.midUri),
  SdpRtpExtension(id: 2, uri: SdpRtpExtension.audioLevelUri),
];

RTCPeerConnection _pc({bool configured = false}) {
  final pc = RTCPeerConnection(RTCConfiguration(
    defaultAudioCodecs: [OpusCodec()],
    defaultVideoCodecs: [Vp8Codec()],
    audioHeaderExtensions: configured ? _audioExts : null,
    videoHeaderExtensions: configured ? _videoExts : null,
  ));
  addTearDown(pc.close);
  return pc;
}

void main() {
  group('offers', () {
    test('the default extension set is unchanged', () async {
      final pc = _pc();
      pc.addTransceiver(trackOrKind: MediaKind.audio);
      pc.addTransceiver(trackOrKind: MediaKind.video);
      final media = parseSdp((await pc.createOffer()).sdp).mediaList;
      const defaults = {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.absSendTimeUri: 2,
        SdpRtpExtension.transportCcUri: 3,
      };
      expect(_ext(media[0]), defaults);
      expect(_ext(media[1]), defaults);
    });

    test('per-kind configured extensions are offered', () async {
      final pc = _pc(configured: true);
      pc.addTransceiver(trackOrKind: MediaKind.audio);
      pc.addTransceiver(trackOrKind: MediaKind.video);
      final media = parseSdp((await pc.createOffer()).sdp).mediaList;
      expect(_ext(media[0]), {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.audioLevelUri: 2,
      });
      expect(_ext(media[1]), {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.ridUri: 4,
        SdpRtpExtension.repairedRidUri: 5,
        SdpRtpExtension.dependencyDescriptorUri: 6,
      });
    });

    test('the offer builder accepts per-section extensions', () {
      final b = SdpOfferBuilder(
        identity: _identity,
        extensions: const [SdpRtpExtension(id: 1, uri: SdpRtpExtension.midUri)],
      )
        ..addAudio(mid: '0', codecs: [OpusCodec()])
        ..addVideo(mid: '1', codecs: [Vp8Codec()], extensions: _videoExts);
      final media = b.build().mediaList;
      expect(_ext(media[0]).keys, [SdpRtpExtension.midUri]);
      expect(_ext(media[1]), hasLength(4));
    });
  });

  group('answers', () {
    test('by default only mid / abs-send-time / transport-cc are echoed',
        () async {
      final pc = _pc();
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      final media = parseSdp((await pc.createAnswer()).sdp).mediaList;
      expect(_ext(media[0]), {SdpRtpExtension.midUri: 1});
      expect(_ext(media[1]), {SdpRtpExtension.midUri: 1});
    });

    test('configured extensions are echoed with the offer ids', () async {
      final pc = _pc(configured: true);
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      final media = parseSdp((await pc.createAnswer()).sdp).mediaList;
      expect(_ext(media[0]), {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.audioLevelUri: 5,
      });
      expect(_ext(media[1]), {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.ridUri: 10,
        SdpRtpExtension.repairedRidUri: 11,
        SdpRtpExtension.dependencyDescriptorUri: 12,
      });
    });

    test('an audio-only extension is not accepted in a video section',
        () async {
      // Offer audio-level on the video section; only audio allows it.
      final pc = _pc(configured: true);
      final offer = _offer.replaceFirst(
          'a=extmap:12 ${SdpRtpExtension.dependencyDescriptorUri}\r\n',
          'a=extmap:12 ${SdpRtpExtension.audioLevelUri}\r\n');
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, offer));
      final video = parseSdp((await pc.createAnswer()).sdp).mediaList[1];
      expect(_ext(video).containsKey(SdpRtpExtension.audioLevelUri), isFalse);
    });
  });

  group('negotiatedExtensions', () {
    test('are empty before negotiation', () {
      final pc = _pc(configured: true);
      final t = pc.addTransceiver(trackOrKind: MediaKind.video);
      expect(t.negotiatedExtensions, isEmpty);
    });

    test('answerer: taken from our applied answer', () async {
      final pc = _pc(configured: true);
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.offer, _offer));
      await pc.setLocalDescription(await pc.createAnswer());
      final video = pc.getTransceivers()[1];
      expect(video.negotiatedExtensions[SdpRtpExtension.ridUri], 10);
      expect(video.negotiatedExtensions[SdpRtpExtension.midUri], 1);
      expect(pc.getTransceivers()[0]
          .negotiatedExtensions[SdpRtpExtension.audioLevelUri], 5);
    });

    test('offerer: taken from the remote answer', () async {
      final pc = _pc(configured: true);
      final t = pc.addTransceiver(trackOrKind: MediaKind.video);
      await pc.setLocalDescription(await pc.createOffer());
      final answer = SdpAnswerBuilder(
        offer: parseSdp(pc.localDescription!.sdp),
        identity: _identity,
        supportedCodecs: [Vp8Codec()],
        supportedExtensions: {
          SdpRtpExtension.midUri,
          SdpRtpExtension.ridUri,
        },
        dtlsRole: DtlsSetup.active,
      ).toSdp();
      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.answer, answer));
      expect(t.negotiatedExtensions, {
        SdpRtpExtension.midUri: 1,
        SdpRtpExtension.ridUri: 4,
      });
    });
  });
}
