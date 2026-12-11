// The browser side is dart-webrtc's own DTLS and SRTP clients.
// ignore_for_file: implementation_imports
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:pure_dart_webrtc/src/srtp/srtp_client.dart';
import 'package:rtpengine_dart/rtpengine_dart.dart';
import 'package:media_termination/media_termination.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

Future<void> settle([int ms = 200]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

int portOf(String sdp) =>
    int.parse(RegExp(r'm=audio (\d+)').firstMatch(sdp)![1]!);

String? attr(String sdp, String name) =>
    RegExp('^a=$name:(.*)\$', multiLine: true)
        .firstMatch(sdp.replaceAll('\r', ''))?[1];

/// The anchor's `a=crypto` in [sdp]: (tag, suite, key).
(int, SrtpSuite, SrtpKeyMaterial) cryptoOf(String sdp) {
  final p = attr(sdp, 'crypto')!.split(' ');
  return (
    int.parse(p[0]),
    SrtpSuite.fromSdpName(p[1])!,
    SrtpKeyMaterial.fromInline(p[2].substring(7))!,
  );
}

Uint8List rtp(int seq, {int ssrc = 0x1234, int fill = 0x55}) {
  final p = ByteData(172)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(4, seq * 160)
    ..setUint32(8, ssrc);
  return p.buffer.asUint8List()..fillRange(12, 172, fill);
}

/// An RTCP receiver report with no blocks.
Uint8List rr(int ssrc) => (ByteData(8)
      ..setUint8(0, 0x80)
      ..setUint8(1, 201)
      ..setUint16(2, 1)
      ..setUint32(4, ssrc))
    .buffer
    .asUint8List();

/// A SIP phone: RTP on an even port, RTCP on the next.
final class Phone {
  Phone._(this.rtp, this.rtcp) {
    for (final (socket, into) in [(rtp, got), (rtcp, gotRtcp)]) {
      socket.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          into.add(d!);
        }
      });
    }
  }

  static Future<Phone> open() async {
    for (;;) {
      final r = await RawDatagramSocket.bind(_lo, 0);
      try {
        return Phone._(r, await RawDatagramSocket.bind(_lo, r.port + 1));
      } on SocketException {
        r.close();
      }
    }
  }

  final RawDatagramSocket rtp;
  final RawDatagramSocket rtcp;
  final got = <Datagram>[];
  final gotRtcp = <Datagram>[];

  /// Its own SDES key.
  final key = SrtpKeyMaterial.random();

  String sdp({String proto = 'RTP/AVP', List<String>? crypto}) =>
      'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
      'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
      'm=audio ${rtp.port} $proto 0 101\r\n'
      'a=rtpmap:0 PCMU/8000\r\n'
      'a=rtpmap:101 telephone-event/8000\r\n'
      '${[
        for (final c in crypto ?? const <String>[]) 'a=crypto:$c\r\n'
      ].join()}';

  String get sdesSdp => sdp(
        proto: 'RTP/SAVP',
        crypto: ['1 AES_CM_128_HMAC_SHA1_80 inline:${key.inline}'],
      );

  /// Paced: Windows drops back-to-back sends on a raw socket.
  Future<void> send(Uint8List data, int port, {bool rtcp = false}) async {
    (rtcp ? this.rtcp : rtp).send(data, _lo, port);
    await settle(5);
  }

  void close() {
    rtp.close();
    rtcp.close();
  }
}

void main() {
  late MediaProxy proxy;
  late Phone a;
  late Phone b;
  var base = 47000;

  setUp(() async {
    base += 100;
    proxy = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base,
      portMax: base + 99,
    );
    a = await Phone.open();
    b = await Phone.open();
  });

  tearDown(() async {
    a.close();
    b.close();
    await proxy.close();
  });

  Map<Object?, Object?> legStats(String tag) =>
      (proxy.describe('c')!['legStats']! as Map)[tag] as Map;

  test('an SRTP phone calls a plain one: keys stay on the SRTP side', () async {
    final toB = await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdesSdp,
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
    );
    expect(toB, contains(' RTP/AVP 0 101\r\n'));
    expect(toB, isNot(contains('a=crypto')));
    final toA = await proxy.answer(
      callId: 'c',
      fromTag: 'a',
      toTag: 'b',
      sdp: b.sdp(),
    );
    expect(toA, contains(' RTP/SAVP 0 101\r\n'), reason: 'as offered');
    final (tag, suite, anchorKey) = cryptoOf(toA);
    expect(tag, 1);
    expect(suite, SrtpSuite.aesCm128HmacSha1_80);
    expect(anchorKey, isNot(a.key), reason: 'the anchor has its own key');
    final aSrtp = SrtpSession(suite: suite, local: a.key, remote: anchorKey);

    // A to B: decrypted.
    for (var i = 1; i <= 3; i++) {
      await a.send(aSrtp.outbound.protectRtp(rtp(i)), portOf(toA));
    }
    await a.send(aSrtp.outbound.protectRtcp(rr(0x1234)), portOf(toA) + 1,
        rtcp: true);
    // B to A: encrypted, RTCP on A's RTCP port.
    for (var i = 1; i <= 3; i++) {
      await b.send(rtp(i, ssrc: 0x9999, fill: 0x77), portOf(toB));
    }
    await b.send(rr(0x9999), portOf(toB) + 1, rtcp: true);
    await settle();

    expect([for (final d in b.got) d.data], [rtp(1), rtp(2), rtp(3)]);
    expect([for (final d in b.gotRtcp) d.data], [rr(0x1234)]);
    expect(a.got, hasLength(3));
    expect(aSrtp.inbound.unprotectRtp(a.got.first.data),
        rtp(1, ssrc: 0x9999, fill: 0x77));
    expect(a.gotRtcp, hasLength(1));
    expect(aSrtp.inbound.unprotectRtcp(a.gotRtcp.single.data), rr(0x9999));

    expect(legStats('a'), containsPair('sdes', true));
    expect(legStats('a'), containsPair('srtp', true));
    expect(legStats('a'), containsPair('sdesKeyed', true));
    expect(legStats('a'), containsPair('decryptFailures', 0));
    expect(legStats('b'), containsPair('sdes', false));

    // Garbage is counted and dropped.
    await a.send(rtp(4), portOf(toA));
    await settle();
    expect(b.got, hasLength(3));
    expect(legStats('a'), containsPair('decryptFailures', 1));
  });

  test('the answer takes the first suite the anchor supports', () async {
    final other = SrtpKeyMaterial.random();
    await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdp(proto: 'RTP/SAVP', crypto: [
        '1 AES_256_CM_HMAC_SHA1_80 inline:${other.inline}${other.inline}',
        '2 AES_CM_128_HMAC_SHA1_32 inline:${a.key.inline}|2^31',
        '3 AES_CM_128_HMAC_SHA1_80 inline:${other.inline}',
      ]),
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
    );
    final toA =
        await proxy.answer(callId: 'c', fromTag: 'a', toTag: 'b', sdp: b.sdp());
    final (tag, suite, anchorKey) = cryptoOf(toA);
    expect((tag, suite), (2, SrtpSuite.aesCm128HmacSha1_32));
    final aSrtp = SrtpSession(suite: suite, local: a.key, remote: anchorKey);
    await a.send(aSrtp.outbound.protectRtp(rtp(1)), portOf(toA));
    await settle();
    expect([for (final d in b.got) d.data], [rtp(1)]);
  });

  test('a plain phone calls an SRTP one: the anchor offers its key', () async {
    final toB = await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdp(),
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/SAVP'),
    );
    expect(toB, contains(' RTP/SAVP 0 101\r\n'));
    final (tag, suite, anchorKey) = cryptoOf(toB);
    expect((tag, suite), (1, SrtpSuite.aesCm128HmacSha1_80));
    final toA = await proxy.answer(
      callId: 'c',
      fromTag: 'a',
      toTag: 'b',
      sdp: b.sdesSdp,
      // MediaAnchor sends its flags on answers too: ignored there.
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/SAVP'),
    );
    expect(toA, contains(' RTP/AVP 0 101\r\n'), reason: 'as offered');
    expect(toA, isNot(contains('a=crypto')));
    final bSrtp = SrtpSession(suite: suite, local: b.key, remote: anchorKey);

    await b.send(bSrtp.outbound.protectRtp(rtp(1, fill: 0x11)), portOf(toB));
    await a.send(rtp(1, ssrc: 0x77, fill: 0x22), portOf(toA));
    await settle();
    expect([for (final d in a.got) d.data], [rtp(1, fill: 0x11)]);
    expect(b.got, hasLength(1));
    expect(bSrtp.inbound.unprotectRtp(b.got.single.data),
        rtp(1, ssrc: 0x77, fill: 0x22));
  });

  test('a re-INVITE with a new key keeps media flowing', () async {
    await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdesSdp,
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
    );
    final toA =
        await proxy.answer(callId: 'c', fromTag: 'a', toTag: 'b', sdp: b.sdp());
    final (_, suite, anchorKey) = cryptoOf(toA);
    await a.send(
      SrtpSession(suite: suite, local: a.key, remote: anchorKey)
          .outbound
          .protectRtp(rtp(1)),
      portOf(toA),
    );

    final newKey = SrtpKeyMaterial.random();
    await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdp(
        proto: 'RTP/SAVP',
        crypto: ['1 AES_CM_128_HMAC_SHA1_80 inline:${newKey.inline}'],
      ).replaceFirst('o=- 1 1', 'o=- 1 2'),
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
    );
    final toA2 =
        await proxy.answer(callId: 'c', fromTag: 'a', toTag: 'b', sdp: b.sdp());
    expect(cryptoOf(toA2).$3, anchorKey, reason: 'the anchor keeps its key');
    await a.send(
      SrtpSession(suite: suite, local: newKey, remote: anchorKey)
          .outbound
          .protectRtp(rtp(2)),
      portOf(toA2),
    );
    await settle();
    expect([for (final d in b.got) d.data], [rtp(1), rtp(2)]);
  });

  test('an SRTP phone and a WebRTC browser', () async {
    final browser = DtlsIdentity();
    final toBrowser = await proxy.offer(
      callId: 'c',
      fromTag: 'a',
      sdp: a.sdesSdp,
      flags: const OfferAnswerFlags(transportProtocol: 'UDP/TLS/RTP/SAVPF'),
    );
    expect(toBrowser, contains(' UDP/TLS/RTP/SAVPF 0 101\r\n'));
    expect(toBrowser, isNot(contains('a=crypto')));
    expect(attr(toBrowser, 'setup'), 'actpass');
    final toA = await proxy.answer(
      callId: 'c',
      fromTag: 'a',
      toTag: 'browser',
      sdp: 'v=0\r\no=- 7 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 0 101\r\nc=IN IP4 0.0.0.0\r\n'
          'a=mid:0\r\na=setup:active\r\na=rtcp-mux\r\n'
          'a=fingerprint:${browser.fingerprint}\r\n'
          'a=rtpmap:0 PCMU/8000\r\n',
    );
    expect(toA, contains(' RTP/SAVP 0 101\r\n'));
    for (final x in ['fingerprint', 'setup', 'rtcp-mux', 'ice-']) {
      expect(toA, isNot(contains('a=$x')), reason: x);
    }
    final (_, suite, anchorKey) = cryptoOf(toA);
    final aSrtp = SrtpSession(suite: suite, local: a.key, remote: anchorKey);

    final port = portOf(toBrowser);
    final dtls = DtlsClient(_lo, port, certificate: browser.certificate);
    await dtls.connect().timeout(const Duration(seconds: 20));
    final srtp = SRTPClient.wrap(
        socket: dtls.socket,
        remote: _lo,
        remotePort: port,
        subscribeToSocket: false);
    final browserGot = <SrtpPacket>[];
    final sub = srtp.packets.listen(browserGot.add);
    dtls.onApplicationDatagram = srtp.handleDatagram;
    await srtp.initialize(dtls.exportKeyingMaterial(56));
    addTearDown(() async {
      await sub.cancel();
      await dtls.close();
    });

    for (var i = 1; i <= 3; i++) {
      await srtp.sendRtpBytes(rtp(i, fill: 0x33));
      await settle(5);
      await a.send(
          aSrtp.outbound.protectRtp(rtp(i, ssrc: 9, fill: 0x44)), portOf(toA));
    }
    await settle();
    expect([for (final d in a.got) aSrtp.inbound.unprotectRtp(d.data)],
        [for (var i = 1; i <= 3; i++) rtp(i, fill: 0x33)]);
    expect(browserGot, hasLength(3));
    expect(browserGot.first.packet.payload, everyElement(0x44));
    expect(legStats('a'), containsPair('sdes', true));
    expect(legStats('browser'), containsPair('dtls', true));
  });

  group('refused', () {
    Future<int> status(Future<Object?> f) async {
      try {
        await f;
        return 200;
      } on MediaProxyException catch (e) {
        return e.status;
      }
    }

    test('SRTP with no suite the anchor supports', () async {
      expect(
        await status(proxy.offer(
          callId: 'c',
          fromTag: 'a',
          sdp: a.sdp(proto: 'RTP/SAVP', crypto: [
            '1 AES_256_CM_HMAC_SHA1_80 inline:${a.key.inline}',
            '2 AES_CM_128_HMAC_SHA1_80 inline:${a.key.inline}|2^20|1:4',
          ]),
          flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
        )),
        501,
      );
      expect(proxy.callIds, isEmpty, reason: 'nothing made');
    });

    test('an SRTP answer without the offered tag', () async {
      await proxy.offer(
        callId: 'c',
        fromTag: 'a',
        sdp: a.sdp(),
        flags: const OfferAnswerFlags(transportProtocol: 'RTP/SAVP'),
      );
      expect(
        await status(proxy.answer(
          callId: 'c',
          fromTag: 'a',
          toTag: 'b',
          sdp: b.sdp(
            proto: 'RTP/SAVP',
            crypto: ['7 AES_CM_128_HMAC_SHA1_80 inline:${b.key.inline}'],
          ),
        )),
        400,
      );
    });
  });
}
