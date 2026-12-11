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

import 'sdes_srtp.dart';

/// The `use_srtp` protection profiles (RFC 5764, RFC 7714) supported.
abstract final class SrtpProfile {
  /// SRTP_AEAD_AES_128_GCM: 16-byte keys, 12-byte salts.
  static const aeadAes128Gcm = 0x0007;

  /// SRTP_AES128_CM_HMAC_SHA1_80: 16-byte keys, 14-byte salts; the same
  /// cipher as SDES's `AES_CM_128_HMAC_SHA1_80`.
  static const aes128CmHmacSha1_80 = 0x0001;

  static int keyLength(int profile) => 16;
  static int saltLength(int profile) => profile == aeadAes128Gcm ? 12 : 14;
}

/// The SRTP keys of a DTLS-SRTP association, from our side: [local] for
/// what we send, [remote] for what the peer sends.
typedef DtlsSrtpKeys = ({
  int profile,
  Uint8List localKey,
  Uint8List localSalt,
  Uint8List remoteKey,
  Uint8List remoteSalt,
});

/// Our DTLS identity: a self-signed ECDSA (P-256) certificate, one per
/// process, and its SDP fingerprint (RFC 8122).
final class DtlsIdentity {
  DtlsIdentity() : certificate = generateSelfSignedCertificate();

  final EcdsaCert certificate;

  /// `sha-256 AB:CD:...`, for `a=fingerprint:`.
  late final String fingerprint = 'sha-256 ${_hex(sha256, certificate.cert)}';
}

String _hex(Hash hash, List<int> data) => [
      for (final b in hash.convert(data).bytes)
        b.toRadixString(16).padLeft(2, '0').toUpperCase(),
    ].join(':');

/// Our end of one DTLS-SRTP association (RFC 5764), in the DTLS server
/// role (`a=setup:passive`): handshake records in, SRTP keys out.
///
/// With [verifyPeer] (the default) the peer must present a certificate
/// and prove it holds its key, and that certificate must match the
/// fingerprint its SDP announced ([expectFingerprint], RFC 5763 §5):
/// until both are known and agree there are no keys, so media to or
/// from someone else on the path is never accepted. [srtpProfiles] are
/// the profiles accepted, in preference order.
final class DtlsSrtpEndpoint {
  DtlsSrtpEndpoint(
    DtlsIdentity identity,
    void Function(Uint8List) send, {
    this.verifyPeer = true,
    this.srtpProfiles = const [
      SrtpProfile.aeadAes128Gcm,
      SrtpProfile.aes128CmHmacSha1_80,
    ],
  }) {
    _session = DtlsSession(
      serverCert: identity.certificate,
      sendRaw: (bytes) => send(Uint8List.fromList(bytes)),
      requestClientCertificate: verifyPeer,
      srtpProfiles: srtpProfiles,
    )
      ..onConnected = _onHandshake
      ..onError = (e, _) => _failure ??= '$e';
  }

  final bool verifyPeer;
  final List<int> srtpProfiles;
  late final DtlsSession _session;
  final DateTime _started = DateTime.now();

  /// How long until keys were ready.
  Duration? handshakeTime;

  /// Called once keys are ready.
  void Function()? onConnected;

  /// Keys are ready (and the peer verified, with [verifyPeer]).
  bool get connected => _keys != null;

  /// The handshake failed, or the peer isn't who its SDP said.
  bool get failed => _failure != null || _session.isFailed;

  /// Why it [failed].
  String? get failure => _failure;
  String? _failure;

  DtlsSrtpKeys? get keys => _keys;
  DtlsSrtpKeys? _keys;

  bool _handshakeDone = false;
  String? _expected;
  Future<void> _records = Future.value();

  /// The `a=fingerprint` value (`sha-256 AB:CD:...`) the peer's SDP
  /// announced; a new one (a re-INVITE) is checked again.
  void expectFingerprint(String? fingerprint) {
    _expected = fingerprint?.trim();
    _check();
  }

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

  void _onHandshake() {
    _handshakeDone = true;
    _check();
  }

  void _check() {
    if (!_handshakeDone || failed) return;
    if (verifyPeer) {
      final expected = _expected;
      final cert = _session.clientCertificate;
      if (expected == null || cert == null) return;
      if (!_matches(expected, cert)) {
        _failure = 'certificate does not match a=fingerprint:$expected';
        _keys = null;
        _close();
        return;
      }
    }
    if (_keys == null) unawaited(_key());
  }

  static bool _matches(String expected, Uint8List cert) {
    final space = expected.indexOf(' ');
    if (space < 0) return false;
    final hash = switch (expected.substring(0, space).toLowerCase()) {
      'sha-1' => sha1,
      'sha-224' => sha224,
      'sha-256' => sha256,
      'sha-384' => sha384,
      'sha-512' => sha512,
      _ => null,
    };
    return hash != null &&
        _hex(hash, cert) == expected.substring(space + 1).trim().toUpperCase();
  }

  Future<void> _key() async {
    final profile = _session.srtpProfile;
    if (profile == null) {
      _failure = 'no SRTP protection profile in common';
      return;
    }
    final k = SrtpProfile.keyLength(profile);
    final s = SrtpProfile.saltLength(profile);
    final m = _session.context.exportKeyingMaterial(2 * k + 2 * s);
    Uint8List at(int from, int n) =>
        Uint8List.fromList(m.sublist(from, from + n));
    // client key, server key, client salt, server salt; we are the server.
    final keys = (
      profile: profile,
      localKey: at(k, k),
      localSalt: at(2 * k + s, s),
      remoteKey: at(0, k),
      remoteSalt: at(2 * k, s),
    );
    if (profile == SrtpProfile.aeadAes128Gcm) {
      _gcm = SRTPContext(protectionProfile: ProtectionProfile.aes_128_gcm)
        ..outboundGcm = await GCM.newGCM(keys.localKey, keys.localSalt)
        ..inboundGcm = await GCM.newGCM(keys.remoteKey, keys.remoteSalt);
    } else {
      const suite = SrtpSuite.aesCm128HmacSha1_80;
      _cmOut =
          SrtpContext(suite, SrtpKeyMaterial(keys.localKey, keys.localSalt));
      _cmIn =
          SrtpContext(suite, SrtpKeyMaterial(keys.remoteKey, keys.remoteSalt));
    }
    if (failed) return;
    _keys = keys;
    handshakeTime = DateTime.now().difference(_started);
    onConnected?.call();
  }

  SRTPContext? _gcm;
  SrtpContext? _cmOut;
  SrtpContext? _cmIn;

  static Uint8List _verified(Uint8List? data) =>
      data ?? (throw const FormatException('SRTP authentication failed'));

  Future<Uint8List> decryptRtp(Uint8List srtp) async => _gcm != null
      ? _gcm!.decryptRtpPacket(Packet.unmarshal(srtp))
      : _verified(_cmIn!.unprotectRtp(srtp));

  Future<Uint8List> encryptRtp(Uint8List rtp) async => _gcm != null
      ? _gcm!.encryptRtpPacket(Packet.unmarshal(rtp))
      : _cmOut!.protectRtp(rtp);

  Future<Uint8List> decryptRtcp(Uint8List srtcp) async => _gcm != null
      ? _gcm!.decryptRtcpPacket(srtcp)
      : _verified(_cmIn!.unprotectRtcp(srtcp));

  Future<Uint8List> encryptRtcp(Uint8List rtcp) async =>
      _gcm != null ? _gcm!.encryptRtcpPacket(rtcp) : _cmOut!.protectRtcp(rtcp);

  void _close() {
    _gcm?.close();
    _gcm = null;
    _cmIn = null;
    _cmOut = null;
  }

  void close() => _close();
}
