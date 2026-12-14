/// DTLS 1.2 (RFC 6347) on its own, for protocols other than WebRTC run over
/// it (TURN over DTLS, RFC 7350): a client, a multi-peer server, and the
/// transport-free per-peer session a caller can drive from its own socket.
/// ECDHE-ECDSA with AES-128-GCM; certificates are P-256.
library;

export 'src/dtls/cert/ecdsa_cert.dart'
    show EcdsaCert, generateSelfSignedCertificate;
export 'src/dtls/client/dtls_client.dart' show DtlsClient;
export 'src/dtls/server/dtls_server.dart' show DtlsServer, PeerKey;
export 'src/dtls/server/dtls_session.dart'
    show DtlsSession, ApplicationDataHandler;
