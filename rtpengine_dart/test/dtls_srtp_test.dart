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
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

Future<void> settle([int ms = 200]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

String? attr(String sdp, String name) =>
    RegExp('^a=$name:(.*)\$', multiLine: true)
        .firstMatch(sdp.replaceAll('\r', ''))?[1];

int portOf(String sdp) =>
    int.parse(RegExp(r'm=audio (\d+)').firstMatch(sdp)![1]!);

Uint8List rtp(int seq, {int ssrc = 0x1234, int fill = 0x55}) {
  final p = ByteData(172)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(4, seq * 160)
    ..setUint32(8, ssrc);
  final b = p.buffer.asUint8List();
  b.fillRange(12, 172, fill);
  return b;
}

/// The browser's DTLS certificate.
final _browser = DtlsIdentity();

/// A WebRTC browser's offer: DTLS-SRTP, rtcp-mux, no ICE (so the anchor
/// latches on the ClientHello's source).
final _browserSdp = 'v=0\r\n'
    'o=- 7 2 IN IP4 127.0.0.1\r\n'
    's=-\r\n'
    't=0 0\r\n'
    'a=group:BUNDLE 0\r\n'
    'a=msid-semantic: WMS\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 0\r\n'
    'c=IN IP4 0.0.0.0\r\n'
    'a=mid:0\r\n'
    'a=fingerprint:${_browser.fingerprint}\r\n'
    'a=setup:actpass\r\n'
    'a=rtcp-mux\r\n'
    'a=rtcp-fb:0 nack\r\n'
    'a=rtpmap:0 PCMU/8000\r\n';

void main() {
  late MediaProxy proxy;
  late RawDatagramSocket phone;
  final phoneGot = <Datagram>[];
  final identity = DtlsIdentity();
  var base = 46000;

  setUp(() async {
    base += 100;
    proxy = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base,
      portMax: base + 99,
      dtlsIdentity: identity,
    );
    phone = await RawDatagramSocket.bind(_lo, 0);
    phoneGot.clear();
    phone.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = phone.receive()) != null) {
        phoneGot.add(d!);
      }
    });
  });

  tearDown(() async {
    phone.close();
    await proxy.close();
  });

  String phoneSdp() => 'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
      'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
      'm=audio ${phone.port} RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n';

  /// The browser calls the phone: (SDP to the phone, SDP to the browser).
  Future<(String, String)> browserCallsPhone() async {
    final toPhone = await proxy.offer(
      callId: 'c',
      fromTag: 'browser',
      sdp: _browserSdp,
      flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
    );
    final toBrowser = await proxy.answer(
      callId: 'c',
      fromTag: 'browser',
      toTag: 'phone',
      sdp: phoneSdp(),
      flags: const OfferAnswerFlags(transportProtocol: 'UDP/TLS/RTP/SAVPF'),
    );
    return (toPhone, toBrowser);
  }

  test('the phone gets plain RTP/AVP, the browser our DTLS identity', () async {
    final (toPhone, toBrowser) = await browserCallsPhone();
    expect(toPhone, contains('m=audio ${portOf(toPhone)} RTP/AVP 0\r\n'));
    for (final a in [
      'fingerprint',
      'setup',
      'rtcp-mux',
      'rtcp-fb',
      'group:BUNDLE',
      'msid-semantic',
    ]) {
      expect(toPhone, isNot(contains('a=$a')), reason: a);
    }
    expect(toBrowser, contains('UDP/TLS/RTP/SAVPF 0\r\n'));
    expect(attr(toBrowser, 'fingerprint'), identity.fingerprint);
    expect(identity.fingerprint,
        matches(RegExp(r'^sha-256 ([0-9A-F]{2}:){31}[0-9A-F]{2}$')));
    expect(attr(toBrowser, 'setup'), 'passive');
    expect(toBrowser, contains('a=rtcp-mux'));
    expect(toBrowser, contains('a=ice-lite'), reason: 'WebRTC needs ICE');
  });

  test('a converted offer to the browser says actpass', () async {
    final toBrowser = await proxy.offer(
      callId: 'c',
      fromTag: 'phone',
      sdp: phoneSdp(),
      flags: const OfferAnswerFlags(transportProtocol: 'UDP/TLS/RTP/SAVPF'),
    );
    expect(attr(toBrowser, 'setup'), 'actpass');
    expect(attr(toBrowser, 'mid'), '0');
  });

  test('a browser that insists on being the DTLS server is refused', () async {
    await expectLater(
      proxy.offer(
        callId: 'c',
        fromTag: 'browser',
        sdp: _browserSdp.replaceFirst('setup:actpass', 'setup:passive'),
        flags: const OfferAnswerFlags(transportProtocol: 'RTP/AVP'),
      ),
      throwsA(
          isA<MediaProxyException>().having((e) => e.status, 'status', 501)),
    );
  });

  test(
      'DTLS-SRTP is terminated: SRTP from the browser reaches the phone '
      'as RTP and back', () async {
    final (toPhone, toBrowser) = await browserCallsPhone();
    final anchorForBrowser = portOf(toBrowser);
    final anchorForPhone = portOf(toPhone);

    final dtls =
        DtlsClient(_lo, anchorForBrowser, certificate: _browser.certificate);
    await dtls.connect().timeout(const Duration(seconds: 20));
    final srtp = SRTPClient.wrap(
      socket: dtls.socket,
      remote: _lo,
      remotePort: anchorForBrowser,
      subscribeToSocket: false,
    );
    final browserGot = <SrtpPacket>[];
    final errors = <Object>[];
    final sub = srtp.packets
        .listen(browserGot.add, onError: (Object e) => errors.add(e));
    dtls.onApplicationDatagram = srtp.handleDatagram;
    await srtp.initialize(dtls.exportKeyingMaterial(56));
    addTearDown(() async {
      await sub.cancel();
      await dtls.close();
    });

    // Browser to phone: decrypted.
    for (var i = 1; i <= 3; i++) {
      await srtp.sendRtpBytes(rtp(i));
    }
    await settle();
    expect(phoneGot, hasLength(3));
    expect(phoneGot.first.data, rtp(1), reason: 'plain RTP, same bytes');
    expect(phoneGot.first.port, anchorForPhone);

    // Phone to browser: encrypted (and readable with the browser's keys).
    for (var i = 1; i <= 3; i++) {
      // Paced: Windows drops back-to-back sends on a raw socket.
      phone.send(rtp(i, ssrc: 0x9999, fill: 0x77), _lo, anchorForPhone);
      await settle(5);
    }
    await settle();
    expect(errors, isEmpty);
    expect(browserGot, hasLength(3));
    expect(browserGot.first.packet.header.ssrc, 0x9999);
    expect(browserGot.first.packet.payload, everyElement(0x77));

    final legs = proxy.describe('c')!['legStats']! as Map;
    final browserLeg = legs['browser'] as Map;
    expect(browserLeg['dtls'], isTrue);
    expect(browserLeg['srtp'], isTrue);
    expect(browserLeg['dtlsConnected'], isTrue);
    expect(browserLeg['dtlsHandshakeMs'], isA<int>());
    expect(browserLeg['decryptFailures'], 0);
    expect((legs['phone'] as Map)['dtls'], isFalse);
  });

  test('a browser without the certificate its SDP announced gets nothing',
      () async {
    final (toPhone, toBrowser) = await browserCallsPhone();
    final port = portOf(toBrowser);
    // Someone on the path, with a certificate of its own.
    final dtls = DtlsClient(_lo, port);
    unawaited(dtls.connect().then((_) {}, onError: (_) {}));
    unawaited(dtls.done.then((_) {}, onError: (_) {}));
    addTearDown(dtls.close);
    await settle(1500);
    final legs = proxy.describe('c')!['legStats']! as Map;
    final browserLeg = legs['browser'] as Map;
    expect(browserLeg['dtlsConnected'], isFalse);
    expect(browserLeg['dtlsFailure'], contains('a=fingerprint'));
    phone.send(rtp(1), _lo, portOf(toPhone));
    await settle();
    expect((legs['phone'] as Map)['packetsOut'], 0,
        reason: 'nothing encrypted for an unverified peer');
  });

  test('garbage SRTP is counted and dropped', () async {
    final (toPhone, toBrowser) = await browserCallsPhone();
    final port = portOf(toBrowser);
    final dtls = DtlsClient(_lo, port, certificate: _browser.certificate);
    await dtls.connect().timeout(const Duration(seconds: 20));
    addTearDown(dtls.close);
    dtls.socket.send(rtp(1), _lo, port); // plain RTP: fails authentication
    await settle();
    expect(phoneGot, isEmpty);
    final legs = proxy.describe('c')!['legStats']! as Map;
    expect((legs['browser'] as Map)['decryptFailures'], 1);
    expect(toPhone, isNotEmpty);
  });
}
