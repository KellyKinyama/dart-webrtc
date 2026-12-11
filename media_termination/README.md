# media_termination

Terminating WebRTC and SIP media in pure Dart, for anything that sits in
the media path: [rtpengine_dart](../rtpengine_dart) and dart_pabx's media
engine both use it.

- `Stun`, `StunMessage`: the STUN an ICE-lite agent needs (RFC 8445
  §2.5, RFC 8489): parse and check a Binding request's short-term
  credentials, answer it.
- `DtlsIdentity`, `DtlsSrtpEndpoint`: DTLS-SRTP (RFC 5764) as the DTLS
  server, over dart-webrtc's DTLS. The peer must present a certificate,
  prove it holds its key, and match the `a=fingerprint` its SDP
  announced (`expectFingerprint`, RFC 5763 §5) before there are any
  keys. `use_srtp` picks `SRTP_AEAD_AES_128_GCM` or
  `SRTP_AES128_CM_HMAC_SHA1_80`; the keys are exposed (`keys`) for a
  caller with its own SRTP, and `encryptRtp`/`decryptRtp` (and RTCP)
  work for either profile.
- `SrtpContext`, `SrtpSession`, `SrtpKeyMaterial`: SRTP and SRTCP
  (RFC 3711) with AES-CM and HMAC-SHA1, as for SDES (RFC 4568,
  `AES_CM_128_HMAC_SHA1_80` and `_32`). A copy of dart_pabx's
  `pabx_rtp` SRTP (also in flutter_sip_ua); keep them in step.

The DTLS client role (`a=setup:active` toward a peer) isn't there yet.
