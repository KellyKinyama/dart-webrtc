// W5 — renegotiation on a live RTCPeerConnection.

import 'dart:io';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _identity = IceDtlsParams(
  iceUfrag: 'rmte',
  icePwd: '0123456789abcdef0123456789ab',
  fingerprintHash:
      'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99',
);

String _section(String type, String mid, String dir, {String msid = ''}) {
  final codec = type == 'audio'
      ? 'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
      : 'm=video 9 UDP/TLS/RTP/SAVPF 96\r\n';
  final rtpmap = type == 'audio'
      ? 'a=rtpmap:111 opus/48000/2\r\n'
      : 'a=rtpmap:96 VP8/90000\r\n';
  return '${codec}c=IN IP4 0.0.0.0\r\n'
      'a=ice-ufrag:rmte\r\na=ice-pwd:0123456789abcdef012345\r\n'
      'a=fingerprint:sha-256 ${_identity.fingerprintHash}\r\n'
      'a=setup:actpass\r\na=mid:$mid\r\na=$dir\r\na=rtcp-mux\r\n'
      '${msid.isEmpty ? '' : 'a=msid:$msid\r\n'}$rtpmap';
}

String _offer(List<String> sections) =>
    'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE ${List.generate(sections.length, (i) => '$i').join(' ')}\r\n'
    '${sections.join()}';

/// A connection that answered [offer] and completed (fake) DTLS.
Future<(RTCPeerConnection, RtcUdpTransport)> _connected(String offer) async {
  final pc = RTCPeerConnection(RTCConfiguration(
    defaultAudioCodecs: [OpusCodec()],
    defaultVideoCodecs: [Vp8Codec()],
  ));
  addTearDown(pc.close);
  final transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
  await pc.setRemoteDescription(RTCSessionDescription(RTCSdpType.offer, offer));
  await pc.setLocalDescription(await pc.createAnswer());
  transport.onSecure!(RtcPeerTransport(
    remoteAddress: InternetAddress.loopbackIPv4,
    remotePort: 9,
    dtlsSession: DtlsSession(serverCert: pc.certificate, sendRaw: (_) {}),
  ));
  return (pc, transport);
}

/// Let the remote side answer our current local offer.
Future<void> _remoteAnswers(RTCPeerConnection pc) async {
  final answer = SdpAnswerBuilder(
    offer: parseSdp(pc.localDescription!.sdp),
    identity: _identity,
    supportedCodecs: [OpusCodec(), Vp8Codec()],
    dtlsRole: DtlsSetup.active,
  ).toSdp();
  await pc.setRemoteDescription(
      RTCSessionDescription(RTCSdpType.answer, answer));
}

void main() {
  test('a transceiver added after DTLS can send RTP and RTCP', () async {
    final (pc, _) = await _connected(_offer([_section('audio', '0', 'sendrecv')]));
    final t = pc.addTransceiver(
        trackOrKind: MediaStreamTrack(kind: MediaKind.video),
        direction: RTCRtpTransceiverDirection.sendonly);
    await pc.setLocalDescription(await pc.createOffer());
    await _remoteAnswers(pc);
    expect(t.sender.sendHook, isNotNull);
    expect(t.sender.rtcpHook, isNotNull);
    expect(t.receiver.rtcpHook, isNotNull);
  });

  test('a section added by a remote re-offer after DTLS can send RTCP',
      () async {
    final (pc, _) =
        await _connected(_offer([_section('audio', '0', 'sendonly')]));
    await pc.setRemoteDescription(RTCSessionDescription(
        RTCSdpType.offer,
        _offer([
          _section('audio', '0', 'sendonly'),
          _section('video', '1', 'sendonly'),
        ])));
    await pc.setLocalDescription(await pc.createAnswer());
    final video = pc.getTransceivers()[1];
    expect(video.receiver.rtcpHook, isNotNull);
    expect(video.sender.sendHook, isNotNull);
  });

  test('onTrack fires once per track across renegotiations', () async {
    final pc = RTCPeerConnection(RTCConfiguration(
      defaultAudioCodecs: [OpusCodec()],
      defaultVideoCodecs: [Vp8Codec()],
    ));
    addTearDown(pc.close);
    final kinds = <MediaKind>[];
    pc.onTrack = (e) => kinds.add(e.track.kind);

    await pc.setRemoteDescription(RTCSessionDescription(
        RTCSdpType.offer, _offer([_section('audio', '0', 'sendonly')])));
    await pc.setLocalDescription(await pc.createAnswer());
    expect(kinds, [MediaKind.audio]);

    await pc.setRemoteDescription(RTCSessionDescription(
        RTCSdpType.offer,
        _offer([
          _section('audio', '0', 'sendonly'),
          _section('video', '1', 'sendonly'),
        ])));
    await pc.setLocalDescription(await pc.createAnswer());
    expect(kinds, [MediaKind.audio, MediaKind.video]);
  });

  test('onTrack does not fire for a section the remote does not send',
      () async {
    final pc = RTCPeerConnection(
        RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
    addTearDown(pc.close);
    var fired = 0;
    pc.onTrack = (_) => fired++;
    await pc.setRemoteDescription(RTCSessionDescription(
        RTCSdpType.offer, _offer([_section('audio', '0', 'recvonly')])));
    expect(fired, 0);
  });

  test('onTrack does not fire for a section disabled with port 0', () async {
    final pc = RTCPeerConnection(
        RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
    addTearDown(pc.close);
    var fired = 0;
    pc.onTrack = (_) => fired++;
    final disabled = _offer([_section('audio', '0', 'sendonly')])
        .replaceFirst('m=audio 9 ', 'm=audio 0 ');
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, disabled));
    expect(fired, 0);
  });

  test('a section that stops and resumes sending fires onTrack again',
      () async {
    final pc = RTCPeerConnection(
        RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
    addTearDown(pc.close);
    var fired = 0;
    pc.onTrack = (_) => fired++;
    for (final dir in ['sendonly', 'inactive', 'sendonly']) {
      await pc.setRemoteDescription(RTCSessionDescription(
          RTCSdpType.offer, _offer([_section('audio', '0', dir)])));
      await pc.setLocalDescription(await pc.createAnswer());
    }
    expect(fired, 2);
  });

  test('onTrack streams carry the remote msid stream id', () async {
    final pc = RTCPeerConnection(
        RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]));
    addTearDown(pc.close);
    final ids = <String>[];
    pc.onTrack = (e) => ids.add(e.streams.single.id);
    await pc.setRemoteDescription(RTCSessionDescription(
        RTCSdpType.offer,
        _offer([_section('video', '0', 'sendonly', msid: 'cam-1 t1')])));
    expect(ids, ['cam-1']);
  });

  test('renegotiating a connected PC keeps it connected', () async {
    final (pc, _) =
        await _connected(_offer([_section('audio', '0', 'sendrecv')]));
    expect(pc.connectionState, RTCPeerConnectionState.connected);
    final states = <RTCPeerConnectionState>[];
    pc.onConnectionStateChange = states.add;
    final ice = <RTCIceConnectionState>[];
    pc.onIceConnectionStateChange = ice.add;

    pc.addTransceiver(trackOrKind: MediaKind.video);
    await pc.setLocalDescription(await pc.createOffer());
    await _remoteAnswers(pc);

    expect(pc.connectionState, RTCPeerConnectionState.connected);
    expect(pc.iceConnectionState, RTCIceConnectionState.connected);
    expect(states, isEmpty);
    expect(ice, isEmpty);
  });
}
