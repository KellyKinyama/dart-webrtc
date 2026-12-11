// DtlsSession: client authentication (RFC 5763 §5), use_srtp profile
// choice, and recovery when the server's flights are lost.
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/dtls/cert/ecdsa_cert.dart';
import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

/// One [DtlsSession] on a loopback socket. [drop] decides, per outgoing
/// datagram (its content type and epoch), whether it is "lost".
final class _Server {
  _Server._(this.socket, this.session);

  final RawDatagramSocket socket;
  final DtlsSession session;
  final connected = Completer<void>();
  final failed = Completer<Object>();

  static Future<_Server> start({
    bool requestClientCertificate = false,
    List<int> srtpProfiles = const [0x0007, 0x0001],
    bool Function(Uint8List datagram)? drop,
  }) async {
    final socket = await RawDatagramSocket.bind(_lo, 0);
    final out = Queue<List<int>>();
    InternetAddress? peer;
    int? peerPort;
    void pump() {
      // Windows refuses some back-to-back sends; retry shortly.
      while (out.isNotEmpty) {
        if (socket.send(out.first, peer!, peerPort!) == 0) {
          Timer(const Duration(milliseconds: 2), pump);
          return;
        }
        out.removeFirst();
      }
    }

    late final _Server server;
    final session = DtlsSession(
      serverCert: generateSelfSignedCertificate(),
      requestClientCertificate: requestClientCertificate,
      srtpProfiles: srtpProfiles,
      sendRaw: (bytes) {
        if (drop?.call(Uint8List.fromList(bytes)) ?? false) return;
        out.add(bytes);
        if (out.length == 1) pump();
      },
    );
    server = _Server._(socket, session);
    session.onConnected = () => server.connected.complete();
    session.onError = (e, _) {
      if (!server.failed.isCompleted) server.failed.complete(e);
    };
    var chain = Future<void>.value();
    socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        peer = d!.address;
        peerPort = d.port;
        final data = d.data;
        chain = chain.then((_) async {
          try {
            await session.handleDatagram(data);
          } on Object {
            // Failure is reported through onError.
          }
        });
      }
    });
    return server;
  }
}

void main() {
  test('a client certificate is requested, verified and exposed', () async {
    final server = await _Server.start(requestClientCertificate: true);
    addTearDown(server.socket.close);
    final client = DtlsClient(_lo, server.socket.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await server.connected.future.timeout(const Duration(seconds: 5));
    expect(server.session.clientCertificate, client.certificate.cert);
    expect(client.fingerprint,
        matches(RegExp(r'^sha-256 ([0-9A-F]{2}:){31}[0-9A-F]{2}$')));
    expect(
      client.exportKeyingMaterial(56),
      server.session.context.exportKeyingMaterial(56),
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('a certificate the client cannot sign for fails the handshake',
      () async {
    final server = await _Server.start(requestClientCertificate: true);
    addTearDown(server.socket.close);
    final stolen = generateSelfSignedCertificate();
    final mine = generateSelfSignedCertificate();
    final client = DtlsClient(
      _lo,
      server.socket.port,
      // Someone else's certificate, signed with our own key.
      certificate: EcdsaCert(
        cert: stolen.cert,
        privateKey: mine.privateKey,
        publickKey: mine.publickKey,
      ),
    );
    addTearDown(client.close);
    unawaited(client.connect().then((_) {}, onError: (_) {}));
    unawaited(client.done.then((_) {}, onError: (_) {}));
    final error =
        await server.failed.future.timeout(const Duration(seconds: 20));
    expect('$error', contains('CertificateVerify'));
    expect(server.session.isFailed, isTrue);
    expect(server.session.isConnected, isFalse);
    expect(server.session.clientCertificate, isNull);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('use_srtp: the server picks the first of its own preferences', () async {
    final server = await _Server.start(srtpProfiles: const [0x0001]);
    addTearDown(server.socket.close);
    final client = DtlsClient(_lo, server.socket.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await server.connected.future;
    expect(server.session.srtpProfile, 0x0001);
    expect(client.srtpProfile, 0x0001);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('use_srtp: nothing in common, no profile', () async {
    final server = await _Server.start(srtpProfiles: const [0x0001]);
    addTearDown(server.socket.close);
    final client =
        DtlsClient(_lo, server.socket.port, srtpProfiles: const [0x0007]);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 20));
    await server.connected.future;
    expect(server.session.srtpProfile, isNull);
    expect(client.srtpProfile, isNull);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('a lost flight 4 and a lost flight 6 are sent again', () async {
    // Drop the first ServerHello datagram (flight 4) and the first
    // encrypted Finished (flight 6): the client retransmits, the server
    // answers each with its flight again.
    var lostHello = false;
    var lostFinished = false;
    final server = await _Server.start(
      requestClientCertificate: true,
      drop: (d) {
        final epoch = (d[3] << 8) | d[4];
        if (!lostHello && d[0] == 22 && epoch == 0 && d[13] == 2) {
          return lostHello = true;
        }
        if (!lostFinished && d[0] == 22 && epoch == 1) {
          return lostFinished = true;
        }
        return false;
      },
    );
    addTearDown(server.socket.close);
    final client = DtlsClient(_lo, server.socket.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 30));
    expect(lostHello && lostFinished, isTrue);
    expect(server.session.isConnected, isTrue);
    expect(server.session.clientCertificate, client.certificate.cert);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('the P-256 key of a certificate', () {
    for (var i = 0; i < 20; i++) {
      final c = generateSelfSignedCertificate();
      expect(c.publickKey, hasLength(65));
      expect(p256PublicKeyFromCertificate(c.cert), c.publickKey);
    }
    expect(p256PublicKeyFromCertificate(Uint8List.fromList([0x30, 0])), isNull);
  });
}
