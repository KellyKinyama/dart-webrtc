// W10b — DTLS/SRTP state follows a peer that moves to a new address
// (ICE restart / network change), for single-remote transports.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/srtp/protection_profiles.dart';
import 'package:pure_dart_webrtc/src/srtp/srtp_context.dart';
import 'package:pure_dart_webrtc/src/stun/stun_server.dart' as stun;
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

const _password = 'test-pwd-peer-migration';
var _seed = 0;

Uint8List _binding({required bool useCandidate, String pwd = _password}) {
  final txid = Uint8List(stun.stunTransactionIdSize);
  _seed++;
  for (var i = 0; i < txid.length; i++) {
    txid[i] = (i * 31 + _seed) & 0xff;
  }
  final attrs = <stun.StunAttributeType, stun.StunAttribute>{
    stun.StunAttributeType.username: stun.StunAttribute(
        stun.StunAttributeType.username,
        Uint8List.fromList('local:remote'.codeUnits)),
    if (useCandidate)
      stun.StunAttributeType.useCandidate: stun.StunAttribute(
          stun.StunAttributeType.useCandidate, Uint8List(0)),
  };
  return stun.StunMessage(
    messageType: stun.StunMessageType.bindingRequest,
    transactionId: txid,
    attributes: attrs,
  ).encode(password: pwd);
}

Future<void> _waitFor(bool Function() p) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!p()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 150));

/// A transport with one secured peer behind socket [a].
Future<(RtcUdpTransport, RawDatagramSocket, RtcPeerTransport)> _securedPeer(
    {required bool migrate}) async {
  final pc = RTCPeerConnection();
  addTearDown(pc.close);
  final t = await pc.bind(InternetAddress.loopbackIPv4, 0,
      stunPassword: _password);
  t.migrateOnNomination = migrate;
  final a = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(a.close);
  a.send(_binding(useCandidate: true), t.address, t.port);
  await _waitFor(() => t.peers.isNotEmpty);
  final peer = t.peers.single
    ..srtp = SRTPContext(protectionProfile: ProtectionProfile.aes_128_gcm);
  return (t, a, peer);
}

void main() {
  test('RTCPeerConnection.bind enables migration', () async {
    final pc = RTCPeerConnection();
    addTearDown(pc.close);
    final t = await pc.bind(InternetAddress.loopbackIPv4, 0);
    expect(t.migrateOnNomination, isTrue);
  });

  test('a nominated check from a new address takes over the secured peer',
      () async {
    final (t, _, peer) = await _securedPeer(migrate: true);
    final migrated = <RtcPeerTransport>[];
    t.onPeerMigrated = migrated.add;

    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => migrated.isNotEmpty);

    expect(migrated.single, same(peer), reason: 'same DTLS/SRTP state');
    expect(t.peers, [same(peer)]);
    expect(peer.remotePort, b.port);
    expect(peer.isSecure, isTrue);
    expect(peer.nominated, isTrue);
  });

  test('without USE-CANDIDATE a new address is only a candidate', () async {
    final (t, a, peer) = await _securedPeer(migrate: true);
    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: false), t.address, t.port);
    await _waitFor(() => t.peers.length == 2);
    expect(peer.remotePort, a.port);
  });

  test('a check with a bad password never migrates', () async {
    final (t, a, peer) = await _securedPeer(migrate: true);
    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: true, pwd: 'wrong-password-12345'),
        t.address, t.port);
    await _settle();
    expect(peer.remotePort, a.port);
    expect(t.peers, [same(peer)]);
  });

  test('migration is off by default for raw transports', () async {
    final (t, a, peer) = await _securedPeer(migrate: false);
    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => t.peers.length == 2);
    expect(peer.remotePort, a.port);
  });

  test('with two secured peers the owner is ambiguous: no migration',
      () async {
    final (t, a, peer) = await _securedPeer(migrate: false);
    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => t.peers.length == 2);
    t.peers.firstWhere((p) => !identical(p, peer)).srtp =
        SRTPContext(protectionProfile: ProtectionProfile.aes_128_gcm);
    t.migrateOnNomination = true;

    final c = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(c.close);
    c.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => t.peers.length == 3);
    expect(peer.remotePort, a.port);
  });

  test('the peer moves back when the old address is nominated again',
      () async {
    final (t, a, peer) = await _securedPeer(migrate: true);
    final b = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(b.close);
    b.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => peer.remotePort == b.port);
    a.send(_binding(useCandidate: true), t.address, t.port);
    await _waitFor(() => peer.remotePort == a.port);
    expect(t.peers, [same(peer)]);
  });
}
