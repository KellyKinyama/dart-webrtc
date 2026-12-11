// W10 — ICE restart.

import 'dart:io';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _fp =
    'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99\r\n';

String _remoteOffer(String ufrag) =>
    'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=group:BUNDLE 0\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:$ufrag\r\na=ice-pwd:0123456789abcdef012345\r\n$_fp'
    'a=setup:actpass\r\na=mid:0\r\na=sendrecv\r\na=rtcp-mux\r\n'
    'a=rtpmap:111 opus/48000/2\r\n';

(String, String) _creds(String sdp) {
  final m = parseSdp(sdp).mediaList.first;
  return ('${m['iceUfrag']}', '${m['icePwd']}');
}

Future<RTCPeerConnection> _offering() async {
  final pc =
      RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
  addTearDown(pc.close);
  pc.addTransceiver(trackOrKind: MediaKind.audio);
  return pc;
}

void main() {
  test('plain re-offers keep the ICE credentials', () async {
    final pc = await _offering();
    final a = _creds((await pc.createOffer()).sdp);
    final b = _creds((await pc.createOffer()).sdp);
    expect(b, a);
  });

  test('createOffer(iceRestart: true) uses new credentials', () async {
    final pc = await _offering();
    final (u1, p1) = _creds((await pc.createOffer()).sdp);
    final (u2, p2) = _creds((await pc.createOffer(iceRestart: true)).sdp);
    expect(u2, isNot(u1));
    expect(p2, isNot(p1));
    expect(u2.length, greaterThanOrEqualTo(4));
    expect(p2.length, greaterThanOrEqualTo(22));
  });

  test('restartIce() fires negotiation-needed and restarts the next offer',
      () async {
    final pc = await _offering();
    final before = _creds((await pc.createOffer()).sdp);
    await Future<void>.delayed(Duration.zero);
    var fired = 0;
    pc.onNegotiationNeeded = () => fired++;
    pc.restartIce();
    await Future<void>.delayed(Duration.zero);
    expect(fired, 1);
    final after = _creds((await pc.createOffer()).sdp);
    expect(after.$1, isNot(before.$1));
    // Only that one offer restarts.
    expect(_creds((await pc.createOffer()).sdp), after);
  });

  test('applying a restarted offer updates the transport STUN password',
      () async {
    final pc = await _offering();
    final transport = await pc.bind(InternetAddress.loopbackIPv4, 0);
    await pc.setLocalDescription(await pc.createOffer());
    final (_, oldPwd) = _creds(pc.localDescription!.sdp);
    expect(transport.stunPassword, oldPwd);

    final restarted = await pc.createOffer(iceRestart: true);
    await pc.setLocalDescription(restarted);
    expect(transport.stunPassword, _creds(restarted.sdp).$2);
    expect(transport.stunPassword, isNot(oldPwd));
  });

  test('a remote ICE restart gets new local credentials in our answer',
      () async {
    final pc =
        RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
    addTearDown(pc.close);
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, _remoteOffer('aaaa')));
    final first = await pc.createAnswer();
    await pc.setLocalDescription(first);

    // Same remote ufrag: not a restart.
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, _remoteOffer('aaaa')));
    final second = await pc.createAnswer();
    await pc.setLocalDescription(second);
    expect(_creds(second.sdp), _creds(first.sdp));

    // New remote ufrag: restart.
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, _remoteOffer('bbbb')));
    final third = await pc.createAnswer();
    expect(_creds(third.sdp).$1, isNot(_creds(first.sdp).$1));
    expect(_creds(third.sdp).$2, isNot(_creds(first.sdp).$2));
    await pc.setLocalDescription(third);

    // The next ordinary renegotiation keeps the restarted credentials.
    await pc.setRemoteDescription(
        RTCSessionDescription(RTCSdpType.offer, _remoteOffer('bbbb')));
    expect(_creds((await pc.createAnswer()).sdp), _creds(third.sdp));
  });

  test('an explicit bind(stunPassword:) is left alone by restarts', () async {
    final pc = await _offering();
    final transport = await pc.bind(InternetAddress.loopbackIPv4, 0,
        stunPassword: 'fixed-password-0123456789');
    await pc.setLocalDescription(await pc.createOffer(iceRestart: true));
    expect(transport.stunPassword, 'fixed-password-0123456789');
  });
}
