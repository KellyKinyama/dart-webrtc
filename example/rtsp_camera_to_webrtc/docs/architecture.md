# Architecture

## Pipeline

```
┌──────────────────────── webcam_rtsp_server.dart ────────────────────────┐
│                                                                          │
│  capture isolate (blocking FFI)            main isolate (networking)     │
│  ───────────────────────────────           ───────────────────────────── │
│  dart_usermedia camera (Media Foundation)                                │
│        │ RGB32 frames                                                    │
│        ▼                                                                 │
│  dart_usermedia H264Encoder (MF H.264 MFT,                               │
│        │ Baseline, Annex-B)                                              │
│        │ TransferableTypedData + pts ───────► split Annex-B into NALUs   │
│        │                                     │ cache SPS/PPS, mark IDR   │
│        │                                     ▼                           │
│        │                              NativeCameraH264Source (dart_rtsp) │
│        │                                     ▼                           │
│        │                              RtspServer (dart_rtsp) :8554       │
└──────────────────────────────────────────────┬───────────────────────────┘
                                               │ RTSP/1.0, RTP over TCP
                                               │ (interleaved) or UDP
┌──────────────── rtsp_camera_to_webrtc.dart ──▼───────────────────────────┐
│  _RtspClient ─► H.264 depacketizer ─► _AuHub (caches SPS/PPS + last IDR) │
│                                         │ one subscription per viewer    │
│                                         ▼                                │
│  per viewer: packetizeH264AccessUnit ─► RTCRtpSender (SRTP) :50000+      │
│  HTTP + WebSocket signalling :8080                                       │
└──────────────────────────────────────────────┬───────────────────────────┘
                                               │ WebRTC (ICE/DTLS/SRTP)
                                               ▼
                                            browser
```

H.264 is encoded once by the webcam server and forwarded without transcoding
through RTSP and WebRTC.

## Components

| Component | Package | Role |
|---|---|---|
| [bin/webcam_rtsp_server.dart](../bin/webcam_rtsp_server.dart) | this example | Glue: capture isolate, Annex-B splitting, RTSP server startup |
| Camera driver (`registerCameras`, `getUserMedia`) | `dart_usermedia` | Media Foundation capture, RGB32 output |
| `H264Encoder` | `dart_usermedia` | Windows H.264 encoder MFT, Baseline profile, BGRA/RGB32 in |
| `NativeCameraH264Source` | `dart_rtsp` (`lib/server/`) | `H264Source` fed by `push()`; caches latest keyframe |
| `RtspServer` | `dart_rtsp` (`lib/server/`) | RTSP/1.0: OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER; RFC 6184 single-NAL + FU-A |
| [bin/rtsp_camera_to_webrtc.dart](../bin/rtsp_camera_to_webrtc.dart) | this example | RTSP client → WebRTC fan-out, browser page |
| WebRTC stack | `pure_dart_webrtc` | ICE, DTLS, SRTP, RTP |

Native code involved: only `usermedia_ffi.dll` (from
`dart-usermedia/native/usermedia_ffi/build`), which links Windows system
libraries (Media Foundation, D3D11/DXGI, CRT). No FFmpeg, no MediaMTX.

## Design notes

### Capture runs in its own isolate

`VideoReader.read()` and `H264Encoder.encode()` are synchronous FFI calls
that block until a frame is available. Running them on the main isolate
would starve the RTSP server's event loop, so `_captureMain` runs in a
spawned isolate and sends each encoded chunk as
`(TransferableTypedData, ptsMicroseconds)` to the main isolate (zero-copy
hand-off).

### Annex-B → access units

Each `encode()` output is treated as one access unit:

- split on 3/4-byte start codes,
- NAL type 7/8 → stored as SPS/PPS (first pair unblocks `RtspServer.start()`
  so DESCRIBE can carry `sprop-parameter-sets`),
- NAL type 5 → keyframe,
- NAL type 9 (AUD) dropped,
- IDRs without inline SPS/PPS get the last ones prepended so the cached
  keyframe sent to late joiners is self-contained.

### Locating `usermedia_ffi.dll`

`dart_usermedia`'s loader only looks under the *current* package root
(this example), where the DLL does not exist. The server therefore resolves
`package:dart_usermedia/` with `Isolate.resolvePackageUri`, finds
`native/usermedia_ffi/build/usermedia_ffi.dll`, and loads it by full path in
the capture isolate before `dart_usermedia` asks for it by bare name (Windows
returns the already-loaded module). Overrides: `--usermedia-lib <path>` or
the `USERMEDIA_FFI_PATH` environment variable.

### Timing

- RTSP timestamps: derived from capture-isolate `Stopwatch` micros → 90 kHz.
- Encoder GOP: the MF encoder emits an IDR every ~2 s (measured).
- Bridge → browser: synthetic 30 fps timestamps (3000 ticks per AU).

## Ports

| Port | Proto | Owner |
|---|---|---|
| 8554 | TCP | RTSP (`webcam_rtsp_server --port`) |
| 50000+ (even/odd pairs) | UDP | RTSP server RTP/RTCP, only for UDP clients |
| 8080 | TCP | Bridge HTTP + WebSocket signalling (`--http-port`) |
| 50000 + n | UDP | Bridge WebRTC, one port per viewer (`--rtp-port`) |

The RTSP server only allocates UDP ports for clients requesting UDP
transport; the bridge uses TCP-interleaved, so the two `50000` ranges don't
collide in the default setup.

## Command-line options

`webcam_rtsp_server.dart`:

| Option | Default | Meaning |
|---|---|---|
| `--address` | `0.0.0.0` | RTSP bind address |
| `--port` | `8554` | RTSP port |
| `--width` / `--height` | `1280` / `720` | Requested capture size (must be a native camera mode) |
| `--fps` | `30` | Encoder frame rate |
| `--bitrate` | `2000000` | Encoder bitrate (bit/s) |
| `--usermedia-lib` | auto | Explicit path to `usermedia_ffi.dll` |

Any RTSP path is accepted; `rtsp://<host>:8554/webcam` is the convention.

## Platform support

Windows only for the webcam server: `dart_usermedia`'s H.264 encoder is the
Media Foundation MFT. Linux has V4L2 capture but no encoder; an alternative
would be the openh264 encoder in `media-codecs` (needs RGB → I420
conversion).
