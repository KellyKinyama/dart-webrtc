import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rtpengine_dart/rtpengine_dart.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

/// A WebRTC-like peer: checks connectivity with STUN, then sends media.
final class IcePeer {
  IcePeer._(this.socket) : _out = UdpSendQueue(socket) {
    socket.listen((e) {
      if (e == RawSocketEvent.write) return _out.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        Stun.isStun(d!.data) ? stun.add(d) : media.add(d);
      }
    });
  }

  static Future<IcePeer> open() async =>
      IcePeer._(await RawDatagramSocket.bind(_lo, 0));

  final RawDatagramSocket socket;
  final UdpSendQueue _out;
  final stun = <Datagram>[];
  final media = <Datagram>[];
  var _tx = 0;

  /// Its offer: ICE, rtcp-mux, a private address it can't be reached on.
  String sdp() => 'v=0\r\n'
      'o=- 7 2 IN IP4 127.0.0.1\r\n'
      's=-\r\n'
      't=0 0\r\n'
      'a=ice-options:trickle\r\n'
      'm=audio 9 RTP/AVP 0\r\n'
      'c=IN IP4 0.0.0.0\r\n'
      'a=ice-ufrag:peer\r\n'
      'a=ice-pwd:peerpasswordpeerpassword\r\n'
      'a=candidate:9 1 UDP 2122260223 10.7.7.7 4000 typ host\r\n'
      'a=rtcp-mux\r\n'
      'a=rtpmap:0 PCMU/8000\r\n';

  Uint8List _txId() => Uint8List(12)..buffer.asByteData().setUint32(8, ++_tx);

  /// Sends a Binding request as [user] signed with [pwd].
  Uint8List check(
    int port,
    String user,
    String pwd, {
    bool nominate = false,
  }) {
    final id = _txId();
    _out.send(
      Stun.build(
          Stun.bindingRequest,
          id,
          [
            (Stun.username, Uint8List.fromList(utf8.encode(user))),
            (Stun.priority, Uint8List(4)..[0] = 0x6e),
            (Stun.iceControlling, Uint8List(8)),
            if (nominate) (Stun.useCandidate, Uint8List(0)),
          ],
          key: pwd),
      _lo,
      port,
    );
    return id;
  }

  void sendRtp(int port, {int seq = 1}) {
    final p = ByteData(172)
      ..setUint8(0, 0x80)
      ..setUint16(2, seq)
      ..setUint32(8, 0x5151);
    _out.send(p.buffer.asUint8List(), _lo, port);
  }

  void close() => socket.close();
}

Future<void> settle([int ms = 100]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

String? attr(String sdp, String name) =>
    RegExp('^a=$name:(.*)\$', multiLine: true)
        .firstMatch(sdp.replaceAll('\r', ''))?[1];

void main() {
  late MediaProxy proxy;
  late IcePeer browser;
  late RawDatagramSocket phone;
  final phoneGot = <Datagram>[];
  var base = 45000;

  setUp(() async {
    base += 100;
    proxy = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base,
      portMax: base + 99,
    );
    browser = await IcePeer.open();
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
    browser.close();
    phone.close();
    await proxy.close();
  });

  String phoneSdp() => 'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
      'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
      'm=audio ${phone.port} RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n';

  /// The browser calls the phone: returns the SDP the browser gets.
  Future<String> browserCallsPhone() async {
    final toPhone = await proxy.offer(
      callId: 'c',
      fromTag: 'browser',
      sdp: browser.sdp(),
    );
    expect(toPhone, isNot(contains('ice-ufrag')), reason: 'not to the phone');
    expect(toPhone, isNot(contains('10.7.7.7')));
    return proxy.answer(
      callId: 'c',
      fromTag: 'browser',
      toTag: 'phone',
      sdp: phoneSdp(),
    );
  }

  test('the browser gets ICE-lite credentials and a host candidate', () async {
    final toBrowser = await browserCallsPhone();
    expect(toBrowser, contains('a=ice-lite\r\n'));
    final port = int.parse(RegExp(r'm=audio (\d+)').firstMatch(toBrowser)![1]!);
    expect(attr(toBrowser, 'candidate'),
        '1 1 UDP 2130706431 127.0.0.1 $port typ host');
    expect(toBrowser, contains('a=rtcp-mux'));
    expect(toBrowser, isNot(contains('1 2 UDP')),
        reason: 'rtcp-mux: one component');
    expect(attr(toBrowser, 'ice-ufrag'), hasLength(8));
    expect(attr(toBrowser, 'ice-pwd'), hasLength(24));
  });

  test('checks are answered; media flows only after one, both ways', () async {
    final toBrowser = await browserCallsPhone();
    final port = int.parse(RegExp(r'm=audio (\d+)').firstMatch(toBrowser)![1]!);
    final ufrag = attr(toBrowser, 'ice-ufrag')!;
    final pwd = attr(toBrowser, 'ice-pwd')!;
    final phonePort = ((proxy.describe('c')!['legStats']! as Map)['phone']
        as Map)['localRtpPort'] as int;

    // Before any check: the browser's media is dropped, and the phone's
    // isn't sent to the browser.
    browser.sendRtp(port);
    phone.send(Uint8List(172)..[0] = 0x80, _lo, phonePort);
    await settle();
    expect(phoneGot, isEmpty);
    expect(browser.media, isEmpty);

    // A check with the wrong password: 401.
    browser.check(port, '$ufrag:peer', 'wrong-password-wrong-pwd');
    await settle();
    final error = StunMessage.parse(browser.stun.single.data)!;
    expect(error.type, Stun.bindingError);

    // The right one: a signed success with the browser's address.
    final id = browser.check(port, '$ufrag:peer', pwd, nominate: true);
    await settle();
    final ok = StunMessage.parse(browser.stun.last.data)!;
    expect(ok.type, Stun.bindingSuccess);
    expect(ok.transactionId, id);
    expect(ok.verify(pwd), isTrue);
    expect(
      ok.attributes[Stun.xorMappedAddress]!.value,
      Stun.xorAddress(_lo, browser.socket.port, id),
    );

    browser.sendRtp(port, seq: 2);
    phone.send(Uint8List(172)..[0] = 0x80, _lo, phonePort);
    await settle();
    expect(phoneGot, hasLength(1), reason: 'browser -> phone');
    expect(browser.media, hasLength(1), reason: 'phone -> browser');
    expect(phoneGot.any((d) => Stun.isStun(d.data)), isFalse,
        reason: 'checks are never relayed');
    final legs = proxy.describe('c')!['legStats']! as Map;
    expect((legs['browser'] as Map)['ice'], isTrue);
    expect((legs['browser'] as Map)['stunChecks'], 1);
    expect((legs['browser'] as Map)['stunRejected'], 1);
    expect((legs['phone'] as Map)['ice'], isFalse);
  });

  test('a phone told about ICE-lite but not doing it is unaffected', () async {
    // The phone is offered ICE-lite (flags) but answers without ICE.
    final toPhone = await proxy.offer(
      callId: 'p',
      fromTag: 'a',
      sdp: phoneSdp(),
      flags: const OfferAnswerFlags(iceLite: true),
    );
    expect(toPhone, contains('a=ice-lite'));
    final other = await RawDatagramSocket.bind(_lo, 0);
    addTearDown(other.close);
    await proxy.answer(
      callId: 'p',
      fromTag: 'a',
      toTag: 'b',
      sdp: phoneSdp().replaceAll('${phone.port}', '${other.port}'),
    );
    final port = int.parse(RegExp(r'm=audio (\d+)').firstMatch(toPhone)![1]!);
    other.send(Uint8List(172)..[0] = 0x80, _lo, port);
    await settle();
    expect(phoneGot, hasLength(1), reason: 'plain symmetric RTP, no checks');
  });

  test(
      'RTCP is muxed toward the browser and split toward the phone; '
      'consent runs out', () async {
    var now = DateTime.utc(2026, 12, 11, 12);
    await proxy.close();
    proxy = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base + 50,
      portMax: base + 99,
      clock: () => now,
    );
    // The phone's RTCP socket, next to its RTP one.
    final phoneRtcp = await RawDatagramSocket.bind(_lo, phone.port + 1);
    addTearDown(phoneRtcp.close);
    final rtcpGot = <Datagram>[];
    phoneRtcp.listen((e) {
      if (e == RawSocketEvent.read) {
        final d = phoneRtcp.receive();
        if (d != null) rtcpGot.add(d);
      }
    });
    final toBrowser = await browserCallsPhone();
    final port = int.parse(RegExp(r'm=audio (\d+)').firstMatch(toBrowser)![1]!);
    final phoneSide = ((proxy.describe('c')!['legStats']! as Map)['phone']
        as Map)['localRtpPort'] as int;
    browser.check(port, '${attr(toBrowser, 'ice-ufrag')}:peer',
        attr(toBrowser, 'ice-pwd')!,
        nominate: true);
    await settle();

    // An RTCP receiver report from the browser, on its one flow.
    final rr = Uint8List(8)
      ..[0] = 0x80
      ..[1] = 201
      ..[3] = 1;
    browser.socket.send(rr, _lo, port);
    // And one from the phone, from its RTCP port to the anchor's.
    phoneRtcp.send(rr, _lo, phoneSide + 1);
    await settle();
    expect(rtcpGot, hasLength(1), reason: 'split to the phone\'s RTCP port');
    expect(browser.media.single.port, port,
        reason: 'joined onto the browser\'s one flow');

    // 31 s without a check: no more media to the browser.
    now = now.add(const Duration(seconds: 31));
    phone.send(Uint8List(172)..[0] = 0x80, _lo, phoneSide);
    await settle();
    expect(browser.media, hasLength(1));
  });
}
