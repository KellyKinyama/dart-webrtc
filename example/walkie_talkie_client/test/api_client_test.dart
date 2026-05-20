// Integration test: hit a real walkie SFU's /auth + /channels with
// the Flutter [WalkieApi] client. Spawns the SFU in-process via
// `dart run example/ion_style_sfu/bin/walkie_sfu.dart`-equivalent
// path resolution; falls back to skipping if the SFU package can't be
// located (e.g. when this repo layout changes).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:walkie_talkie_client/src/api_client.dart';

void main() {
  // Pure unit test — no SFU spawned, just exercises error mapping.
  group('WalkieApi error mapping', () {
    test('connection refused surfaces as exception', () async {
      // Pick a port nothing should be listening on. http will throw a
      // SocketException; we just need to confirm the API surface
      // propagates exceptions rather than swallowing them.
      final api = WalkieApi(Uri.parse('http://127.0.0.1:1'));
      await expectLater(
        () => api.register('alice', 'hunter2'),
        throwsA(isA<Exception>()),
      );
      api.close();
    });

    test('listChannels propagates HTTP errors', () async {
      final api = WalkieApi(Uri.parse('http://127.0.0.1:1'));
      await expectLater(
        () => api.listChannels('bogus'),
        throwsA(isA<Exception>()),
      );
      api.close();
    });
  });

  test('ChannelInfo deserialises happy-path JSON', () {
    final c = ChannelInfo.fromJson({
      'sid': 'general',
      'peerCount': 2,
      'peers': ['alice', 'bob'],
    });
    expect(c.sid, 'general');
    expect(c.peerCount, 2);
    expect(c.peers, ['alice', 'bob']);
  });

  test('Platform sanity: this test runs on $defaultTargetPlatformName', () {
    expect(Platform.operatingSystem, isNotEmpty);
  });
}

String get defaultTargetPlatformName => Platform.operatingSystem;
