// Integration test for the new modular [DtlsServer] / [DtlsSession]
// dispatcher. Drives a full DTLS 1.2 handshake against the existing
// [DtlsClient] and confirms that an application_data record is delivered
// through the per-peer [DtlsSession.onApplicationData] callback.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_server.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/src/dtls/cert/ecdsa_cert.dart';
import 'package:test/test.dart';

void main() {
  test('DtlsServer accepts a DtlsClient and surfaces application_data',
      () async {
    final server = await DtlsServer.bind(
      InternetAddress.loopbackIPv4,
      0,
      certificate: generateSelfSignedCertificate(),
    );
    addTearDown(server.close);

    final connectedCompleter = Completer<DtlsSession>();
    final appDataCompleter = Completer<Uint8List>();

    server.onSession = (session, _, __) {
      session.onConnected = () {
        if (!connectedCompleter.isCompleted) {
          connectedCompleter.complete(session);
        }
      };
      session.onApplicationData = (data) {
        if (!appDataCompleter.isCompleted) {
          appDataCompleter.complete(data);
        }
      };
    };

    final client = DtlsClient(InternetAddress.loopbackIPv4, server.port);
    addTearDown(client.close);

    await client.connect().timeout(const Duration(seconds: 10));

    final session =
        await connectedCompleter.future.timeout(const Duration(seconds: 5));
    expect(session.isConnected, isTrue);

    final payload = Uint8List.fromList('hello-modular'.codeUnits);
    await client.sendApplicationData(payload);

    final received =
        await appDataCompleter.future.timeout(const Duration(seconds: 5));
    expect(received, equals(payload));
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('handshake completes when records are fragmented (small MTU)', () async {
    // Force every server-sent handshake message that exceeds 80 body
    // bytes (Certificate ~295 B, ServerKeyExchange ~140 B, even
    // ServerHello may exceed) to be split across multiple DTLS records.
    final server = await DtlsServer.bind(
      InternetAddress.loopbackIPv4,
      0,
      certificate: generateSelfSignedCertificate(),
      maxHandshakeFragmentLength: 80,
    );
    addTearDown(server.close);

    final connectedCompleter = Completer<DtlsSession>();
    final appDataCompleter = Completer<Uint8List>();

    server.onSession = (session, _, __) {
      session.onConnected = () {
        if (!connectedCompleter.isCompleted) {
          connectedCompleter.complete(session);
        }
      };
      session.onApplicationData = (data) {
        if (!appDataCompleter.isCompleted) {
          appDataCompleter.complete(data);
        }
      };
    };

    final client = DtlsClient(InternetAddress.loopbackIPv4, server.port);
    addTearDown(client.close);

    await client.connect().timeout(const Duration(seconds: 10));

    final session =
        await connectedCompleter.future.timeout(const Duration(seconds: 5));
    expect(session.isConnected, isTrue);

    final payload = Uint8List.fromList('hello-fragmented'.codeUnits);
    await client.sendApplicationData(payload);

    final received =
        await appDataCompleter.future.timeout(const Duration(seconds: 5));
    expect(received, equals(payload));
  }, timeout: const Timeout(Duration(seconds: 25)));

  test(
      'a retransmitted first ClientHello neither restarts nor breaks the '
      'handshake', () async {
    // A relay between the client and a session: the client's first
    // ClientHello (no cookie) is handed to the session again before the
    // cookie comes back (the HelloVerifyRequest must be the same one) and
    // after flight 4 (a stale copy: ignored), as a browser's 50 ms
    // retransmissions do when the server is slow.
    final relay = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(relay.close);
    InternetAddress? clientAddress;
    int? clientPort;
    final hvrs = <List<int>>[];
    final session = DtlsSession(
      serverCert: generateSelfSignedCertificate(),
      sendRaw: (bytes) {
        // Handshake type 3: HelloVerifyRequest.
        if (bytes.length > 13 && bytes[0] == 22 && bytes[13] == 3) {
          hvrs.add(List.of(bytes));
          // Browsers drop a repeated message by its message_seq;
          // DtlsClient would fail on it.
          if (hvrs.length > 1) return;
        }
        relay.send(bytes, clientAddress!, clientPort!);
      },
    );
    final connected = Completer<void>();
    session.onConnected = connected.complete;
    Uint8List? firstHello;
    var hellos = 0;
    // One record at a time, as DtlsSrtpEndpoint feeds its session.
    var chain = Future<void>.value();
    void feed(Uint8List d) =>
        chain = chain.then((_) => session.handleDatagram(d));
    relay.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = relay.receive();
      if (d == null) return;
      clientAddress = d.address;
      clientPort = d.port;
      final isHello = d.data.length > 13 && d.data[0] == 22 && d.data[13] == 1;
      if (isHello) hellos++;
      if (isHello && hellos == 1) firstHello = d.data;
      feed(d.data);
      if (isHello && hellos == 1) feed(d.data); // before the cookie
      // After flight 4 (the cookie ClientHello was just handled).
      if (isHello && hellos == 2) feed(firstHello!);
    });

    final client = DtlsClient(InternetAddress.loopbackIPv4, relay.port);
    addTearDown(client.close);
    await client.connect().timeout(const Duration(seconds: 10));
    await connected.future.timeout(const Duration(seconds: 5));
    expect(session.isConnected, isTrue);
    expect(hvrs, hasLength(2));
    // The same message (the record header's sequence number differs).
    expect(hvrs[1].sublist(13), hvrs[0].sublist(13),
        reason: 'the same HelloVerifyRequest');
  }, timeout: const Timeout(Duration(seconds: 25)));
}
