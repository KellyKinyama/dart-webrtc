// Builds the canonical handshake message transcript used as input to the
// PRF for both the Extended Master Secret and the Finished verify_data.
//
// The transcript is the concatenation of the raw handshake messages
// (handshake header + body) in this exact order, with the
// HelloVerifyRequest exchange and the first ClientHello dropped per
// RFC 6347 §4.2.1:
//
//   ClientHello        (received)   <- the cookie-bearing one
//   ServerHello        (sent)
//   Certificate        (sent)
//   ServerKeyExchange  (sent)
//   [CertificateRequest (sent)]     when client authentication was asked
//   ServerHelloDone    (sent)
//   [Certificate       (received)]  the client's, when it sent one
//   ClientKeyExchange  (received)
//   [CertificateVerify (received)]  when including it and it was sent
//   [Finished          (received)]   only when including received Finished

import 'dart:typed_data';

import '../handshake/handshake.dart';
import '../handshake/handshake_context.dart';

/// Concatenates the handshake transcript from a context.
///
/// Without options it ends at the ClientKeyExchange: the input of the
/// extended master secret and of the client's CertificateVerify.
/// [includeCertificateVerify] adds the client's CertificateVerify (for the
/// client's Finished); [includeReceivedFinished] adds that too, for the
/// verify_data of the server's Finished.
Uint8List buildHandshakeTranscript(
  HandshakeContext context, {
  bool includeCertificateVerify = false,
  bool includeReceivedFinished = false,
}) {
  final sent = context.HandshakeMessagesSent;
  final received = context.HandshakeMessagesReceived;
  final out = BytesBuilder();
  _append(out, received, HandshakeType.client_hello);
  _append(out, sent, HandshakeType.server_hello);
  _append(out, sent, HandshakeType.certificate);
  _append(out, sent, HandshakeType.server_key_exchange);
  _optional(out, sent, HandshakeType.certificate_request);
  _append(out, sent, HandshakeType.server_hello_done);
  _optional(out, received, HandshakeType.certificate);
  _append(out, received, HandshakeType.client_key_exchange);
  if (includeCertificateVerify || includeReceivedFinished) {
    _optional(out, received, HandshakeType.certificate_verify);
  }
  if (includeReceivedFinished) {
    _append(out, received, HandshakeType.finished);
  }
  return out.toBytes();
}

void _optional(
  BytesBuilder out,
  Map<HandshakeType, Uint8List> messages,
  HandshakeType type,
) {
  final msg = messages[type];
  if (msg != null) out.add(msg);
}

void _append(
  BytesBuilder out,
  Map<HandshakeType, Uint8List> messages,
  HandshakeType type,
) {
  final msg = messages[type];
  if (msg == null) {
    throw StateError('transcript missing handshake message: $type');
  }
  out.add(msg);
}
