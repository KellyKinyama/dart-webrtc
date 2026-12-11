// W12 — one UDP socket shared by many RTCPeerConnections (ICE ufrag demux).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/src/stun/stun_server.dart' as stun;
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

var _seed = 0;

Uint8List _binding(String username, String pwd) {
  final txid = Uint8List(stun.stunTransactionIdSize);
  _seed++;
  for (var i = 0; i < txid.length; i++) {
    txid[i] = (i * 17 + _seed) & 0xff;
  }
  return stun.StunMessage(
    messageType: stun.StunMessageType.bindingRequest,
    transactionId: txid,
    attributes: {
      stun.StunAttributeType.username: stun.StunAttribute(
          stun.StunAttributeType.username,
          Uint8List.fromList(username.codeUnits)),
    },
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

(String, String) _creds(RTCPeerConnection pc) {
  final m = parseSdp(pc.localDescription!.sdp).mediaList.first;
  return ('${m['iceUfrag']}', '${m['icePwd']}');
}

/// A PC bound to [mux] with an applied local offer.
Future<(RTCPeerConnection, RtcUdpTransport)> _pcOn(RtcUdpMux mux) async {
  final pc =
      RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
  addTearDown(pc.close);
  pc.addTransceiver(trackOrKind: MediaKind.audio);
  final t = await pc.bindMux(mux);
  await pc.setLocalDescription(await pc.createOffer());
  return (pc, t);
}

void main() {
  late RtcUdpMux mux;
  late RawDatagramSocket client;

  setUp(() async {
    mux = await RtcUdpMux.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(mux.close);
    client = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(client.close);
  });

  test('connections on one mux share its port', () async {
    final (pc1, t1) = await _pcOn(mux);
    final (pc2, t2) = await _pcOn(mux);
    expect(t1.port, mux.port);
    expect(t2.port, mux.port);
    for (final pc in [pc1, pc2]) {
      final cands = (parseSdp(pc.localDescription!.sdp).mediaList.first[
              'candidates'] as List)
          .cast<Map>();
      expect(cands.single['port'], mux.port);
    }
  });

  test('binding requests are routed by the local ufrag', () async {
    final (pc1, t1) = await _pcOn(mux);
    final (pc2, t2) = await _pcOn(mux);
    final (u1, p1) = _creds(pc1);
    final (u2, p2) = _creds(pc2);

    client.send(_binding('$u2:remote', p2), mux.address, mux.port);
    await _waitFor(() => t2.peers.isNotEmpty);
    expect(t1.peers, isEmpty);
    expect(mux.transportFor(client.address, client.port), same(t2));

    final other =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(other.close);
    other.send(_binding('$u1:remote', p1), mux.address, mux.port);
    await _waitFor(() => t1.peers.isNotEmpty);
    expect(t2.peers, hasLength(1));
  });

  test('a request signed with another connection\'s password is dropped',
      () async {
    final (pc1, t1) = await _pcOn(mux);
    final (pc2, t2) = await _pcOn(mux);
    client.send(
        _binding('${_creds(pc1).$1}:remote', _creds(pc2).$2), mux.address,
        mux.port);
    await _settle();
    expect(t1.peers, isEmpty);
    expect(t2.peers, isEmpty);
    // Knowing the ufrag without the password must not pin the address.
    expect(mux.transportFor(client.address, client.port), isNull);
  });

  test('an unknown ufrag is dropped', () async {
    final (pc1, t1) = await _pcOn(mux);
    client.send(_binding('nope:remote', _creds(pc1).$2), mux.address, mux.port);
    await _settle();
    expect(t1.peers, isEmpty);
    expect(mux.transportFor(client.address, client.port), isNull);
  });

  test('an ICE restart re-registers the new ufrag', () async {
    final (pc, t) = await _pcOn(mux);
    final (oldUfrag, _) = _creds(pc);
    await pc.setLocalDescription(await pc.createOffer(iceRestart: true));
    final (newUfrag, newPwd) = _creds(pc);
    expect(newUfrag, isNot(oldUfrag));

    client.send(_binding('$oldUfrag:remote', newPwd), mux.address, mux.port);
    await _settle();
    expect(t.peers, isEmpty);
    client.send(_binding('$newUfrag:remote', newPwd), mux.address, mux.port);
    await _waitFor(() => t.peers.isNotEmpty);
  });

  test('closing one connection leaves the socket and the others alive',
      () async {
    final (pc1, t1) = await _pcOn(mux);
    final (pc2, t2) = await _pcOn(mux);
    final (u2, p2) = _creds(pc2);
    final (u1, p1) = _creds(pc1);
    pc1.close();
    await _settle();
    final old = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(old.close);
    old.send(_binding('$u1:remote', p1), mux.address, mux.port);
    client.send(_binding('$u2:remote', p2), mux.address, mux.port);
    await _waitFor(() => t2.peers.isNotEmpty);
    expect(t1.peers, isEmpty);
    expect(mux.transportFor(old.address, old.port), isNull,
        reason: 'a closed connection\'s ufrag no longer routes');
  });

  test('STUN responses reach the transport that sent the query', () async {
    final (_, t) = await _pcOn(mux);
    // A fake STUN server answering with XOR-MAPPED-ADDRESS 203.0.113.9:4242.
    final server =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((e) {
      if (e != RawSocketEvent.read) return;
      final dg = server.receive();
      if (dg == null) return;
      final req = stun.StunMessage.decode(dg.data);
      final resp = stun.StunMessage(
        messageType: stun.StunMessageType.bindingSuccessResponse,
        transactionId: req.transactionId,
        attributes: {
          stun.StunAttributeType.xorMappedAddress:
              stun.createXorMappedAddressAttribute(
                  InternetAddress('203.0.113.9'), 4242, req.transactionId),
        },
      );
      server.send(resp.encode(), dg.address, dg.port);
    });
    final mapped = await t
        .queryStunBinding(InternetAddress.loopbackIPv4, server.port)
        .timeout(const Duration(seconds: 2));
    expect(mapped.ip.address, '203.0.113.9');
    expect(mapped.port, 4242);
  });

  test('mux.close closes every transport', () async {
    final (_, t) = await _pcOn(mux);
    await mux.close();
    expect(
        () => t.queryStunBinding(InternetAddress.loopbackIPv4, 3478),
        throwsStateError);
  });
}
