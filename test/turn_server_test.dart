// W14 — TURN server (RFC 8656; UDP and TCP) with long-term credentials.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pure_dart_webrtc/turn.dart';
import 'package:test/test.dart';

const _realm = 'galene.test';
const _users = {'alice': 'secret-pass'};
final _lo = InternetAddress.loopbackIPv4;

/// A UDP endpoint that collects everything it receives.
class _Socket {
  final RawDatagramSocket raw;
  final List<Datagram> got = [];
  _Socket(this.raw) {
    raw.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = raw.receive();
      if (d != null) got.add(d);
    });
  }
  static Future<_Socket> bind() async {
    final s = _Socket(await RawDatagramSocket.bind(_lo, 0));
    addTearDown(s.raw.close);
    return s;
  }

  int get port => raw.port;

  Future<Datagram> next() async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (got.isEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('nothing received');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return got.removeAt(0);
  }

  Future<void> expectSilence() async {
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(got, isEmpty);
  }
}

/// Minimal TURN client for the tests.
class _Client {
  final _Socket sock;
  final TurnServer server;
  String? nonce;
  String username = 'alice';
  String password = 'secret-pass';
  _Client(this.sock, this.server);

  Uint8List get key => turnLongTermKey(username, _realm, password);

  Future<StunPacket> request(int method, List<StunAttr> attrs,
      {bool auth = true}) async {
    final msg = StunPacket.request(method, [
      ...attrs,
      if (auth) ...[
        StunAttr.string(StunAttr.username, username),
        StunAttr.string(StunAttr.realm, _realm),
        if (nonce != null) StunAttr.string(StunAttr.nonce, nonce!),
      ],
    ]);
    sock.raw.send(msg.encode(integrityKey: auth && nonce != null ? key : null),
        _lo, server.port);
    final resp = StunPacket.decode((await sock.next()).data)!;
    expect(resp.transactionId, msg.transactionId);
    return resp;
  }

  /// Allocate, doing the 401 nonce round trip first.
  Future<StunPacket> allocate({int transport = 17}) async {
    final attrs = [StunAttr.requestedTransport(transport)];
    var resp = await request(TurnMethod.allocate, attrs);
    if (resp.errorCode == 401) {
      nonce = resp.string(StunAttr.nonce);
      resp = await request(TurnMethod.allocate, attrs);
    }
    return resp;
  }

  void indication(int method, List<StunAttr> attrs) => sock.raw
      .send(StunPacket.indication(method, attrs).encode(), _lo, server.port);
}

void main() {
  late TurnServer server;
  late DateTime now;
  late _Client client;
  late _Socket peer;

  setUp(() async {
    now = DateTime(2026, 12, 11, 12);
    server = await TurnServer.bind(
      _lo,
      0,
      realm: _realm,
      passwordFor: (u) => _users[u],
      clock: () => now,
    );
    addTearDown(server.close);
    client = _Client(await _Socket.bind(), server);
    peer = await _Socket.bind();
  });

  group('authentication', () {
    test('an unauthenticated Allocate gets 401 with REALM and NONCE', () async {
      final r = await client.request(
          TurnMethod.allocate, [StunAttr.requestedTransport(17)],
          auth: false);
      expect(r.errorCode, 401);
      expect(r.string(StunAttr.realm), _realm);
      expect(r.string(StunAttr.nonce), isNotEmpty);
    });

    test('a wrong password gets 401', () async {
      client.password = 'nope';
      expect((await client.allocate()).errorCode, 401);
    });

    test('an unknown user gets 401', () async {
      client.username = 'mallory';
      expect((await client.allocate()).errorCode, 401);
    });

    test('an unknown nonce gets 438 with a fresh nonce', () async {
      client.nonce = 'made-up-nonce';
      final r = await client
          .request(TurnMethod.allocate, [StunAttr.requestedTransport(17)]);
      expect(r.errorCode, 438);
      expect(r.string(StunAttr.nonce), isNot('made-up-nonce'));
    });

    test('success responses carry MESSAGE-INTEGRITY with the long-term key',
        () async {
      final r = await client.allocate();
      expect(r.cls, StunClass.successResponse);
      expect(r.verifyIntegrity(client.key), isTrue);
      expect(r.verifyIntegrity(turnLongTermKey('alice', _realm, 'x')), isFalse);
    });
  });

  group('allocations', () {
    test('Allocate returns relayed, mapped address and lifetime', () async {
      final r = await client.allocate();
      final relayed = r.address(StunAttr.xorRelayedAddress)!;
      final mapped = r.address(StunAttr.xorMappedAddress)!;
      expect(relayed.$2, isNot(0));
      expect(mapped, (_lo, client.sock.port));
      expect(r.uint32(StunAttr.lifetime), 600);
    });

    test('a second Allocate on the same 5-tuple gets 437', () async {
      await client.allocate();
      expect((await client.allocate()).errorCode, 437);
    });

    test('only UDP relaying is offered (442), REQUESTED-TRANSPORT required',
        () async {
      expect((await client.allocate(transport: 6)).errorCode, 442);
      final r = await client.request(TurnMethod.allocate, const []);
      expect(r.errorCode, 400);
    });

    test('Refresh clamps the lifetime and lifetime 0 deletes', () async {
      await client.allocate();
      var r = await client.request(
          TurnMethod.refresh, [StunAttr.uint32(StunAttr.lifetime, 99999)]);
      expect(r.uint32(StunAttr.lifetime), 3600);
      r = await client
          .request(TurnMethod.refresh, [StunAttr.uint32(StunAttr.lifetime, 0)]);
      expect(r.cls, StunClass.successResponse);
      expect(server.allocationCount, 0);
      expect((await client.allocate()).cls, StunClass.successResponse);
    });

    test('a Refresh without an allocation gets 437', () async {
      await client.allocate();
      await client
          .request(TurnMethod.refresh, [StunAttr.uint32(StunAttr.lifetime, 0)]);
      final r = await client.request(
          TurnMethod.refresh, [StunAttr.uint32(StunAttr.lifetime, 600)]);
      expect(r.errorCode, 437);
    });

    test('allocations expire', () async {
      await client.allocate();
      now = now.add(const Duration(seconds: 601));
      server.sweep();
      expect(server.allocationCount, 0);
    });
  });

  group('relaying', () {
    late (InternetAddress, int) relayed;

    setUp(() async {
      relayed = (await client.allocate()).address(StunAttr.xorRelayedAddress)!;
    });

    Future<void> permit() async {
      final r = await client.request(TurnMethod.createPermission,
          [StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port)]);
      expect(r.cls, StunClass.successResponse);
    }

    void send(List<int> data) => client.indication(TurnMethod.send, [
          StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
          StunAttr(StunAttr.data, Uint8List.fromList(data)),
        ]);

    test('Send without a permission is dropped', () async {
      send([1, 2, 3]);
      await peer.expectSilence();
    });

    test('allowPeer: other peers get 403 and nothing', () async {
      final guarded = await TurnServer.bind(_lo, 0,
          realm: _realm,
          passwordFor: (u) => _users[u],
          clock: () => now,
          allowPeer: (a, port) => port == peer.port);
      addTearDown(guarded.close);
      final c = _Client(await _Socket.bind(), guarded);
      await c.allocate();
      final other = await _Socket.bind();
      final denied = await c.request(TurnMethod.createPermission,
          [StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, other.port)]);
      expect(denied.errorCode, 403);
      final bind = await c.request(TurnMethod.channelBind, [
        StunAttr.channelNumber(0x4000),
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, other.port),
      ]);
      expect(bind.errorCode, 403);
      // A permission is per IP: one for the allowed peer still doesn't
      // let Send reach another port on it.
      final ok = await c.request(TurnMethod.createPermission,
          [StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port)]);
      expect(ok.cls, StunClass.successResponse);
      c.indication(TurnMethod.send, [
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, other.port),
        StunAttr(StunAttr.data, Uint8List.fromList([1])),
      ]);
      await other.expectSilence();
      c.indication(TurnMethod.send, [
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
        StunAttr(StunAttr.data, Uint8List.fromList([2])),
      ]);
      expect((await peer.next()).data, [2]);
    });

    test('Send with a permission reaches the peer from the relayed address',
        () async {
      await permit();
      send([1, 2, 3]);
      final d = await peer.next();
      expect(d.data, [1, 2, 3]);
      expect(d.port, relayed.$2);
    });

    test('peer data comes back as a Data indication', () async {
      await permit();
      peer.raw.send([9, 8, 7], _lo, relayed.$2);
      final ind = StunPacket.decode((await client.sock.next()).data)!;
      expect(ind.method, TurnMethod.data);
      expect(ind.cls, StunClass.indication);
      expect(ind.address(StunAttr.xorPeerAddress), (_lo, peer.port));
      expect(ind.bytes(StunAttr.data), [9, 8, 7]);
    });

    test('peer data without a permission is dropped', () async {
      peer.raw.send([9, 8, 7], _lo, relayed.$2);
      await client.sock.expectSilence();
    });

    test('permissions expire', () async {
      await permit();
      now = now.add(const Duration(seconds: 301));
      server.sweep();
      send([1]);
      await peer.expectSilence();
    });

    test('an expired permission blocks traffic even before the next sweep',
        () async {
      await permit();
      now = now.add(const Duration(seconds: 301));
      send([1]);
      await peer.expectSilence();
    });

    test('ChannelData stops when the permission lapses (channel still bound)',
        () async {
      final r = await client.request(TurnMethod.channelBind, [
        StunAttr.channelNumber(0x4001),
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
      ]);
      expect(r.cls, StunClass.successResponse);
      now = now.add(const Duration(seconds: 301)); // channel lives 600 s
      client.sock.raw.send(encodeChannelData(0x4001, [1]), _lo, server.port);
      await peer.expectSilence();
    });

    test('ChannelBind enables ChannelData both ways', () async {
      final r = await client.request(TurnMethod.channelBind, [
        StunAttr.channelNumber(0x4000),
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
      ]);
      expect(r.cls, StunClass.successResponse);

      client.sock.raw.send(encodeChannelData(0x4000, [5, 6]), _lo, server.port);
      expect((await peer.next()).data, [5, 6]);

      peer.raw.send([7, 7, 7], _lo, relayed.$2);
      final (channel, data) =
          decodeChannelData((await client.sock.next()).data)!;
      expect(channel, 0x4000);
      expect(data, [7, 7, 7]);
    });

    test('an invalid channel number gets 400', () async {
      final r = await client.request(TurnMethod.channelBind, [
        StunAttr.channelNumber(0x3fff),
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
      ]);
      expect(r.errorCode, 400);
    });
  });

  group('misc', () {
    test('Binding requests are answered without authentication', () async {
      final r =
          await client.request(StunMethodNumber.binding, const [], auth: false);
      expect(r.cls, StunClass.successResponse);
      expect(r.address(StunAttr.xorMappedAddress), (_lo, client.sock.port));
    });

    test('the long-term key is MD5(username:realm:password) (RFC 8489 9.2.2)',
        () {
      expect(turnLongTermKey('alice', 'galene.test', 'secret-pass'),
          md5.convert(utf8.encode('alice:galene.test:secret-pass')).bytes);
    });

    test('TURN REST credentials (Galène ice-servers.json "hmac-sha1")', () {
      const secret = 'shared-secret';
      final user = '${1800000000}:alice';
      final pass = turnRestPassword(secret, user);
      expect(
          pass,
          base64.encode(Hmac(sha1, utf8.encode(secret))
              .convert(utf8.encode(user))
              .bytes));
      final lookup = turnRestPasswordLookup(secret,
          clock: () => DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000));
      expect(lookup(user), pass);
      expect(lookup('1600000000:alice'), isNull, reason: 'expired');
      expect(lookup('not-a-timestamp'), isNull);
    });

    test('garbage never kills the server', () async {
      final rnd = Random(7);
      for (var i = 0; i < 300; i++) {
        client.sock.raw.send(
            List.generate(rnd.nextInt(80), (_) => rnd.nextInt(256)),
            _lo,
            server.port);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.sock.got.clear();
      expect((await client.allocate()).cls, StunClass.successResponse);
    });
  });

  group('over TCP', () {
    late ServerSocket listener;
    late Socket tcp;
    late StreamIterator<Uint8List> frames;
    String? nonce;

    /// Frames off the stream as the server does (RFC 8656 §12.5).
    Stream<Uint8List> framed(Socket s) async* {
      var buf = <int>[];
      await for (final chunk in s) {
        buf.addAll(chunk);
        while (buf.length >= 4) {
          final len = (buf[2] << 8) | buf[3];
          final cd = buf[0] >> 6 == 1;
          final frame = cd ? 4 + ((len + 3) & ~3) : 20 + len;
          if (buf.length < frame) break;
          expect(frame % 4, 0, reason: 'padded on a stream');
          yield Uint8List.fromList(buf.sublist(0, cd ? 4 + len : frame));
          buf = buf.sublist(frame);
        }
      }
    }

    /// Writes [bytes] in pieces, so framing can't lean on write boundaries.
    Future<void> trickle(List<int> bytes) async {
      for (var i = 0; i < bytes.length; i += 7) {
        tcp.add(bytes.sublist(i, min(i + 7, bytes.length)));
        await tcp.flush();
      }
    }

    Future<StunPacket> request(int method, List<StunAttr> attrs) async {
      final key = turnLongTermKey('alice', _realm, 'secret-pass');
      final msg = StunPacket.request(method, [
        ...attrs,
        StunAttr.string(StunAttr.username, 'alice'),
        StunAttr.string(StunAttr.realm, _realm),
        if (nonce != null) StunAttr.string(StunAttr.nonce, nonce!),
      ]);
      await trickle(msg.encode(integrityKey: nonce == null ? null : key));
      expect(
          await frames.moveNext().timeout(const Duration(seconds: 2)), isTrue);
      return StunPacket.decode(frames.current)!;
    }

    setUp(() async {
      listener = await ServerSocket.bind(_lo, 0);
      server.serve(listener);
      tcp = await Socket.connect(_lo, listener.port);
      addTearDown(tcp.destroy);
      frames = StreamIterator(framed(tcp));
      nonce = null;
    });

    test('allocates, relays ChannelData both ways, ends with the connection',
        () async {
      final first =
          await request(TurnMethod.allocate, [StunAttr.requestedTransport(17)]);
      expect(first.errorCode, 401);
      nonce = first.string(StunAttr.nonce);
      final alloc =
          await request(TurnMethod.allocate, [StunAttr.requestedTransport(17)]);
      expect(alloc.cls, StunClass.successResponse);
      final relay = alloc.address(StunAttr.xorRelayedAddress)!;
      expect(alloc.address(StunAttr.xorMappedAddress)!.$2, tcp.port);
      expect(server.allocationCount, 1);

      final bound = await request(TurnMethod.channelBind, [
        StunAttr.channelNumber(0x4000),
        StunAttr.xorAddress(StunAttr.xorPeerAddress, _lo, peer.port),
      ]);
      expect(bound.cls, StunClass.successResponse);

      // Odd lengths: padding on the stream, none on the relayed datagram.
      final up = encodeChannelData(0x4000, [1, 2, 3, 4, 5]);
      await trickle([...up, 0, 0, 0]);
      final atPeer = await peer.next();
      expect(atPeer.data, [1, 2, 3, 4, 5]);

      peer.raw.send([9, 8, 7], _lo, relay.$2);
      expect(
          await frames.moveNext().timeout(const Duration(seconds: 2)), isTrue);
      final (ch, data) = decodeChannelData(frames.current)!;
      expect(ch, 0x4000);
      expect(data, [9, 8, 7]);

      await tcp.close();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (server.allocationCount > 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(server.allocationCount, 0);
      expect(server.connectionCount, 0);
    });

    test('garbage closes the connection, the server carries on', () async {
      tcp.add([0xff, 0xff, 0, 4, 1, 2, 3, 4]);
      await tcp.flush();
      expect(
          await frames.moveNext().timeout(const Duration(seconds: 2)), isFalse);
      expect(server.connectionCount, 0);
      expect((await client.allocate()).cls, StunClass.successResponse);
    });

    test('a client gone mid-reply (connection reset) is not fatal', () async {
      // A write to a reset connection fails on the socket's done future,
      // outside any try; unhandled, it ended the process.
      final inbound = StreamController<Uint8List>();
      final reset = _ResetSocket(inbound.stream);
      final connections = StreamController<Socket>();
      server.serve(connections.stream);
      connections.add(reset);
      inbound.add(StunPacket.request(StunMethodNumber.binding, []).encode());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reset.written, isNotEmpty, reason: 'the server replied');
      reset.reset();
      connections.addError(const SocketException('accept failed'));
      await inbound.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reset.destroyed, isTrue);
      expect((await client.allocate()).cls, StunClass.successResponse);
      await connections.close();
    });
  });
}

/// A connection whose peer has reset it: reads work until [inbound]
/// ends, writes are taken, and [done] fails as `dart:io` reports a reset.
final class _ResetSocket extends Stream<Uint8List> implements Socket {
  _ResetSocket(this.inbound);

  final Stream<Uint8List> inbound;
  final written = <List<int>>[];
  var destroyed = false;

  final _done = Completer<void>();

  /// The client resets the connection.
  void reset() =>
      _done.completeError(const SocketException('Connection reset by peer',
          osError: OSError('Connection reset by peer', 104)));

  @override
  Future<void> get done => _done.future;

  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      inbound.listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  void add(List<int> data) => written.add(data);

  @override
  void destroy() => destroyed = true;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get remotePort => 40000;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
