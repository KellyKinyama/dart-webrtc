// The only file that reaches into pure_dart_webrtc's DTLS and SRTP code.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pure_dart_webrtc/src/dtls/cert/ecdsa_cert.dart';
import 'package:pure_dart_webrtc/src/dtls/server/dtls_session.dart';
import 'package:pure_dart_webrtc/src/rtp/packet.dart';
import 'package:pure_dart_webrtc/src/srtp/crypto_gcm.dart';
import 'package:pure_dart_webrtc/src/srtp/protection_profiles.dart';
import 'package:pure_dart_webrtc/src/srtp/srtp_context.dart';

/// The anchor's DTLS identity: a self-signed ECDSA (P-256) certificate,
/// one per process, and its SDP fingerprint (RFC 8122).
final class DtlsIdentity {
  DtlsIdentity() : certificate = generateSelfSignedCertificate();

  final EcdsaCert certificate;

  /// `sha-256 AB:CD:...`, for `a=fingerprint:`.
  late final String fingerprint = 'sha-256 ${[
    for (final b in sha256.convert(certificate.cert).bytes)
      b.toRadixString(16).padLeft(2, '0').toUpperCase(),
  ].join(':')}';
}

/// The anchor's end of one DTLS-SRTP association (RFC 5764), in the DTLS
/// server role (`a=setup:passive`): handshake records in, SRTP keys
/// (`SRTP_AEAD_AES_128_GCM`, RFC 7714) out, then SRTP and SRTCP both
/// ways.
final class DtlsSrtpEndpoint {
  DtlsSrtpEndpoint(DtlsIdentity identity, void Function(Uint8List) send) {
    _session = DtlsSession(
      serverCert: identity.certificate,
      sendRaw: (bytes) => send(Uint8List.fromList(bytes)),
    )..onConnected = () => unawaited(_key());
  }

  late final DtlsSession _session;
  SRTPContext? _srtp;
  final DateTime _started = DateTime.now();

  /// How long the handshake took, once keys are ready.
  Duration? handshakeTime;

  /// Called once SRTP keys are ready.
  void Function()? onConnected;

  bool get connected => _srtp != null;
  bool get failed => _session.isFailed;

  static const _profile = ProtectionProfile.aes_128_gcm;

  Future<void> _records = Future.value();

  /// A DTLS record from the peer. Records are handled one at a time, in
  /// arrival order: a flight spans several datagrams.
  Future<void> handleDtls(Uint8List datagram) =>
      _records = _records.then((_) async {
        try {
          await _session.handleDatagram(datagram);
        } on Object {
          // The session marks itself failed; later records are dropped.
        }
      });

  Future<void> _key() async {
    if (_srtp != null) return;
    final k = _profile.keyLength();
    final s = _profile.saltLength();
    final m = _session.context.exportKeyingMaterial(2 * k + 2 * s);
    final clientKey = Uint8List.fromList(m.sublist(0, k));
    final serverKey = Uint8List.fromList(m.sublist(k, 2 * k));
    final clientSalt = Uint8List.fromList(m.sublist(2 * k, 2 * k + s));
    final serverSalt = Uint8List.fromList(m.sublist(2 * k + s, 2 * k + 2 * s));
    final ctx = SRTPContext(protectionProfile: _profile)
      // As the DTLS server: we send with the server's keys.
      ..outboundGcm = await GCM.newGCM(serverKey, serverSalt)
      ..inboundGcm = await GCM.newGCM(clientKey, clientSalt);
    _srtp = ctx;
    handshakeTime = DateTime.now().difference(_started);
    onConnected?.call();
  }

  Future<Uint8List> decryptRtp(Uint8List srtp) =>
      _srtp!.decryptRtpPacket(Packet.unmarshal(srtp));

  Future<Uint8List> encryptRtp(Uint8List rtp) =>
      _srtp!.encryptRtpPacket(Packet.unmarshal(rtp));

  Future<Uint8List> decryptRtcp(Uint8List srtcp) =>
      _srtp!.decryptRtcpPacket(srtcp);

  Future<Uint8List> encryptRtcp(Uint8List rtcp) =>
      _srtp!.encryptRtcpPacket(rtcp);

  void close() => _srtp?.close();
}
