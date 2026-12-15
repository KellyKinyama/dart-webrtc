@Tags(['e2e'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:walkie_talkie_client/src/api_client.dart';
import 'package:walkie_talkie_client/src/signaling.dart';
import 'package:walkie_talkie_client/src/walkie_peer.dart';

/// Two WalkiePeers on a live walkie SFU: alice talks with her camera on,
/// bob must receive her audio and decoded video. Needs a running SFU, a
/// camera, a microphone and dart-usermedia's native library:
///
/// ```
/// WALKIE_SFU=http://IP:9090 USERMEDIA_FFI_PATH=.../usermedia_ffi/build \
///   flutter test test/sfu_e2e_test.dart
/// ```
void main() {
  final base = Platform.environment['WALKIE_SFU'];

  test('alice talks with video, bob receives both', () async {
    if (base == null) {
      markTestSkipped('set WALKIE_SFU=http://host:port to run');
      return;
    }
    final api = WalkieApi(Uri.parse(base));
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final alice = await api.register('alice$stamp', 'pw-$stamp');
    final bob = await api.register('bob$stamp', 'pw-$stamp');
    const channel = 'e2e';

    Uri ws(String token) {
      final b = Uri.parse(base);
      return Uri(
        scheme: 'ws',
        host: b.host,
        port: b.port,
        path: '/ws/$channel',
        queryParameters: {'token': token},
      );
    }

    WalkiePeer peer(AuthResult a) => WalkiePeer(
          signaling: SignalingChannel(ws(a.token)),
          uid: a.uid,
          channelSid: channel,
        )..onError = (m) => printOnFailure('${a.uid}: $m');

    final a = peer(alice);
    final b = peer(bob);
    addTearDown(a.close);
    addTearDown(b.close);

    final connected = <WalkiePeer, bool>{};
    Future<void> up(WalkiePeer p) {
      final c = Completer<void>();
      p.onConnectionStateChanged = (ok) {
        connected[p] = ok;
        if (ok && !c.isCompleted) c.complete();
      };
      return c.future.timeout(const Duration(seconds: 20));
    }

    final aUp = up(a), bUp = up(b);
    await a.connect();
    await b.connect();
    await Future.wait([aUp, bUp]);

    a.pushToTalk();
    await a.enableCamera();

    // Bob sees alice with video, and her frames decode.
    var frames = 0;
    RemoteSpeaker? aliceAtBob;
    StreamSubscription<Object?>? sub;
    final gotVideo = Completer<void>();
    b.onRemotesChanged = (remotes) {
      for (final r in remotes) {
        if (r.uid != alice.uid) continue;
        aliceAtBob = r;
        if (r.hasVideo && r.video != null && sub == null) {
          sub = r.video!.listen((_) {
            if (++frames >= 20 && !gotVideo.isCompleted) gotVideo.complete();
          });
        }
      }
    };
    await gotVideo.future.timeout(const Duration(seconds: 30));
    await sub?.cancel();

    expect(frames, greaterThanOrEqualTo(20));
    // Renegotiating for the camera must not drop the connection state.
    expect(connected[a], isTrue);
    expect(connected[b], isTrue);
    // Push-to-talk is held: alice's Opus packets reach bob's player.
    expect(aliceAtBob?.lastAudioAt, isNotNull, reason: 'no audio from alice');
    expect(
      DateTime.now().difference(aliceAtBob!.lastAudioAt!),
      lessThan(const Duration(seconds: 1)),
    );
  }, timeout: const Timeout(Duration(seconds: 90)));
}
