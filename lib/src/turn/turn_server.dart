// TURN server (RFC 8656) over UDP, TCP and TLS, with long-term credentials
// (RFC 8489 §9.2) and TURN REST credential helpers.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'stun_packet.dart';

/// TURN REST password for [username] (`<expiry unix seconds>:<name>`), as
/// used by Galène's `ice-servers.json` `"credentialType": "hmac-sha1"`:
/// base64(HMAC-SHA1(secret, username)).
String turnRestPassword(String secret, String username) => base64.encode(
    Hmac(sha1, utf8.encode(secret)).convert(utf8.encode(username)).bytes);

/// A `passwordFor` callback accepting TURN REST usernames that haven't
/// expired.
String? Function(String username) turnRestPasswordLookup(String secret,
        {DateTime Function()? clock}) =>
    (username) {
      final expiry = int.tryParse(username.split(':').first);
      if (expiry == null) return null;
      final now = (clock ?? DateTime.now)().millisecondsSinceEpoch ~/ 1000;
      if (expiry < now) return null;
      return turnRestPassword(secret, username);
    };

/// Where a request came from, and how to answer: a UDP source, or a TCP
/// or TLS connection (RFC 8656 §3.1: the client's transport to the server;
/// relaying is always UDP).
final class _From {
  _From(this.address, this.port, this.send, {this.stream = false});

  final InternetAddress address;
  final int port;
  final void Function(Uint8List bytes) send;

  /// A TCP or TLS connection: ChannelData is padded to 4 bytes (§12.5).
  final bool stream;

  /// The 5-tuple an allocation belongs to.
  String get key => '${stream ? 'tcp' : 'udp'}:${address.address}:$port';
}

class _Allocation {
  final _From client;
  final RawDatagramSocket relay;
  final String username;
  final Uint8List key;
  DateTime expires;
  final Map<String, DateTime> permissions = {}; // peer IP -> expiry
  final Map<int, (InternetAddress, int)> channels = {};
  final Map<String, int> channelOfPeer = {}; // "ip:port" -> channel
  final Map<int, DateTime> channelExpires = {};
  StreamSubscription<RawSocketEvent>? sub;

  _Allocation(this.client, this.relay, this.username, this.key, this.expires);
}

/// A TURN server: allocations, permissions, channels, Send / Data
/// indications and ChannelData. Clients reach it over UDP, and over TCP
/// or TLS for each [serve]d listener (for those whose UDP is blocked).
class TurnServer {
  final RawDatagramSocket _socket;
  final String realm;
  final String? Function(String username) passwordFor;
  final DateTime Function() _clock;
  final InternetAddress _relayBind;
  final InternetAddress? _relayAnnounce;
  final Duration defaultLifetime;
  final Duration maxLifetime;
  final Duration permissionLifetime;
  final Duration channelLifetime;
  final Duration nonceLifetime;

  /// Which peers relays may reach, when set: others get 403 Forbidden
  /// (RFC 8656 §9.1) and nothing is sent to them. Keeps a relay meant for
  /// one service from reaching anything else on its network.
  final bool Function(InternetAddress address, int port)? allowPeer;

  final Map<String, DateTime> _nonces = {};
  final Map<String, _Allocation> _allocations = {};
  StreamSubscription<RawSocketEvent>? _sub;
  final List<StreamSubscription<Socket>> _listeners = [];
  final Set<Socket> _connections = {};
  Timer? _sweeper;
  bool _closed = false;
  final Random _rnd = Random.secure();

  TurnServer._(
    this._socket,
    this.realm,
    this.passwordFor,
    this._clock,
    this._relayBind,
    this._relayAnnounce,
    this.defaultLifetime,
    this.maxLifetime,
    this.permissionLifetime,
    this.channelLifetime,
    this.nonceLifetime,
    this.allowPeer,
  );

  /// Listen on [address]:[port]. Relays bind on [relayAddress] (default
  /// [address]) and are advertised as [relayAnnounceAddress] if given.
  /// [passwordFor] returns the password of a user, or null if unknown.
  static Future<TurnServer> bind(
    InternetAddress address,
    int port, {
    required String realm,
    required String? Function(String username) passwordFor,
    DateTime Function()? clock,
    InternetAddress? relayAddress,
    InternetAddress? relayAnnounceAddress,
    Duration defaultLifetime = const Duration(minutes: 10),
    Duration maxLifetime = const Duration(hours: 1),
    Duration permissionLifetime = const Duration(minutes: 5),
    Duration channelLifetime = const Duration(minutes: 10),
    Duration nonceLifetime = const Duration(hours: 1),
    bool Function(InternetAddress address, int port)? allowPeer,
  }) async {
    final s = TurnServer._(
      await RawDatagramSocket.bind(address, port),
      realm,
      passwordFor,
      clock ?? DateTime.now,
      relayAddress ?? address,
      relayAnnounceAddress,
      defaultLifetime,
      maxLifetime,
      permissionLifetime,
      channelLifetime,
      nonceLifetime,
      allowPeer,
    );
    s._sub = s._socket.listen(s._onEvent, onError: (_) {});
    s._sweeper = Timer.periodic(const Duration(seconds: 30), (_) => s.sweep());
    return s;
  }

  /// Also take clients over the TCP or TLS [connections] (a
  /// `ServerSocket` or `SecureServerSocket`): STUN messages and ChannelData
  /// framed on the stream (RFC 8656 §12.5). An allocation made over a
  /// connection ends with it.
  void serve(Stream<Socket> connections) {
    // A failed accept (or TLS handshake) is one client's, not the server's.
    _listeners.add(connections.listen(_onConnection, onError: (_) {}));
  }

  /// TCP or TLS connections open now.
  int get connectionCount => _connections.length;

  InternetAddress get address => _socket.address;
  int get port => _socket.port;
  int get allocationCount => _allocations.length;

  /// Drop expired allocations, permissions, channels and nonces.
  void sweep() {
    final now = _clock();
    for (final key in [..._allocations.keys]) {
      final a = _allocations[key]!;
      if (!a.expires.isAfter(now)) {
        _delete(key);
        continue;
      }
      a.permissions.removeWhere((_, exp) => !exp.isAfter(now));
      for (final ch in [...a.channelExpires.keys]) {
        if (!a.channelExpires[ch]!.isAfter(now)) _unbindChannel(a, ch);
      }
    }
    _nonces.removeWhere((_, exp) => !exp.isAfter(now));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _sweeper?.cancel();
    for (final key in [..._allocations.keys]) {
      _delete(key);
    }
    await _sub?.cancel();
    for (final l in _listeners) {
      await l.cancel();
    }
    for (final c in [..._connections]) {
      c.destroy();
    }
    _connections.clear();
    _socket.close();
  }

  // ---- inbound from clients -----------------------------------------

  void _onEvent(RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    final dg = _socket.receive();
    if (dg == null) return;
    try {
      _handle(
          dg.data,
          _From(dg.address, dg.port,
              (b) => _socket.send(b, dg.address, dg.port)));
    } catch (_) {
      // Never let one malformed datagram take the server down.
    }
  }

  void _onConnection(Socket s) {
    if (_closed) {
      s.destroy();
      return;
    }
    _connections.add(s);
    try {
      s.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Not every socket takes it.
    }
    final from = _From(s.remoteAddress, s.remotePort, (b) {
      try {
        s.add(b);
      } catch (_) {
        // Closing.
      }
    }, stream: true);
    var buffered = Uint8List(0);
    void done() {
      if (!_connections.remove(s)) return;
      _delete(from.key);
      s.destroy();
    }

    // Writes to a connection the client reset fail here, not in add();
    // unhandled, that error would end the process.
    s.done.then((_) {}, onError: (_) => done());

    s.listen((chunk) {
      buffered = buffered.isEmpty
          ? Uint8List.fromList(chunk)
          : (BytesBuilder(copy: false)
                ..add(buffered)
                ..add(chunk))
              .takeBytes();
      while (buffered.length >= 4) {
        final length = (buffered[2] << 8) | buffered[3];
        final channelData = buffered[0] >> 6 == 1;
        if (buffered[0] >> 6 > 1) {
          done(); // not TURN: the stream can't be resynchronised
          return;
        }
        // ChannelData is padded to 4 on a stream.
        final frame = channelData ? 4 + ((length + 3) & ~3) : 20 + length;
        if (buffered.length < frame) break;
        final message = Uint8List.fromList(
            buffered.sublist(0, channelData ? 4 + length : frame));
        buffered = Uint8List.sublistView(buffered, frame);
        try {
          _handle(message, from);
        } catch (_) {
          // As for datagrams.
        }
      }
    }, onDone: done, onError: (_) => done(), cancelOnError: true);
  }

  void _handle(Uint8List data, _From dg) {
    final tuple = dg.key;

    if (data.isNotEmpty && (data[0] & 0xc0) == 0x40) {
      final cd = decodeChannelData(data);
      final a = _allocations[tuple];
      if (cd == null || a == null) return;
      final peer = a.channels[cd.$1];
      if (peer == null || !_permitted(a, peer.$1)) return;
      if (!_allowed(peer.$1, peer.$2)) return;
      a.relay.send(cd.$2, peer.$1, peer.$2);
      return;
    }

    final msg = StunPacket.decode(data);
    if (msg == null) return;

    if (msg.cls == StunClass.indication) {
      if (msg.method == TurnMethod.send) _onSend(tuple, msg);
      return;
    }
    if (msg.cls != StunClass.request) return;

    if (msg.method == StunMethodNumber.binding) {
      _reply(
          dg,
          StunPacket.response(msg, [
            StunAttr.xorAddress(StunAttr.xorMappedAddress, dg.address, dg.port),
          ]));
      return;
    }

    final key = _authenticate(dg, msg);
    if (key == null) return;
    final existing = _allocations[tuple];
    if (existing != null &&
        existing.username != msg.string(StunAttr.username)) {
      _error(dg, msg, 441, 'Wrong Credentials', key);
      return;
    }
    switch (msg.method) {
      case TurnMethod.allocate:
        _onAllocate(dg, msg, tuple, key);
      case TurnMethod.refresh:
        _onRefresh(dg, msg, tuple, key);
      case TurnMethod.createPermission:
        _onCreatePermission(dg, msg, tuple, key);
      case TurnMethod.channelBind:
        _onChannelBind(dg, msg, tuple, key);
      default:
        _error(dg, msg, 400, 'Bad Request', key);
    }
  }

  /// Long-term credential check; replies with 400/401/438 and returns null
  /// on failure.
  Uint8List? _authenticate(_From dg, StunPacket msg) {
    if (msg.attr(StunAttr.messageIntegrity) == null) {
      _challenge(dg, msg, 401, 'Unauthorized');
      return null;
    }
    final username = msg.string(StunAttr.username);
    final nonce = msg.string(StunAttr.nonce);
    if (username == null ||
        nonce == null ||
        msg.string(StunAttr.realm) == null) {
      _error(dg, msg, 400, 'Bad Request');
      return null;
    }
    final exp = _nonces[nonce];
    if (exp == null || !exp.isAfter(_clock())) {
      _challenge(dg, msg, 438, 'Stale Nonce');
      return null;
    }
    final password = passwordFor(username);
    final key =
        password == null ? null : turnLongTermKey(username, realm, password);
    if (key == null || !msg.verifyIntegrity(key)) {
      _challenge(dg, msg, 401, 'Unauthorized');
      return null;
    }
    return key;
  }

  void _onAllocate(_From dg, StunPacket msg, String tuple, Uint8List key) {
    if (_allocations.containsKey(tuple)) {
      _error(dg, msg, 437, 'Allocation Mismatch', key);
      return;
    }
    final transport = msg.bytes(StunAttr.requestedTransport_);
    if (transport == null || transport.isEmpty) {
      _error(dg, msg, 400, 'Bad Request', key);
      return;
    }
    if (transport[0] != 17) {
      _error(dg, msg, 442, 'Unsupported Transport Protocol', key);
      return;
    }
    // Relay sockets are bound asynchronously; the response follows.
    RawDatagramSocket.bind(_relayBind, 0).then((relay) {
      if (_closed || _allocations.containsKey(tuple)) {
        relay.close();
        return;
      }
      final lifetime = _lifetime(msg.uint32(StunAttr.lifetime));
      final a = _Allocation(dg, relay, msg.string(StunAttr.username)!, key,
          _clock().add(lifetime));
      a.sub = relay.listen((e) => _onRelay(a, e), onError: (_) {});
      _allocations[tuple] = a;
      _reply(
          dg,
          StunPacket.response(msg, [
            StunAttr.xorAddress(StunAttr.xorRelayedAddress,
                _relayAnnounce ?? relay.address, relay.port),
            StunAttr.xorAddress(StunAttr.xorMappedAddress, dg.address, dg.port),
            StunAttr.uint32(StunAttr.lifetime, lifetime.inSeconds),
          ]),
          key);
    }, onError: (_) => _error(dg, msg, 508, 'Insufficient Capacity', key));
  }

  void _onRefresh(_From dg, StunPacket msg, String tuple, Uint8List key) {
    final a = _allocations[tuple];
    if (a == null) {
      _error(dg, msg, 437, 'Allocation Mismatch', key);
      return;
    }
    final requested = msg.uint32(StunAttr.lifetime);
    if (requested == 0) {
      _delete(tuple);
      _reply(
          dg,
          StunPacket.response(msg, [StunAttr.uint32(StunAttr.lifetime, 0)]),
          key);
      return;
    }
    final lifetime = _lifetime(requested);
    a.expires = _clock().add(lifetime);
    _reply(
        dg,
        StunPacket.response(
            msg, [StunAttr.uint32(StunAttr.lifetime, lifetime.inSeconds)]),
        key);
  }

  void _onCreatePermission(
      _From dg, StunPacket msg, String tuple, Uint8List key) {
    final a = _allocations[tuple];
    if (a == null) {
      _error(dg, msg, 437, 'Allocation Mismatch', key);
      return;
    }
    final peers = [
      for (final attr in msg.attributes)
        if (attr.type == StunAttr.xorPeerAddress)
          StunPacket(0, 0, msg.transactionId, [attr])
              .address(StunAttr.xorPeerAddress),
    ];
    if (peers.isEmpty || peers.contains(null)) {
      _error(dg, msg, 400, 'Bad Request', key);
      return;
    }
    if (peers.any((p) => !_allowed(p!.$1, p.$2))) {
      _error(dg, msg, 403, 'Forbidden', key);
      return;
    }
    for (final p in peers) {
      a.permissions[p!.$1.address] = _clock().add(permissionLifetime);
    }
    _reply(dg, StunPacket.response(msg, const []), key);
  }

  void _onChannelBind(_From dg, StunPacket msg, String tuple, Uint8List key) {
    final a = _allocations[tuple];
    if (a == null) {
      _error(dg, msg, 437, 'Allocation Mismatch', key);
      return;
    }
    final ch = msg.bytes(StunAttr.channelNumber_);
    final peer = msg.address(StunAttr.xorPeerAddress);
    final channel = ch == null || ch.length < 2 ? null : (ch[0] << 8) | ch[1];
    if (channel == null ||
        peer == null ||
        channel < 0x4000 ||
        channel > 0x4fff) {
      _error(dg, msg, 400, 'Bad Request', key);
      return;
    }
    if (!_allowed(peer.$1, peer.$2)) {
      _error(dg, msg, 403, 'Forbidden', key);
      return;
    }
    final peerKey = _tupleKey(peer.$1, peer.$2);
    final bound = a.channels[channel];
    final boundCh = a.channelOfPeer[peerKey];
    if ((bound != null && _tupleKey(bound.$1, bound.$2) != peerKey) ||
        (boundCh != null && boundCh != channel)) {
      _error(dg, msg, 400, 'Bad Request', key);
      return;
    }
    a.channels[channel] = peer;
    a.channelOfPeer[peerKey] = channel;
    a.channelExpires[channel] = _clock().add(channelLifetime);
    a.permissions[peer.$1.address] = _clock().add(permissionLifetime);
    _reply(dg, StunPacket.response(msg, const []), key);
  }

  void _onSend(String tuple, StunPacket msg) {
    final a = _allocations[tuple];
    final peer = msg.address(StunAttr.xorPeerAddress);
    final data = msg.bytes(StunAttr.data);
    if (a == null || peer == null || data == null) return;
    if (!_permitted(a, peer.$1) || !_allowed(peer.$1, peer.$2)) return;
    a.relay.send(data, peer.$1, peer.$2);
  }

  // ---- inbound from peers -------------------------------------------

  void _onRelay(_Allocation a, RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    final dg = a.relay.receive();
    if (dg == null || !_permitted(a, dg.address)) return;
    final channel = a.channelOfPeer[_tupleKey(dg.address, dg.port)];
    if (channel != null) {
      var frame = encodeChannelData(channel, dg.data);
      if (a.client.stream && frame.length % 4 != 0) {
        frame = Uint8List(frame.length + 4 - frame.length % 4)
          ..setRange(0, frame.length, frame);
      }
      a.client.send(frame);
      return;
    }
    a.client.send(StunPacket.indication(TurnMethod.data, [
      StunAttr.xorAddress(StunAttr.xorPeerAddress, dg.address, dg.port),
      StunAttr(StunAttr.data, dg.data),
    ]).encode());
  }

  // ---- helpers ------------------------------------------------------

  bool _allowed(InternetAddress address, int port) =>
      allowPeer?.call(address, port) ?? true;

  bool _permitted(_Allocation a, InternetAddress peer) {
    final exp = a.permissions[peer.address];
    return exp != null && exp.isAfter(_clock());
  }

  Duration _lifetime(int? requestedSeconds) {
    if (requestedSeconds == null) return defaultLifetime;
    final requested = Duration(seconds: requestedSeconds);
    if (requested > maxLifetime) return maxLifetime;
    if (requested < defaultLifetime) return defaultLifetime;
    return requested;
  }

  void _unbindChannel(_Allocation a, int ch) {
    final peer = a.channels.remove(ch);
    a.channelExpires.remove(ch);
    if (peer != null) a.channelOfPeer.remove(_tupleKey(peer.$1, peer.$2));
  }

  void _delete(String tuple) {
    final a = _allocations.remove(tuple);
    if (a == null) return;
    a.sub?.cancel();
    a.relay.close();
  }

  String _newNonce() {
    final n = List.generate(16, (_) => _rnd.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    _nonces[n] = _clock().add(nonceLifetime);
    return n;
  }

  void _challenge(_From dg, StunPacket msg, int code, String reason) {
    _reply(
        dg,
        StunPacket.response(
            msg,
            [
              StunAttr.error(code, reason),
              StunAttr.string(StunAttr.realm, realm),
              StunAttr.string(StunAttr.nonce, _newNonce()),
            ],
            error: true));
  }

  void _error(_From dg, StunPacket msg, int code, String reason,
      [Uint8List? key]) {
    _reply(
        dg,
        StunPacket.response(msg, [StunAttr.error(code, reason)], error: true),
        key);
  }

  void _reply(_From dg, StunPacket response, [Uint8List? key]) {
    if (_closed) return;
    dg.send(response.encode(integrityKey: key));
  }

  static String _tupleKey(InternetAddress a, int port) => '${a.address}:$port';
}
