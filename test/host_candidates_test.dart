// W11 — host candidates for every interface / announced address.

import 'dart:io';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

Future<(List<RTCIceCandidate>, List<Map>)> _bind(
  InternetAddress address, {
  InternetAddress? announceAddress,
  List<InternetAddress>? announceAddresses,
}) async {
  final pc =
      RTCPeerConnection(RTCConfiguration(defaultAudioCodecs: [OpusCodec()]));
  addTearDown(pc.close);
  pc.addTransceiver(trackOrKind: MediaKind.audio);
  final events = <RTCIceCandidate>[];
  pc.onIceCandidate = (c) {
    if (c != null) events.add(c);
  };
  await pc.bind(address, 0,
      announceAddress: announceAddress, announceAddresses: announceAddresses);
  await Future<void>.delayed(const Duration(milliseconds: 50));
  final sdp = parseSdp((await pc.createOffer()).sdp);
  final cands = (sdp.mediaList.first['candidates'] as List).cast<Map>();
  return (events.where((c) => c.candidate.contains('typ host')).toList(), cands);
}

String _ip(RTCIceCandidate c) => c.candidate.split(' ')[4];

void main() {
  test('a specific bind address gives exactly that host candidate', () async {
    final (events, sdp) = await _bind(InternetAddress.loopbackIPv4);
    expect(events.map(_ip), ['127.0.0.1']);
    expect(sdp.map((c) => c['ip']), ['127.0.0.1']);
  });

  test('a single announceAddress still wins', () async {
    final (events, sdp) = await _bind(InternetAddress.anyIPv4,
        announceAddress: InternetAddress('192.0.2.10'));
    expect(events.map(_ip), ['192.0.2.10']);
    expect(sdp.map((c) => c['ip']), ['192.0.2.10']);
  });

  test('announceAddresses gives one candidate each, in priority order',
      () async {
    final (events, sdp) = await _bind(InternetAddress.anyIPv4,
        announceAddresses: [
          InternetAddress('192.0.2.10'),
          InternetAddress('198.51.100.7'),
        ]);
    expect(events.map(_ip), ['192.0.2.10', '198.51.100.7']);
    expect(sdp.map((c) => c['ip']), ['192.0.2.10', '198.51.100.7']);
    final foundations = sdp.map((c) => '${c['foundation']}').toSet();
    expect(foundations, hasLength(2));
    final prios = sdp.map((c) => c['priority'] as int).toList();
    expect(prios[0], greaterThan(prios[1]));
    expect(sdp.map((c) => c['port']).toSet(), hasLength(1));
  });

  test('a wildcard bind advertises the interface addresses, never 0.0.0.0',
      () async {
    final expected = [
      for (final i in await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLinkLocal: false))
        for (final a in i.addresses)
          if (!a.isLoopback) a.address,
    ];
    final (events, sdp) = await _bind(InternetAddress.anyIPv4);
    final ips = sdp.map((c) => '${c['ip']}').toList();
    expect(ips, isNot(contains('0.0.0.0')));
    expect(events.map(_ip), ips);
    if (expected.isEmpty) {
      expect(ips, ['127.0.0.1'], reason: 'loopback fallback');
    } else {
      expect(ips, expected);
    }
  });
}
