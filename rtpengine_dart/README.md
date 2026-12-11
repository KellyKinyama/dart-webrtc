# rtpengine_dart

A media relay (RTP anchor) for SIP proxies and B2BUAs, in pure Dart,
controlled over REST with server-sent events. It is the engine that
dart_sip's `sip_media` client (`RtpengineClient`, `MediaAnchor`,
`SseEventStream`) and the `sip_proxy` anchoring examples talk to.

Each offer and answer is rewritten so the other side sends its media to
the anchor; the anchor relays each leg's packets to the other leg. Neither
side learns the other's address, and phones behind NAT are reached where
their packets come from (symmetric RTP, RFC 4961).

Toward a side that does ICE (its SDP has `a=ice-ufrag`), or when the
`iceLite` flag asks, the anchor is an ICE-lite agent (RFC 8445 §2.5): the
SDP that side gets carries `a=ice-lite`, credentials and host candidates
for its anchor ports; its Binding requests are checked (USERNAME,
MESSAGE-INTEGRITY, FINGERPRINT) and answered, never relayed; a valid
check (and each nomination) decides where its media goes, and media to
it stops 30 s after its last check (consent, RFC 7675). A side that
offered `rtcp-mux` gets it accepted, and RTCP is joined onto or split
from its RTP flow as the other side needs.

## Run it

```bash
dart run rtpengine_dart:media_proxy \
  --advertise 203.0.113.10 --bind 0.0.0.0 \
  --control 127.0.0.1:8086 --auth-token secret \
  --port-min 30000 --port-max 40000
```

`rtpengine_dart` is the same program (`--listen=HOST:PORT` and
`--media-bind` are accepted too). Other options: `--recording-dir`,
`--idle-timeout` (s, default 30), `--final-timeout` (s, default 600),
`--log-level`. The control API is plain HTTP: keep it on loopback or a
private network, and set a token.

From Dart:

```dart
final proxy = MediaProxy(
  advertiseAddress: InternetAddress('203.0.113.10'),
  portMin: 30000,
  portMax: 40000,
);
final server = MediaProxyServer(
  config: MediaProxyServerConfig(
    controlAddress: InternetAddress.loopbackIPv4,
    controlPort: 8086,
  ),
  proxy: proxy,
);
await server.start();
```

## Control API

Errors are `{"error": "..."}` with a 4xx/5xx status.

| Request | Body | Answer |
|---|---|---|
| `GET /ping` | | `pong` |
| `GET /stats` | | calls, legs, ports in use and free, packets relayed and dropped |
| `GET /events` | | server-sent events, `Last-Event-ID` resumes |
| `GET /calls` | | `{"calls": [ids], "callIds": [ids]}` |
| `POST /calls/{id}/offer` | `{fromTag, sdp, flags?}` | `{sdp}` for the other side |
| `POST /calls/{id}/answer` | `{fromTag, toTag, sdp, flags?}` | `{sdp}` for the offerer |
| `POST /anchor/offer`, `/anchor/answer` | the same with `callId` | also `rewrittenSdp` |
| `GET /calls/{id}`, `/calls/{id}/stats` | | per-leg packets, bytes, peer, drops |
| `DELETE /calls/{id}` | `{tag}` optional | `{deleted: [...]}`; deleting twice is harmless |
| `POST /calls/{id}/legs/{tag}/block\|unblock/media\|dtmf` | | `{ok}` |
| `POST /calls/{id}/recording/start\|stop` | | `{ok, path}`: a pcap Wireshark can play |
| `POST /calls/{id}/dtmf` | `{tag, event, durationMs?, volume?}` | `{ok}`: RFC 4733 to that leg |

Retransmitted offers and answers return the same SDP. A new SDP address
(a re-INVITE that moves media) re-targets the leg.

Events: `leg.timeout` (a leg that was sending went quiet for the idle
timeout), `call.deleted` (`reason`: `deleted`, `timeout`, `shutdown`),
`leg.peer_relearn` (media from a new source: taken once the old one has
been quiet for 3 s, else dropped with `rejected: true`).

## Not done yet

See [ROADMAP.md](ROADMAP.md) for the WebRTC stages (W1–W4).

The anchor relays bytes: RTP, SDES-SRTP and DTLS-SRTP between two peers
that speak the same thing work, since keys and fingerprints pass through.
What needs the engine to terminate media is refused with 501: protocol
conversion (`transportProtocol` other than the SDP's, e.g. RTP/AVP to
UDP/TLS/RTP/SAVPF for WebRTC browsers) and `rtcpMux: true` toward a side
that didn't offer it. Those come with DTLS-SRTP termination (W2, W3).
