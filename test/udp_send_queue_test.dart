// W17 - outbound UDP survives refused sends.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/dtls.dart' show generateSelfSignedCertificate;
import 'package:pure_dart_webrtc/webrtc/udp_send_queue.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:test/test.dart';

/// Refuses the sends whose index is in [refuse]; throws on those in [throwAt].
class _FakeSocket implements RawDatagramSocket {
  final Set<int> refuse;
  final Set<int> throwAt;
  final sent = <int>[];
  var attempts = 0;
  _FakeSocket({this.refuse = const {}, this.throwAt = const {}});

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    final i = attempts++;
    if (throwAt.contains(i)) throw const SocketException('unreachable');
    if (refuse.contains(i)) return 0;
    sent.add(buffer.first);
    return buffer.length;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final _lo = InternetAddress.loopbackIPv4;

Future<void> _ms(int n) => Future<void>.delayed(Duration(milliseconds: n));

void main() {
  test('an accepted send goes straight out', () {
    final s = _FakeSocket();
    final q = UdpSendQueue(s);
    q.send([1], _lo, 9);
    expect(s.sent, [1]);
    expect(q.queued, 0);
  });

  test('a refused send is retried and order is kept', () async {
    final s = _FakeSocket(refuse: {0, 1});
    final q = UdpSendQueue(s);
    q.send([1], _lo, 9);
    // The socket would take this one, but it must not overtake [1].
    q.send([2], _lo, 9);
    expect(s.sent, isEmpty);
    expect(q.queued, 2);
    await _ms(30);
    expect(s.sent, [1, 2]);
    expect(q.queued, 0);
  });

  test('past maxQueued a datagram is dropped and counted', () async {
    final s = _FakeSocket(refuse: {0});
    final q = UdpSendQueue(s, maxQueued: 2);
    q.send([1], _lo, 9);
    q.send([2], _lo, 9);
    q.send([3], _lo, 9);
    expect(q.dropped, 1);
    await _ms(30);
    expect(s.sent, [1, 2]);
  });

  test('a send that throws is lost, counted, and does not stop the rest',
      () async {
    final s = _FakeSocket(throwAt: {0, 2}, refuse: {1});
    final q = UdpSendQueue(s);
    q.send([1], _lo, 9); // throws
    expect(q.failed, 1);
    expect(q.queued, 0);
    q.send([2], _lo, 9); // refused, queued
    q.send([3], _lo, 9);
    await _ms(30); // retry of [2] throws, [3] goes
    expect(q.failed, 2);
    expect(s.sent, [3]);
  });

  test('close drops what waits and sends nothing more', () async {
    final s = _FakeSocket(refuse: {0});
    final q = UdpSendQueue(s);
    q.send([1], _lo, 9);
    q.close();
    q.send([2], _lo, 9);
    await _ms(30);
    expect(s.sent, isEmpty);
    expect(q.queued, 0);
  });

  test('a burst through a mux transport arrives whole', () async {
    final mux = await RtcUdpMux.bind(_lo, 0);
    addTearDown(mux.close);
    final t = mux.createTransport(
        localUfrag: 'u',
        certificate: generateSelfSignedCertificate(),
        stunPassword: 'pw');
    final rx = await RawDatagramSocket.bind(_lo, 0);
    addTearDown(rx.close);
    // The send loop runs before rx reads; give it room for the whole burst.
    rx.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket,
        Platform.isLinux ? 8 : 0x1002, 1 << 22));
    final got = <int>{};
    rx.listen((e) {
      Datagram? d;
      while ((d = rx.receive()) != null) {
        got.add(d!.data[0] << 8 | d.data[1]);
      }
    });
    const n = 500;
    for (var i = 0; i < n; i++) {
      t.sendTo(Uint8List.fromList([i >> 8, i & 0xff, ...List.filled(200, 7)]),
          _lo, rx.port);
    }
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (got.length < n && DateTime.now().isBefore(deadline)) {
      await _ms(20);
    }
    expect(got.length, n);
    expect(mux.sendDropped, 0);
  });
}
