## Unreleased

- DTLS application data both ways (W16), as protocols run over DTLS need
  (TURN over DTLS, RFC 7350): `DtlsSession.sendApplicationData` sends
  from the server side (sends kept in order); `DtlsClient.onApplicationData`
  delivers what the server sends once the handshake is done, decrypted, in
  arrival order (records failing authentication, and encrypted records that
  aren't application data, are dropped). `DtlsClient.serverCertificate`
  (DER) for the caller to pin - the client checks nothing itself.
  `EcdsaCert.fromPem` loads a P-256 certificate and key (SEC1 or PKCS#8).
  `DtlsClient` binds IPv6 for an IPv6 server. `package:pure_dart_webrtc/dtls.dart`
  exports the DTLS client, server, session and certificates.
- `DtlsServer`: datagrams the socket refuses (Windows refuses most
  back-to-back sends) are retried, not lost - a burst of records, a flight
  or application data, used to lose all but the first few.
- DTLS application data both ways (W16), as protocols run over DTLS need
  (TURN over DTLS, RFC 7350): `DtlsSession.sendApplicationData` sends
  from the server side (sends kept in order); `DtlsClient.onApplicationData`
  delivers what the server sends once the handshake is done, decrypted, in
  arrival order (records failing authentication, and encrypted records that
  aren't application data, are dropped). `DtlsClient.serverCertificate`
  (DER) for the caller to pin - the client checks nothing itself.
  `EcdsaCert.fromPem` loads a P-256 certificate and key (SEC1 or PKCS#8).
  `DtlsClient` binds IPv6 for an IPv6 server. `package:pure_dart_webrtc/dtls.dart`
  exports the DTLS client, server, session and certificates.
- `DtlsServer`: datagrams the socket refuses (Windows refuses most
  back-to-back sends) are retried, not lost - a burst of records, a flight
  or application data, used to lose all but the first few.
- DTLS server: a retransmitted first ClientHello (browsers resend after
  50 ms when the HelloVerifyRequest is slow) no longer restarts the
  handshake: it gets the same HelloVerifyRequest before the cookie comes
  back and is ignored after. It used to send a fresh HelloVerifyRequest
  to a client already past it (Chrome aborts: unexpected_message) and
  put the stale ClientHello in the transcript (keys mismatch). Ignored
  ClientHellos leave the transcript alone.
- TURN over TCP and TLS: `TurnServer.serve(connections)` takes a
  `ServerSocket` or `SecureServerSocket`; STUN and ChannelData framed on
  the stream (RFC 8656 §12.5, ChannelData padded to 4 bytes); an allocation
  ends with its connection; garbage closes the connection.
- `TurnServer.bind(allowPeer:)`: peers relays may reach; others get 403
  and nothing is relayed to them (a relay for one service can't reach the
  rest of its network).
- `DtlsClient`: datagrams that aren't DTLS (RFC 7983: STUN answers,
  SRTP) never reach the handshake, which used to fail on them; they go to
  `onApplicationDatagram` or are dropped. `beforeHandshake` runs on the
  bound socket before the ClientHello (ICE checks, as a browser sends).

## 1.1.0

- TURN server (W14), `package:pure_dart_webrtc/turn.dart`: `TurnServer`
  (RFC 8656 over UDP) with Allocate / Refresh / CreatePermission /
  ChannelBind, Send / Data indications and ChannelData; long-term
  credentials with server nonces (401 / 438), signed responses, lifetime
  clamping, permission (300 s), channel (600 s) and allocation expiry.
  `turnRestPassword` / `turnRestPasswordLookup` implement TURN REST
  (Galène's `"credentialType": "hmac-sha1"`). Its own STUN/TURN codec
  (`StunPacket`, `StunAttr`, `turnLongTermKey`, ChannelData helpers)
  leaves the ICE STUN path untouched.
- Shared UDP port (W12): `RtcUdpMux.bind(address, port)` owns one socket
  for many connections; `RTCPeerConnection.bindMux(mux)` attaches a
  connection to it. Binding requests are routed by the local ICE ufrag and
  must pass MESSAGE-INTEGRITY before the sender's address is pinned; STUN
  responses reach the transport that sent the query; ICE restarts
  re-register the new ufrag; closing a connection leaves the mux open.
  `RtcUdpTransport.localUfrag` is new.
- Per-SSRC stats (W15): `getStats()` now also reports `inbound-rtp-<ssrc>`
  (packets, payload bytes, RFC 3550 loss with sequence wrap and late
  packets, interarrival jitter in seconds, mid, rid), `outbound-rtp-<ssrc>`
  (packets / bytes actually sent) and `remote-inbound-rtp-<ssrc>` from
  receiver reports (fraction lost, packets lost, jitter, round-trip time
  from LSR/DLSR against the SRs we sent). Collected by the new
  `RtpStatsCollector` (`lib/webrtc/rtp_stats.dart`).
- Pure-Dart RTP payload formats (W13), `package:pure_dart_webrtc/rtp_codecs.dart`
  (no FFI): VP8 `Vp8Descriptor` / `vp8IsKeyframe` / `Vp8Depacketizer` and
  `packetizeVp8Frame(pictureId:)`; VP9 `Vp9Descriptor` (flexible and
  non-flexible, scalability structure) / `vp9IsKeyframe` /
  `packetizeVp9Frame` / `Vp9Depacketizer`; AV1 `Av1AggregationHeader`,
  LEB128 helpers, `packetizeAv1TemporalUnit` / `Av1Depacketizer` /
  `av1IsKeyframe`; Opus `packetizeOpusFrame`; H.264 re-exported.
  Depacketizers drop a frame on any sequence gap.
- Host candidates (W11): `bind` advertises `announceAddresses` (new), else
  `announceAddress`, else the bound address — and for a wildcard bind
  (`0.0.0.0` / `::`) every non-loopback interface address of that family,
  instead of the unroutable wildcard itself. Each gets its own foundation
  and a descending RFC 8445 priority; the trickled candidates now carry the
  same priority as the SDP ones (previously a different hardcoded value).
- Peer migration (W10b): with `RtcUdpTransport.migrateOnNomination` (set
  by `RTCPeerConnection.bind`), an authenticated USE-CANDIDATE check from
  a new address moves the single secured peer — DTLS session and SRTP keys
  — to that address (`onPeerMigrated`), so media survives an ICE restart
  or network change. `RtcPeerTransport.remoteAddress` / `remotePort` are
  now mutable. Raw transports keep the old behaviour.
- Simulcast receive (W8), opt-in via `RTCConfiguration.acceptSimulcast`:
  answers mirror `a=rid:… send` as `recv` and `a=simulcast:send` as
  `recv`, and accept the RID / repaired-RID extensions. `onTrack` fires
  once per RID (`RTCTrackEvent.rid`); `RTCRtpReceiver.rids` and
  `onRtpForRid(rid)` deliver each layer (RTX via repaired-RID, later
  packets via the learnt SSRC) while `onRtp` keeps carrying everything.
  `RtpDemuxer.lastRid` exposes the layer of the last routed packet.
- RTP header extensions (W7): `RTCConfiguration.audioHeaderExtensions` /
  `videoHeaderExtensions` choose what offers advertise and what answers
  accept, per media kind (null keeps mid / abs-send-time / transport-cc).
  New URIs: `SdpRtpExtension.ridUri`, `repairedRidUri`,
  `dependencyDescriptorUri`, `audioLevelUri`, `videoOrientationUri`.
  `RTCRtpTransceiver.negotiatedExtensions` (URI → id) is filled when an
  answer is applied. `SdpOfferBuilder.addVideo/addAudio(extensions:)` and
  `SdpAnswerBuilder.extensionsForKind` carry the per-section lists.
- ICE restart (W10): `RTCPeerConnection.restartIce()` and
  `createOffer(iceRestart: true)` generate fresh ICE credentials; a remote
  offer with a new `ice-ufrag` is answered with fresh credentials too
  (RFC 8445 §9). Applying the local description updates the transport's
  STUN password (`RtcUdpTransport.stunPassword` is now settable), unless
  `bind(stunPassword:)` pinned one. A restart that moves the browser to a
  new address keeps its DTLS/SRTP state via peer migration (W10b).
- Renegotiation on a live connection (W5): transceivers added after DTLS
  (locally or by a remote re-offer) can send RTP/RTCP; `onTrack` fires once
  when the remote starts sending a section (and again only after it
  stopped), with `streams` / track id from the remote `a=msid`; a remote
  answer no longer drops a connected PC back to checking/connecting.
- Sender identity (W4): every `RTCRtpSender` has an `ssrc` (random,
  non-zero) and `streamIds`; `RTCPeerConnection.cname` is shared by all
  senders. Offers (and answers whose direction includes sending)
  advertise `a=msid:<stream> <track>` plus `a=ssrc` `cname`/`msid` lines;
  `addTrack(track, stream)` and the new `addTransceiver(streams:)` set the
  msid stream id (previously ignored). `send()` stamps the sender SSRC on
  a copy of the packet, so the wire matches the SDP and a buffer can be
  fanned out to several senders. RTCP feedback about a sender is routed
  before it has sent anything. New `SdpSenderInfo`,
  `SdpOfferBuilder.addVideo/addAudio(sender:)`,
  `SdpAnswerBuilder.sendersForMid`.
- `RTCRtpTransceiver.setCodecPreferences` (W9): restricts and orders the
  codecs used by offers and answers from the next negotiation (an empty
  list resets). Answers now pick each section's codec from its own
  transceiver's codec list instead of a list pooled across all
  transceivers, so preferences don't leak between sections.
  `SdpAnswerBuilder.codecsForMid` carries the per-section lists.
- RTCP send API (W6): `RTCRtpSender.sendRtcp` / `RTCRtpReceiver.sendRtcp`
  (typed packets, one compound datagram) and `sendRtcpBytes`; hooks are
  installed when DTLS completes.
- Public RTCP library `package:pure_dart_webrtc/rtcp.dart` (W1): `parseRtcp`
  / `marshalRtcp` for compound packets and typed `SenderReport`,
  `ReceiverReport`, `SourceDescription`, `Goodbye`, `TransportLayerNack`
  (+ `NackPair.fromSequenceNumbers`), `PictureLossIndication`,
  `FullIntraRequest`, `ReceiverEstimatedMaximumBitrate` and
  `TransportLayerCC` (TWCC). Other packets round-trip as `RawRtcpPacket`.
  Malformed input only raises `RtcpFormatException`. Tested against pion's
  byte vectors and fuzzed. The older `lib/src/rtcp/rtcp_*.dart` classes are
  untouched; they are unused and fail on valid input (double byte swap).
- Inbound RTP/RTCP routing per transceiver (W2):
  - New `RtpDemuxer` (`lib/webrtc/rtp_demux.dart`): RTP is routed by the
    `sdes:mid` header extension (one- and two-byte forms), learnt SSRC,
    `a=ssrc` / `a=ssrc-group`, then a payload type unique to one section.
    Rejected (port 0) and non-receiving sections never get packets.
  - RTCP compound packets are split; SR/SDES/BYE go to the receiver of the
    remote SSRC, feedback (RR/SR report blocks, NACK, PLI, FIR, REMB, TWCC)
    to the sender owning the media SSRC via the new `RTCRtpSender.onRtcp`
    (sender SSRCs are learnt from `RTCRtpSender.send`). Receivers still get
    their own transceiver's feedback, and unroutable RTCP goes to every
    receiver, as before.
  - `RTCPeerConnection.onUnhandledRtp` for RTP that can't be attributed;
    when unset, such packets go to every receiving transceiver.
  - `RTCConfiguration.rtpDemux: RTCRtpDemuxPolicy.broadcast` restores the
    old deliver-everything-everywhere behaviour.
  - Fixes duplicate delivery when one m-section is rejected (e.g. a WHIP
    offer with audio + video answered with VP8 only).
- SDP codecs (W3 in dart-galene's `docs/dart-webrtc-changes.md`):
  - New `OpusCodec`, `G722Codec`, `Av1Codec`; `RtxCodec` is now exported from
    `webrtc.dart`.
  - `SdpCodec.withPayloadType` — answers reuse the offer's payload type for
    every codec, including third-party `SdpCodec` subclasses (previously
    those kept their own payload type and advertised the wrong one).
  - `SdpCodec.matchesFmtp` — fmtp-aware matching for H.264
    (packetization-mode + profile), VP9 (`profile-id`) and AV1 (`profile`).
  - Answers also require the rtpmap channel count to match.
  - New top-level `parseFmtp` helper.

## 1.0.1

- Add `.pubignore` to exclude large binary samples, test vectors, certs, and example apps from the published package.
- Remove unused `package:typed_data` import in DTLS `server_name` extension.
- Declare `false_secrets` for self-contained DTLS test fixtures.
- Add `issue_tracker` link.

## 1.0.0

- Initial version.
