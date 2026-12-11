// DtlsSrtpEndpoint against dart-webrtc's DtlsClient (the browser).
// ignore_for_file: implementation_imports
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_termination/media_termination.dart';
import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

/// An endpoint on a loopback socket, for one client.
final class _Anchor {
  _Anchor._(this.socket);

  final RawDatagramSocket socket;
  late final DtlsSrtpEndpoint endpoint;
  final connected = Completer<void>();

  static Future<_Anchor> start({
    bool verifyPeer = true,
    List<int> profiles = const [SrtpProfile.aes128CmHmacSha1_80],
  }) async {
    final a = _Anchor._(await RawDatagramSocket.bind(_lo, 0));
    final out = Queue<Uint8List>();
    InternetAddress? peer;
    var peerPort = 0;
    void pump() {
      // Windows refuses some back-to-back sends; retry shortly.
      while (out.isNotEmpty) {
        if (a.socket.send(out.first, peer!, peerPort) == 0) {
          Timer(const Duration(milliseconds: 2), pump);
          return;
        }
        out.removeFirst();
      }
    }

    a.endpoint = DtlsSrtpEndpoint(
      DtlsIdentity(),
      (b) {
        out.add(b);
        if (out.length == 1) pump();
      },
      verifyPeer: verifyPeer,
      srtpProfiles: profiles,
    )..onConnected = () => a.connected.complete();
    a.socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = a.socket.receive()) != null) {
        peer = d!.address;
        peerPort = d.port;
        unawaited(a.endpoint.handleDtls(d.data));
      }
    });
    return a;
  }
}

Uint8List _rtp(int seq) {
  final p = ByteData(60)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(8, 0xabc);
  return p.buffer.asUint8List()..fillRange(12, 60, 0x5a);
}

void main() {
  test('AES-CM keys, checked against the fingerprint; SRTP both ways',
      () async {
    final anchor = await _Anchor.start();
    addTearDown(anchor.socket.close);
    final browser = DtlsIdentity();
    anchor.endpoint.expectFingerprint(browser.fingerprint);
    final client =
        DtlsClient(_lo, anchor.socket.port, certificate: browser.certificate);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await anchor.connected.future.timeout(const Duration(seconds: 5));

    expect(client.srtpProfile, SrtpProfile.aes128CmHmacSha1_80);
    final keys = anchor.endpoint.keys!;
    expect(keys.profile, SrtpProfile.aes128CmHmacSha1_80);
    // RFC 5764 §4.2: client key, server key, client salt, server salt.
    final m = client.exportKeyingMaterial(60);
    expect(keys.remoteKey, m.sublist(0, 16));
    expect(keys.localKey, m.sublist(16, 32));
    expect(keys.remoteSalt, m.sublist(32, 46));
    expect(keys.localSalt, m.sublist(46, 60));

    // The browser's side of SRTP, from its own export.
    const suite = SrtpSuite.aesCm128HmacSha1_80;
    final browserOut = SrtpContext(
        suite, SrtpKeyMaterial(m.sublist(0, 16), m.sublist(32, 46)));
    final browserIn = SrtpContext(
        suite, SrtpKeyMaterial(m.sublist(16, 32), m.sublist(46, 60)));
    expect(await anchor.endpoint.decryptRtp(browserOut.protectRtp(_rtp(1))),
        _rtp(1));
    expect(browserIn.unprotectRtp(await anchor.endpoint.encryptRtp(_rtp(2))),
        _rtp(2));
    await expectLater(
        anchor.endpoint.decryptRtp(_rtp(3)), throwsFormatException);
  });

  test('keys wait for the fingerprint when the SDP comes late', () async {
    final anchor = await _Anchor.start();
    addTearDown(anchor.socket.close);
    final browser = DtlsIdentity();
    final client =
        DtlsClient(_lo, anchor.socket.port, certificate: browser.certificate);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(anchor.endpoint.connected, isFalse);
    anchor.endpoint.expectFingerprint(browser.fingerprint.toLowerCase());
    await anchor.connected.future.timeout(const Duration(seconds: 5));
    expect(anchor.endpoint.connected, isTrue);
  });

  test('a certificate other than the announced one: no keys', () async {
    final anchor = await _Anchor.start();
    addTearDown(anchor.socket.close);
    anchor.endpoint.expectFingerprint(DtlsIdentity().fingerprint);
    final client = DtlsClient(_lo, anchor.socket.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(anchor.endpoint.connected, isFalse);
    expect(anchor.endpoint.failed, isTrue);
    expect(anchor.endpoint.failure, contains('a=fingerprint'));
    expect(anchor.endpoint.keys, isNull);
  });

  test('a re-INVITE with another fingerprint ends the keys', () async {
    final anchor = await _Anchor.start();
    addTearDown(anchor.socket.close);
    final browser = DtlsIdentity();
    anchor.endpoint.expectFingerprint(browser.fingerprint);
    final client =
        DtlsClient(_lo, anchor.socket.port, certificate: browser.certificate);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await anchor.connected.future.timeout(const Duration(seconds: 5));
    anchor.endpoint.expectFingerprint(browser.fingerprint);
    expect(anchor.endpoint.connected, isTrue, reason: 'the same one');
    anchor.endpoint.expectFingerprint(DtlsIdentity().fingerprint);
    expect(anchor.endpoint.connected, isFalse);
    expect(anchor.endpoint.failed, isTrue);
  });

  test('without verifyPeer: GCM, no certificate check', () async {
    final anchor = await _Anchor.start(
      verifyPeer: false,
      profiles: const [SrtpProfile.aeadAes128Gcm],
    );
    addTearDown(anchor.socket.close);
    final client = DtlsClient(_lo, anchor.socket.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await anchor.connected.future.timeout(const Duration(seconds: 5));
    expect(anchor.endpoint.keys!.profile, SrtpProfile.aeadAes128Gcm);
    expect(anchor.endpoint.keys!.localSalt, hasLength(12));
  });
}
