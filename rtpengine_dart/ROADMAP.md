# rtpengine_dart roadmap

Stage R0 (done, `664dd03`) is the relay: SDP rewrite, symmetric RTP,
blocking, DTMF injection, pcap recording, timeouts, the REST and SSE
control API. It forwards bytes, so two peers that speak the same protocol
work (RTP, SDES-SRTP, DTLS-SRTP end to end), and it refuses with 501 what
needs it to terminate media: ICE-lite, protocol conversion, rtcp-mux.

The stages below make it a WebRTC gateway: a browser (ICE, DTLS-SRTP,
rtcp-mux) talks to a SIP phone (plain RTP or SDES-SRTP) through it. That
is what `sip_media`'s `MediaAnchor` asks for by default (`iceLite`,
`UDP/TLS/RTP/SAVPF`, `rtcpMux`). The crypto comes from this repository
(`pure_dart_webrtc`, a path dependency): the STUN codec, the DTLS server
session (ECDHE-ECDSA, AES-128-GCM) and the SRTP context.

Each stage keeps the R0 tests green and adds its own; the `sip_media`
real-engine tests and `sip_proxy`'s `anchoring_demo` must keep passing.

## W1. Termination plumbing and ICE-lite (M) ✅

- A leg gets a **transport profile** from its SDP and the flags:
  `relay` (bytes as they come, R0), `rtp`, `sdes` (RTP/SAVP with
  `a=crypto`), `webrtc` (UDP/TLS/RTP/SAVPF, ICE, DTLS, rtcp-mux). The
  anchor terminates a leg only when the two legs' profiles differ;
  otherwise it stays a relay (no CPU cost, no re-encryption).
- Packet path for terminated legs: demultiplex STUN / DTLS / RTP / RTCP
  on one socket (RFC 7983 first-byte ranges), decrypt on ingress,
  encrypt on egress, rtcp-mux on the WebRTC side, split to RTP/RTCP
  ports on the other.
- ICE-lite (RFC 8445 §2.5): per leg `a=ice-ufrag`/`a=ice-pwd`, one host
  candidate per component, `a=ice-lite`; answer Binding requests with
  MESSAGE-INTEGRITY (short-term credentials) and FINGERPRINT; the
  source of a valid check (USE-CANDIDATE) becomes the leg's peer,
  replacing symmetric-RTP latching for ICE legs. Consent freshness (RFC
  7675): no valid check for 30 s stops sending.
- `iceLite: true` stops being a 501.
- **Exit:** a STUN client test (correct and wrong passwords, role
  conflict ignored as lite) and an R0 call with one ICE leg.
- **Done:** ICE-lite as planned, with a small STUN codec of its own
  (`stun.dart`: HMAC-SHA1 from `package:crypto`, CRC-32 FINGERPRINT;
  no prints, strict parsing) rather than the repository's STUN server,
  which logs every check. A leg is treated as an ICE agent only when
  its own SDP has ICE, so a SIP phone sent ICE-lite attributes it
  ignores keeps plain symmetric RTP. Brought forward from W3:
  accepting `rtcp-mux` toward a side that offered it, joining and
  splitting RTCP. Transport profiles beyond that wait for W2, where
  the first terminated leg needs them. Tests: candidates and
  credentials in the SDP, 401 for a wrong password, a signed success
  with XOR-MAPPED-ADDRESS, no media before a check, media both ways
  after, checks never relayed, RTCP mux translation, consent expiry,
  and a phone offered ICE-lite that doesn't do it.

## W2. DTLS-SRTP termination (L)

- Per WebRTC leg a DTLS server session (`a=setup:passive`; offers to a
  browser say `actpass`, answers from it are honoured when they make us
  `passive`; `active` is refused until the DTLS client is wired),
  `a=fingerprint` of the engine's ECDSA certificate (one per process,
  `--dtls-cert` to persist it), retransmission of the server flights.
- Keys exported per RFC 5764 for `SRTP_AEAD_AES_128_GCM`; SRTP/SRTCP
  through `SRTPContext`, replay windows included.
- Stats: `dtls: true`, `srtp: true`, handshake time, decrypt failures.
- **Exit:** the repository's own WebRTC client (`peer_connection.dart`)
  completes a handshake with the engine and media round-trips through a
  terminated leg to a plain RTP socket.

## W3. Protocol conversion (L)

- SDP surgery both ways: `RTP/AVP` ↔ `UDP/TLS/RTP/SAVPF` (add or remove
  ICE, fingerprint, setup, rtcp-mux, `a=mid`, `a=rtcp-fb`, BUNDLE for a
  single audio section; drop video toward non-WebRTC legs for now),
  `transportProtocol` honoured, `rtcpMux: true` honoured.
- SDES (RFC 4568) termination: `RTP/SAVP` legs with
  `AES_CM_128_HMAC_SHA1_80`/`_32`, so SIP phones with SRTP talk to
  browsers too; new keys toward the phone, never the browser's.
- RTP header changes needed between them: SSRC and sequence continuity
  across re-INVITEs, RTCP translation (SR/RR passed, feedback the SIP
  side can't use dropped).
- **Exit:** `MediaAnchor` with its defaults works end to end:
  `sip_proxy` anchoring example with a WebRTC client on one side and a
  plain RTP phone on the other, audio both ways.

## W4. Browser interop and hardening (M)

- A real Chrome (headless, through Playwright) calls a flutter_sip_ua
  phone through `sip_proxy` + `rtpengine_dart`; Firefox the same.
- Load: 100 terminated calls on one core with the latency and loss gate
  dart_pabx uses for its own media engine.
- Limits: per-call port and CPU budgets, DTLS handshake flood
  protection, certificate rotation.
- **Exit:** the browser tests in CI; numbers in the README.

## Open decisions

- dart_pabx has its own media engine for its calls; whether its WSS
  softphones go through rtpengine_dart for WebRTC browsers, or the
  engine gets the same termination code, is decided at W3.
- The DTLS client role (`a=setup:active`) only if a browser or gateway
  needs it.
