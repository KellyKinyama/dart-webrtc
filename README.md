
# dart_webrtc

**dart_webrtc** (**We**b**r**TC **I**mplementation **f**or **T**he Dart language)

A pure Dart implementation of WebRTC — ICE, STUN, TURN, DTLS, TLS, SRTP, RTP, RTCP, SDP — with **no native dependencies**. Includes a full ion-style SFU (`example/ion_style_sfu/`) with sharding, clustering, simulcast, TWCC/REMB, NACK/RTX, audio observer, and Prometheus stats.

> Inspired by [webrtc-nuts-and-bolts](https://github.com/adalkiran/webrtc-nuts-and-bolts)

---

## ✨ Highlights

- **Pure Dart** end-to-end stack — no libwebrtc / libsrtp / libnice. Easy to embed and audit.
- **Ion-style SFU** with isolate-based sharding, cluster coordinator, UDP relay transport, leaky-bucket pacer, BWE, jitter buffer, simulcast layer rewriter, and audio-level observer.
- **516 unit tests** in the SFU package, **93–100 % line coverage** across major files.
- **VP8 / VP9 / Opus / PCMA / PCMU**, RTX (RFC 4588), NACK, PLI, FIR, REMB, TWCC, audio level (RFC 6464), playout-delay codec.
- Built-in **load-test harness** and synthetic loss simulator.
- Prometheus metrics + JSON `/stats` endpoint.

---

## 📦 Installation

clone the repo


Then run:

```bash
dart pub get
```

Requires Dart 3.x or later.

---

## 📚 Documentation (WIP)

- [API Reference](https://pub.dev/documentation/webrtc_dart/latest/)
- Example usage in the `/bin` directory

---

## 💡 Examples

GitHub: [examples](https://github.com/KellyKinyama/dart-webrtc/tree/master/example)

### Ion-style SFU server

```bash
dart run example/ion_style_sfu/bin/sfu_server.dart \
  --ip 0.0.0.0 \
  --ws-port 9091 \
  --rtp-base 51000 \
  --announce-ip <your-public-ip> \
  --ice-server stun:stun.l.google.com:19302
```

Browser demo client:

```bash
cd example/ion_style_sfu/web
python -m http.server 8000 --bind 0.0.0.0
# open http://localhost:8000/meet.html
```

Run the SFU test suite:

```bash
cd example/ion_style_sfu
dart test
```

### Walkie-talkie SFU + Flutter PTT client

Push-to-talk multi-channel walkie-talkie built on top of
`example/ion_style_sfu/`. Server adds in-memory user accounts
(PBKDF2 + JWT), `/auth/register`, `/auth/login`, `/channels`, and a
JWT-gated `/ws` upgrade. Flutter client (Android / iOS / macOS /
Windows / Linux / Web) ships an auth screen, channel list, PTT screen
with optional per-peer camera toggle (publisher renegotiation).

```bash
# server
dart run example/ion_style_sfu/bin/walkie_sfu.dart \
  --ip 0.0.0.0 --ws-port 7080 --announce-ip <public-ip>

# client
cd example/walkie_talkie_client
flutter run
```

See [example/walkie_talkie_client/README.md](example/walkie_talkie_client/README.md).

### WHIP recorder + security-camera Flutter client

Cloud / on-prem video-recording pipeline: a pure-Dart WHIP ingest
server that depacketizes VP8 RTP and writes each publisher session to
its own `.ivf` file on disk, paired with a Flutter app that captures
the device camera + microphone and publishes via WHIP. Intended for
unattended security-camera deployments — drop a phone or tablet
running the client at every site, point it at the recorder, done.

```bash
# server (writes IVF files to ./recordings)
dart run example/whip_recorder/bin/whip_recorder.dart \
  --ip 0.0.0.0 --token <secret> --out ./recordings

# list / download recordings
curl -H "Authorization: Bearer <secret>" http://<host>:8080/recordings

# client
cd example/security_camera_client
flutter run
```

See [example/whip_recorder/README.md](example/whip_recorder/README.md)
and
[example/security_camera_client/README.md](example/security_camera_client/README.md).



### DTLS server

```bash
dart bin/srtp_webrtc.dart
dart bin/dart_webrtc.dart
dart lib/src/dtls/examples/server/psk_ccm8.dart
dart lib/src/dtls/examples/server/psk_ccm.dart
```


### SRTP/DTLS server

```bash
dart bin/srtp_webrtc.dart
```


### DTLS client

```bash
dart lib/src/dtls/client/dtls_client.dart
```



### STUN Server

```bash
dart lib/src/stun3/stun_server7.dart
```



### STUN client

```bash
dart lib/src/stun3/stun_client.dart
```



---

### STUN/DTLS/SRTP/RTCP multiplexing 

This example recieves stun, dtls, rtp packets. It decrypts, encrypts and sends the packets back to the sender.
copy the sdp offer from this file:

lib\src\sdp8\sdp_test.dart

Adjust the the fingerprint and ice candidate

```bash
cd WebRTC-Simple-SDP-Handshake-Demo
php -S localhost:3000
```
Navigate to the link in your browser=> localhost:3000
Paste the sdp in the sdp offer box

Run this command
```bash
dart bin\srtp_webrtc.dart
```

In your browser, click create answer



---



## 🎯 Roadmap

### ✅ Shipped

#### Signaling & NAT traversal
- [x] STUN (client + server)
- [x] SIP
- [ ] TURN (UDP)

#### ICE
- [x] Vanilla ICE
- [x] Trickle ICE
- [x] ICE-Lite (client + server)
- [ ] ICE Restart

#### Security
- [x] DTLS 1.2 + DTLS-SRTP
  - [x] Curve25519, P-256
  - [x] PSK (CCM, CCM-8)
- [ ] TLS 1.2

#### RTP / RTCP
- [x] RFC 3550 RTP base + header extensions (audio level, playout delay, abs-send-time, TWCC)
- [x] Payload formats (`package:pure_dart_webrtc/rtp_codecs.dart`): VP8, VP9, AV1, H.264, H.265 (RFC 7798), Opus, AAC (RFC 3640 AAC-hbr), PCMA/PCMU and G.722 (RFC 3551)
- [x] RTX (RFC 4588), RED (RFC 2198), DTMF telephone-event (RFC 4733)
- [x] RTCP: SR/RR, NACK, PLI, FIR, REMB, TWCC
- [ ] SVC

#### SDP / PeerConnection
- [x] SDP parsing + generation, m-line reuse
- [x] PeerConnection API
- [x] Simulcast (RID + SIM SSRC group, recv + forward)
- [x] Bandwidth estimation (sender-side TWCC + REMB)

#### SFU (`example/ion_style_sfu/`)
- [x] Session / Peer / Publisher / Subscriber / Router / Receiver / DownTrack
- [x] Isolate-based session sharding (`SessionShard`, `ShardedSfu`)
- [x] Cluster coordinator + UDP relay transport (cascade between SFUs)
- [x] Audio observer (RFC 6464) + audio-level forwarding policy
- [x] Leaky-bucket pacer, byte budget, NACK buffer, RTCP rewrite
- [x] Synthetic loss simulator + load-test harness
- [x] Prometheus stats + JSON snapshot, `/streams` aggregator (Phase B11)
- [x] WebSocket signalling server (`runIonStyleSfuServer`)
- [x] Multi-room cluster snapshot rehydration

#### Compatibility
- [x] Chrome / Edge / Firefox
- [x] webrtc-rs interop
- [ ] Pion / aiortc / sipsorcery interop suite

---

### 🔜 Roadmap

- [ ] VP9 SVC layer selector
- [ ] H264 forwarding
- [ ] Insertable streams / SFrame (E2EE)
- [x] Recording (VP8 → IVF, via `example/whip_recorder/`)
- [ ] Recording (Opus, VP9 → IVF, MP4 remux)
- [ ] Published throughput benchmarks + Helm chart
- [ ] DataChannel (SCTP)
- [ ] TURN (UDP + TCP)
- [ ] `getStats()` browser-compatible API
- [ ] ICE Restart

---

## 🔗 References

- [aiortc (Python)](https://github.com/aiortc/aiortc)
- [pion/webrtc (Go)](https://github.com/pion/webrtc)
- [sipsorcery (C#)](https://github.com/sipsorcery/sipsorcery)
- [webrtc-rs (Rust)](https://github.com/webrtc-rs/webrtc)
