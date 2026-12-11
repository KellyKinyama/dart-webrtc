import 'dart:typed_data';

import 'handshake.dart';

/// CertificateRequest (RFC 5246 §7.4.4) for an ECDSA client certificate:
/// `ecdsa_sign`, `ecdsa_secp256r1_sha256`, no certificate authorities
/// (WebRTC certificates are self-signed; the SDP fingerprint vouches).
class CertificateRequest {
  static const int ecdsaSign = 64;

  ContentType getContentType() => ContentType.content_handshake;

  HandshakeType getHandshakeType() => HandshakeType.certificate_request;

  Uint8List marshal() => Uint8List.fromList([
        1, ecdsaSign, // certificate_types
        0, 2, 4, 3, // supported_signature_algorithms: sha256 + ecdsa
        0, 0, // certificate_authorities: none
      ]);
}
