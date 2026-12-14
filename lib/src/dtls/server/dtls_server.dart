// A small, modular DTLS 1.2 server that supports multiple concurrent peers
// over a single UDP socket. Each remote endpoint gets its own
// [DtlsSession] (and therefore its own handshake state and cipher state).
//
// Example:
//
//   final cert = generateSelfSignedCertificate();
//   final server = await DtlsServer.bind(
//     InternetAddress.loopbackIPv4, 4444, certificate: cert);
//   server.onSession = (session, addr, port) {
//     session.onApplicationData = (data) => print('got: ${utf8.decode(data)}');
//   };
//
// Note: this preserves the existing handshake message types, crypto and
// HandshakeContext. The legacy `HandshakeManager` in
// `handshaker/aes_gcm_128_sha_256.dart` is left in place for backwards
// compatibility.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../cert/ecdsa_cert.dart';

import 'dtls_session.dart';
import 'record_io.dart' show defaultMaxHandshakeFragmentLength;

/// Identifies a remote peer by `(host, port)`.
class PeerKey {
  final String host;
  final int port;
  const PeerKey(this.host, this.port);

  @override
  bool operator ==(Object other) =>
      other is PeerKey && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => '$host:$port';
}

/// Multi-peer DTLS 1.2 server.
class DtlsServer {
  final RawDatagramSocket _socket;
  final EcdsaCert _cert;
  final int _maxHandshakeFragmentLength;
  final Map<PeerKey, DtlsSession> _sessions = {};
  late final StreamSubscription<RawSocketEvent> _sub;
  bool _closed = false;

  /// Called for each freshly-created [DtlsSession] (i.e. once per peer).
  /// Use this to attach `onConnected` / `onApplicationData` callbacks.
  void Function(DtlsSession session, InternetAddress address, int port)?
      onSession;

  DtlsServer._(this._socket, this._cert, this._maxHandshakeFragmentLength) {
    _sub = _socket.listen(_onEvent);
  }

  /// Binds a UDP socket on [address]:[port] and starts listening for DTLS
  /// peers. Pass [certificate] (an [EcdsaCert]) to control the server
  /// identity; otherwise a fresh self-signed P-256 cert is generated.
  ///
  /// [maxHandshakeFragmentLength] caps the size of each outgoing handshake
  /// fragment in bytes; larger handshake messages will be split across
  /// multiple DTLS records.
  static Future<DtlsServer> bind(
    InternetAddress address,
    int port, {
    EcdsaCert? certificate,
    int maxHandshakeFragmentLength = defaultMaxHandshakeFragmentLength,
  }) async {
    final socket = await RawDatagramSocket.bind(address, port);
    return DtlsServer._(
      socket,
      certificate ?? generateSelfSignedCertificate(),
      maxHandshakeFragmentLength,
    );
  }

  InternetAddress get address => _socket.address;
  int get port => _socket.port;

  /// Returns the active session for [address]:[port], or null if none.
  DtlsSession? sessionFor(InternetAddress address, int port) =>
      _sessions[PeerKey(address.address, port)];

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _unsentTimer?.cancel();
    _unsent.clear();
    await _sub.cancel();
    _socket.close();
  }

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = _socket.receive();
    if (dg == null) return;
    final key = PeerKey(dg.address.address, dg.port);
    final session =
        _sessions.putIfAbsent(key, () => _createSession(dg.address, dg.port));
    // Fire-and-forget: handleDatagram is async (GCM) but datagrams are still
    // processed in arrival order because each call awaits internally.
    unawaited(session.handleDatagram(Uint8List.fromList(dg.data)));
  }

  // Datagrams the socket didn't take yet. Windows refuses most back-to-back
  // sends (send returns 0, nothing is sent): a burst of records - a flight,
  // or application data - lost all but the first few.
  final List<(List<int>, InternetAddress, int)> _unsent = [];
  Timer? _unsentTimer;

  void _send(List<int> bytes, InternetAddress addr, int port) {
    _unsent.add((bytes, addr, port));
    if (_unsent.length == 1) _flushUnsent();
  }

  void _flushUnsent() {
    _unsentTimer = null;
    while (_unsent.isNotEmpty && !_closed) {
      final (b, a, p) = _unsent.first;
      if (_socket.send(b, a, p) == 0) {
        _unsentTimer = Timer(const Duration(milliseconds: 2), _flushUnsent);
        return;
      }
      _unsent.removeAt(0);
    }
  }

  DtlsSession _createSession(InternetAddress remoteAddr, int remotePort) {
    final session = DtlsSession(
      serverCert: _cert,
      sendRaw: (bytes) => _send(bytes, remoteAddr, remotePort),
      maxHandshakeFragmentLength: _maxHandshakeFragmentLength,
    );
    onSession?.call(session, remoteAddr, remotePort);
    return session;
  }
}
