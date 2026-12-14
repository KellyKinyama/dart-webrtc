// W16: application data both ways once the handshake is done - what a
// protocol run over DTLS (TURN over DTLS, RFC 7350) needs - and the server
// certificate for the client to pin, and certificates loaded from PEM.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:pure_dart_webrtc/src/dtls/cert/ecdsa_cert.dart';
import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:pure_dart_webrtc/src/dtls/handshake/handshake.dart'
    show ContentType, ProtocolVersion;
import 'package:pure_dart_webrtc/src/dtls/record_layer_header.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_server.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:test/test.dart';

Future<(DtlsServer, DtlsSession, DtlsClient)> connected(
    {EcdsaCert? cert, InternetAddress? at}) async {
  final addr = at ?? InternetAddress.loopbackIPv4;
  final server = await DtlsServer.bind(addr, 0,
      certificate: cert ?? generateSelfSignedCertificate());
  addTearDown(server.close);
  final session = Completer<DtlsSession>();
  server.onSession = (s, _, __) => s.onConnected = () => session.complete(s);
  final client = DtlsClient(addr, server.port);
  addTearDown(client.close);
  await client.connect().timeout(const Duration(seconds: 15));
  return (server, await session.future, client);
}

void main() {
  test(
      'the server session sends application data; the client gets it, '
      'in order', () async {
    final (_, session, client) = await connected();
    final got = <List<int>>[];
    client.onApplicationData = got.add;
    for (var i = 0; i < 20; i++) {
      await session.sendApplicationData(Uint8List.fromList([i, i, i]));
    }
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (got.length < 20 && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(got, [
      for (var i = 0; i < 20; i++) [i, i, i]
    ]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('an echo both ways', () async {
    final (_, session, client) = await connected();
    session.onApplicationData = (d) =>
        session.sendApplicationData(Uint8List.fromList(d.reversed.toList()));
    final reply = Completer<List<int>>();
    client.onApplicationData = reply.complete;
    await client.sendApplicationData(Uint8List.fromList([1, 2, 3]));
    expect(await reply.future.timeout(const Duration(seconds: 5)), [3, 2, 1]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
      'a record that fails authentication is dropped, the next one '
      'arrives', () async {
    final (_, session, client) = await connected();
    final got = <List<int>>[];
    client.onApplicationData = got.add;
    // A forged application_data record (epoch 1) on the client's socket.
    final forged = Uint8List.fromList(
        [23, 254, 253, 0, 1, 0, 0, 0, 0, 0, 99, 0, 30, ...List.filled(30, 7)]);
    final raw = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(raw.close);
    raw.send(forged, InternetAddress.loopbackIPv4, client.socket.port);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await session.sendApplicationData(Uint8List.fromList([5]));
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (got.isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(got, [
      [5]
    ]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a burst of 300 records all arrive (no send is dropped)', () async {
    final (_, session, client) = await connected();
    final got = <int>[];
    client.onApplicationData = (d) => got.add(d[0] | d[1] << 8);
    for (var i = 0; i < 300; i++) {
      unawaited(session.sendApplicationData(
          Uint8List.fromList([i & 0xff, i >> 8, ...List.filled(1000, 0)])));
    }
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (got.length < 300 && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(got, List.generate(300, (i) => i));
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('the data is taken when sent: changing the buffer after is safe',
      () async {
    final (_, session, client) = await connected();
    final reply = Completer<List<int>>();
    client.onApplicationData = reply.complete;
    final buf = Uint8List.fromList([1, 1]);
    unawaited(session.sendApplicationData(buf));
    buf[0] = 9;
    expect(await reply.future.timeout(const Duration(seconds: 5)), [1, 1]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('an encrypted record that is not application data is not delivered',
      () async {
    final (_, session, client) = await connected();
    final got = <List<int>>[];
    client.onApplicationData = got.add;
    // An encrypted alert, under the session's own keys, then real data.
    final ctx = session.context;
    final header = RecordLayerHeader(
        contentType: ContentType.content_alert,
        protocolVersion: ProtocolVersion(254, 253),
        epoch: ctx.serverEpoch,
        sequenceNumber: 1000,
        contentLen: 2);
    final alert = await ctx.gcm
        .encrypt(header, Uint8List.fromList([...header.marshal(), 1, 0]));
    final raw = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(raw.close);
    raw.send(alert, InternetAddress.loopbackIPv4, client.socket.port);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await session.sendApplicationData(Uint8List.fromList([4]));
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (got.isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(got, [
      [4]
    ]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('sendApplicationData before the handshake throws', () async {
    final s = DtlsSession(
        serverCert: generateSelfSignedCertificate(), sendRaw: (_) {});
    expect(() => s.sendApplicationData(Uint8List(1)), throwsStateError);
  });

  test("the client exposes the server's certificate", () async {
    final cert = generateSelfSignedCertificate();
    final (_, _, client) = await connected(cert: cert);
    expect(client.serverCertificate, cert.cert);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('over IPv6', () async {
    final (_, session, client) =
        await connected(at: InternetAddress.loopbackIPv6);
    final reply = Completer<List<int>>();
    client.onApplicationData = reply.complete;
    await session.sendApplicationData(Uint8List.fromList([6]));
    expect(await reply.future.timeout(const Duration(seconds: 5)), [6]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('EcdsaCert.fromPem: a P-256 certificate and key from PEM', () async {
    final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
    final priv = pair.privateKey as ECPrivateKey;
    final pub = pair.publicKey as ECPublicKey;
    final csr = X509Utils.generateEccCsrPem({'CN': 'turn.example'}, priv, pub);
    final certPem = X509Utils.generateSelfSignedCertificate(priv, csr, 30);
    final keyPem = CryptoUtils.encodeEcPrivateKeyToPem(priv);
    final cert = EcdsaCert.fromPem(certPem: certPem, keyPem: keyPem);
    expect(cert.cert, decodePemToDer(certPem));
    expect(cert.privateKey, hasLength(32));
    expect(cert.publickKey, hasLength(65));
    final (_, _, client) = await connected(cert: cert);
    expect(client.serverCertificate, cert.cert);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('EcdsaCert.fromPem: a key of another curve is refused', () {
    final pair = CryptoUtils.generateEcKeyPair(curve: 'secp384r1');
    final priv = pair.privateKey as ECPrivateKey;
    final pub = pair.publicKey as ECPublicKey;
    final csr = X509Utils.generateEccCsrPem({'CN': 'x'}, priv, pub);
    final certPem = X509Utils.generateSelfSignedCertificate(priv, csr, 30);
    expect(
        () => EcdsaCert.fromPem(
            certPem: certPem,
            keyPem: CryptoUtils.encodeEcPrivateKeyToPem(priv)),
        throwsA(isA<ArgumentError>()
            .having((e) => '${e.message}', 'message', contains('P-256'))));
  });
}
