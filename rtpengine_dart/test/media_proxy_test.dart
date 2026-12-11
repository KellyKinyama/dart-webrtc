import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:rtpengine_dart/rtpengine_dart.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

/// An endpoint's media socket and what it received.
final class Phone {
  Phone._(this.socket) : _out = UdpSendQueue(socket) {
    socket.listen((e) {
      if (e == RawSocketEvent.write) return _out.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        received.add(d!);
      }
    });
  }

  static Future<Phone> open() async =>
      Phone._(await RawDatagramSocket.bind(_lo, 0));

  final RawDatagramSocket socket;
  final UdpSendQueue _out;
  final List<Datagram> received = [];

  int get port => socket.port;

  /// SDP saying "send my media to [host]:[port]", as a real phone's
  /// offer behind NAT would (its own private address).
  String sdp({String host = '127.0.0.1', int? port, bool dtmf = false}) =>
      'v=0\r\n'
      'o=- 1 1 IN IP4 $host\r\n'
      's=-\r\n'
      'c=IN IP4 $host\r\n'
      't=0 0\r\n'
      'm=audio ${port ?? this.port} RTP/AVP 0${dtmf ? ' 101' : ''}\r\n'
      'a=rtpmap:0 PCMU/8000\r\n'
      '${dtmf ? 'a=rtpmap:101 telephone-event/8000\r\na=fmtp:101 0-15\r\n' : ''}'
      'a=candidate:1 1 UDP 2130706431 $host ${port ?? this.port} typ host\r\n'
      'a=sendrecv\r\n';

  void send(int anchorPort, {int seq = 1, int pt = 0, int ssrc = 0x1234}) {
    final p = ByteData(172)
      ..setUint8(0, 0x80)
      ..setUint8(1, pt)
      ..setUint16(2, seq)
      ..setUint32(4, seq * 160)
      ..setUint32(8, ssrc);
    _out.send(p.buffer.asUint8List(), _lo, anchorPort);
  }

  void close() => socket.close();
}

int anchorPort(String sdp) =>
    int.parse(RegExp(r'm=audio (\d+)').firstMatch(sdp)![1]!);

Future<void> settle([int ms = 100]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  late MediaProxy proxy;
  late Phone alice;
  late Phone bob;
  var base = 41000;

  setUp(() async {
    base += 200;
    proxy = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base,
      portMax: base + 199,
    );
    alice = await Phone.open();
    bob = await Phone.open();
  });

  tearDown(() async {
    alice.close();
    bob.close();
    await proxy.close();
  });

  /// alice offers, bob answers; returns (port alice sends to, bob's).
  Future<(int, int)> connect({bool dtmf = false}) async {
    final toBob = await proxy.offer(
      callId: 'c1',
      fromTag: 'alice',
      sdp: alice.sdp(dtmf: dtmf),
    );
    final toAlice = await proxy.answer(
      callId: 'c1',
      fromTag: 'alice',
      toTag: 'bob',
      sdp: bob.sdp(dtmf: dtmf),
    );
    return (anchorPort(toAlice), anchorPort(toBob));
  }

  test('rewrites SDP to the anchor without leaking the sender', () async {
    final out = await proxy.offer(
      callId: 'c1',
      fromTag: 'alice',
      sdp: alice.sdp(host: '10.8.8.8', port: 30002),
    );
    expect(out, isNot(contains('10.8.8.8')));
    expect(out, contains('c=IN IP4 127.0.0.1'));
    expect(out, contains('o=- 1 1 IN IP4 127.0.0.1'));
    expect(out, isNot(contains('a=candidate')));
    expect(out, contains('a=rtpmap:0 PCMU/8000'));
    expect(anchorPort(out), inInclusiveRange(base, base + 199));
    expect(anchorPort(out).isEven, isTrue);
    // A retransmitted offer gets the same answer.
    expect(
      await proxy.offer(
        callId: 'c1',
        fromTag: 'alice',
        sdp: alice.sdp(host: '10.8.8.8', port: 30002),
      ),
      out,
    );
  });

  test('relays RTP both ways and counts it', () async {
    final (aliceTo, bobTo) = await connect();
    expect(aliceTo, isNot(bobTo));
    for (var i = 0; i < 5; i++) {
      alice.send(aliceTo, seq: i);
      bob.send(bobTo, seq: i);
    }
    await settle();
    expect(bob.received, hasLength(5));
    expect(alice.received, hasLength(5));
    // Symmetric: media comes from the port the receiver sends to.
    expect(bob.received.first.port, bobTo);
    expect(alice.received.first.port, aliceTo);
    final legs = proxy.describe('c1')!['legStats']! as Map;
    expect((legs['alice'] as Map)['packetsIn'], 5);
    expect((legs['alice'] as Map)['packetsOut'], 5);
    expect((legs['bob'] as Map)['peerRtpPort'], bob.port);
  });

  test('learns a NATed source; a second one only after quiet', () async {
    // alice's SDP names a private address nobody can reach.
    await proxy.offer(
      callId: 'c1',
      fromTag: 'alice',
      sdp: alice.sdp(host: '10.8.8.8', port: 30002),
    );
    final toAlice = await proxy.answer(
      callId: 'c1',
      fromTag: 'alice',
      toTag: 'bob',
      sdp: bob.sdp(),
    );
    final events = <MediaEvent>[];
    proxy.events.stream.listen(events.add);
    final aliceTo = anchorPort(toAlice);
    alice.send(aliceTo);
    await settle();
    // Bob's media now reaches alice's real source port.
    final bobTo = proxy.describe('c1')!['legStats']! as Map;
    final bobPort = (bobTo['bob'] as Map)['localRtpPort'] as int;
    bob.send(bobPort);
    await settle();
    expect(alice.received, hasLength(1));

    // Someone else sends to alice's port: refused while alice talks.
    final intruder = await Phone.open();
    addTearDown(intruder.close);
    intruder.send(aliceTo, seq: 2);
    intruder.send(aliceTo, seq: 3);
    await settle();
    expect(bob.received, hasLength(1));
    final relearn = events.single;
    expect(relearn.kind, MediaEventKind.legPeerRelearn);
    expect(relearn.fields['rejected'], isTrue);
    expect(
      ((proxy.describe('c1')!['legStats']! as Map)['alice']
          as Map)['peerRelearnRejections'],
      1,
    );
  });

  test('blocks media and DTMF per leg', () async {
    final (aliceTo, _) = await connect(dtmf: true);
    proxy.block('c1', 'alice', dtmf: true, blocked: true);
    alice
      ..send(aliceTo, seq: 1)
      ..send(aliceTo, seq: 2, pt: 101);
    await settle();
    expect(bob.received.map((d) => d.data[1] & 0x7f), [0]);
    proxy.block('c1', 'alice', dtmf: false, blocked: true);
    alice.send(aliceTo, seq: 3);
    await settle();
    expect(bob.received, hasLength(1));
    proxy.block('c1', 'alice', dtmf: false, blocked: false);
    alice.send(aliceTo, seq: 4);
    await settle();
    expect(bob.received, hasLength(2));
  });

  test('injects RFC 4733 DTMF and renumbers the stream after it', () async {
    final (aliceTo, _) = await connect(dtmf: true);
    alice.send(aliceTo, seq: 10, ssrc: 0xabc);
    await settle();
    await proxy.injectDtmf('c1', tag: 'bob', event: '5', durationMs: 100);
    await settle(300);
    final dtmf = bob.received.where((d) => d.data[1] & 0x7f == 101).toList();
    // 2 packets (100 ms) and the end 3 times.
    expect(dtmf, hasLength(5));
    final view = [for (final d in dtmf) ByteData.sublistView(d.data)];
    expect(view.every((v) => v.getUint8(12) == 5), isTrue);
    expect(view.first.getUint8(1) & 0x80, 0x80, reason: 'marker');
    expect(view.last.getUint8(13) & 0x80, 0x80, reason: 'end bit');
    expect(view.last.getUint16(14), 800, reason: '100 ms at 8 kHz');
    expect(view.every((v) => v.getUint32(8) == 0xabc), isTrue,
        reason: 'the same stream (SSRC) as the relayed audio');
    expect([for (final v in view) v.getUint16(2)], [11, 12, 13, 14, 15]);
    alice.send(aliceTo, seq: 11, ssrc: 0xabc);
    await settle();
    expect(ByteData.sublistView(bob.received.last.data).getUint16(2), 16);

    expect(
      () => proxy.injectDtmf('c1', tag: 'bob', event: 'x'),
      throwsA(isA<MediaProxyException>()),
    );
  });

  test('records a pcap', () async {
    final (aliceTo, _) = await connect();
    final path = await proxy.startRecording('c1');
    alice.send(aliceTo);
    await settle();
    expect(await proxy.stopRecording('c1'), path);
    final bytes = await File(path).readAsBytes();
    // Global header, one record header, IPv4+UDP, 172 bytes of RTP.
    expect(bytes.length, 24 + 16 + 28 + 172);
    expect(ByteData.sublistView(bytes).getUint32(0, Endian.little), 0xa1b2c3d4);
    await File(path).delete();
  });

  test('delete is idempotent and frees the ports', () async {
    await connect();
    expect(proxy.stats()['portsInUse'], 4);
    expect(await proxy.delete('c1', tag: 'bob'), ['bob']);
    expect(await proxy.delete('c1'), ['c1']);
    expect(await proxy.delete('c1'), isEmpty);
    expect(proxy.callIds, isEmpty);
    expect(proxy.stats()['portsInUse'], 0);
  });

  test('refuses what it cannot do', () async {
    Future<int> status(Future<Object?> f) async {
      try {
        await f;
        return 200;
      } on MediaProxyException catch (e) {
        return e.status;
      }
    }

    expect(
      await status(proxy.offer(callId: 'x', fromTag: 'a', sdp: 'hello')),
      400,
    );
    expect(
      await status(proxy.offer(
        callId: 'x',
        fromTag: 'a',
        sdp: alice.sdp(),
        flags: const OfferAnswerFlags(iceLite: true),
      )),
      501,
    );
    expect(
      await status(proxy.offer(
        callId: 'x',
        fromTag: 'a',
        sdp: alice.sdp(),
        flags: const OfferAnswerFlags(transportProtocol: 'UDP/TLS/RTP/SAVPF'),
      )),
      501,
    );
    expect(
      await status(proxy.answer(
          callId: 'nope', fromTag: 'a', toTag: 'b', sdp: alice.sdp())),
      404,
    );
  });

  test('idle legs are reported; dead calls deleted', () async {
    var now = DateTime.utc(2026, 12, 10, 12);
    final p = MediaProxy(
      advertiseAddress: _lo,
      bindAddress: _lo,
      portMin: base + 100,
      portMax: base + 199,
      idleTimeout: const Duration(seconds: 30),
      finalTimeout: const Duration(minutes: 10),
      clock: () => now,
    );
    addTearDown(p.close);
    final events = <MediaEvent>[];
    p.events.stream.listen(events.add);
    // The offer goes to bob: its port is where bob sends.
    final toBob = await p.offer(
      callId: 'c1',
      fromTag: 'alice',
      sdp: alice.sdp(),
    );
    await p.answer(
        callId: 'c1', fromTag: 'alice', toTag: 'bob', sdp: bob.sdp());
    bob.send(anchorPort(toBob));
    await settle();
    expect(p.describe('c1'), isNotNull);

    now = now.add(const Duration(seconds: 31));
    p.sweep();
    p.sweep();
    await settle(10);
    expect(events.map((e) => (e.kind, e.tag)), [
      (MediaEventKind.legTimeout, 'bob'),
    ]);
    expect(events.single.fields['silenceMs'], 31000);

    now = now.add(const Duration(minutes: 10));
    p.sweep();
    await settle(20);
    expect(events.last.kind, MediaEventKind.callDeleted);
    expect(events.last.fields['reason'], 'timeout');
    expect(p.callIds, isEmpty);
  });

  test('ULIDs sort in the order they were made', () {
    final g = UlidGenerator();
    final at = DateTime.utc(2026);
    final ids = [for (var i = 0; i < 100; i++) g.next(at)];
    expect(ids.toSet(), hasLength(100));
    expect([...ids]..sort(), ids);
    expect(ids.first, hasLength(26));
  });
}
