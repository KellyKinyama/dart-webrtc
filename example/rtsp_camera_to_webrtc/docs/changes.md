# Changes

All changes made while bringing up webcam → WebRTC, grouped by repository.
None are committed yet.

## dart-webrtc — this example

### New: `bin/webcam_rtsp_server.dart`

Pure-Dart replacement for `mediamtx mediamtx.yml` + FFmpeg. See
[architecture.md](architecture.md).

### New: `mediamtx.yml`

MediaMTX config that runs FFmpeg on demand (`dshow` → libx264 Baseline →
RTSP). Used first; kept as an alternative. Not used by the Dart pipeline.

### `pubspec.yaml`

Added path dependencies `dart_rtsp: ../../../dart-rtsp` and
`dart_usermedia: ../../../dart-usermedia` (sibling checkouts).

### Fix: browser received packets but decoded no frames

**Files:** `bin/rtsp_camera_to_webrtc.dart`, `bin/multicam_pure_to_webrtc.dart`

**Symptom:** ICE/DTLS connected and `<video>` stayed black. Browser stats:
~6100 packets reached the transport but only 29 counted as inbound RTP,
followed by NACKs/PLIs.

**Root cause:** the per-viewer `hub.subscribe().listen((au) async {...})`
handler awaited `tx.sender.send()` for each packet. Dart doesn't wait for an
async listener, so the cached-keyframe replay and live AUs were sent
concurrently and packets reached SRTP out of order. `SRTPContext` treats any
sequence number lower than the previous one as a 16-bit wrap and increments
the rollover counter (ROC); after one false wrap, every later packet is
encrypted with the wrong ROC and fails authentication in the browser.

**Fix:** per-viewer `sendChain` future — each AU's packets are sent only
after the previous AU's finish. Send errors are caught inside the chain so
one failure doesn't stall later AUs.

> The underlying fragility is in
> `dart-webrtc/lib/src/srtp/srtp_context.dart` (`seq < last` ⇒ `roc++`).
> It was left unchanged; any caller sending out of order will hit it.

### Fix: `addIceCandidate requires a remote description`

**Files:** both binaries.

**Root cause:** the WebSocket `listen` callback was `async`, so messages ran
concurrently; a browser ICE candidate could be processed while
`setRemoteDescription(answer)` was still in flight.

**Fix:** messages are processed strictly in order via a `pending` future
chain.

### Fix: repeated "Watch camera" clicks left stale sessions

**Files:** both binaries (embedded HTML/JS).

Each click created a new `RTCPeerConnection` + WebSocket without closing the
previous one; several sessions fought over one `<video>` element. The page
now keeps a `session` and closes it before starting a new one.

### Fix: multicam tiles never attached (stream-id mismatch)

**File:** `bin/multicam_pure_to_webrtc.dart` (same fix in `nvr_lite`).

**Symptom:** WebRTC connected and frames were decoded, but every tile's
`<video>` had no `srcObject`.

**Root cause:** the page maps `ontrack` → tile via `e.streams[0].id`. The
server injected extra `a=ssrc … msid:<camName> …` lines with its own random
SSRC, but `pure_dart_webrtc` already emits `a=msid:<random-uuid> …` plus its
sender's own `a=ssrc` lines, and `RTCRtpSender.send` stamps the sender's SSRC
on every packet. The browser therefore saw a random stream id (no tile
match) and an extra SSRC that never carried media.

**Fix:** `addTransceiver(..., streams: [MediaStream(id: camName)])` so the
library emits `a=msid:<camName> …`; send with `tx.sender.ssrc`; removed the
`_addPerCameraSsrcs` SDP rewrite.

### Docs

`README.md` — binaries table and "No IP camera? Use your webcam" section;
this `docs/` folder.

## dart-webrtc — `example/nvr_lite`

`bin/nvr_lite.dart` had the same three live-view bugs as the bridge, plus
the multicam stream-id mismatch:

- out-of-order SRTP sends → per-viewer `sendChain`,
- concurrent signalling → `pending` message chain,
- stale sessions on repeated **Connect live** → page closes the previous
  session,
- tiles never attached → `streams: [MediaStream(id: cam.name)]`,
  `tx.sender.ssrc`, `_addPerCameraSsrcs` removed.

`pubspec.lock` re-resolved (it depends on this example, which gained
`dart_rtsp` / `dart_usermedia`). `README.md` gained a "Local webcam as a
camera" section.

Verified with `--cam Webcam=rtsp://127.0.0.1:8554/webcam --segment 5`:
segments rotate every ~5 s on keyframes and start with SPS
(`00 00 00 01 67 42`), `/api/recordings` lists them, and the live tile plays
1280x720 @ ~30 fps after four rapid **Connect live** clicks.

## dart-rtsp (`C:\projects\zteams\dart-rtsp`, cloned from GitHub)

### `pubspec.yaml`: `fvp` moved to `dev_dependencies`

`fvp` is a Flutter plugin used only by `lib/fvp_test.dart`. As a regular
dependency it made `dart pub get` fail for pure-Dart consumers. Dev
dependencies of a dependency aren't resolved, so consumers no longer need
Flutter while the repo's own test file still works.

### Fix: server crashed when a client disconnected abruptly

**File:** `lib/server/rtsp_server.dart`

**Symptom:** `Unhandled exception: SocketException: Write failed ... errno =
10054` and the whole server exited after a client was killed.

**Root cause:** write failures on a `Socket` are reported on `socket.done`;
nothing handled that future, so the error was unhandled. `_send` also wrote
after the session was closed.

**Fix:** `socket.done.catchError(...)` closes the session; `_closed` flag
makes `_close` idempotent and `_send` a no-op after close; `socket.add` in
`_send` is guarded.

## dart-usermedia

### Fix: camera always captured 640x480

**File:** `native/usermedia_ffi/src/camera.cc` (DLL rebuilt with
`native/scripts/build_native.ps1`).

**Root cause:** `um_camera_open` asked the source reader for RGB32 at the
requested size. `MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING` converts pixel
formats but does not rescale, so when the camera's current native mode was
640x480 the request failed and the code silently fell back to "RGB32, any
size". The driver advertised 1280x720 but could never deliver it.

**Fix:** before setting RGB32, enumerate `GetNativeMediaType`, pick the mode
matching the requested size with the highest frame rate, and make it the
current native type. RGB32 conversion then succeeds at that size.

**Verified:** server logs `capturing 1280x720 RGB32`, browser shows
1280x720 @ 30 fps, `dart test -t camera` passes.

## Verification summary

| Check | Result |
|---|---|
| `dart analyze bin` (example) | No issues |
| `dart analyze lib/server` (dart-rtsp) | No issues |
| `dart test -t camera` (dart-usermedia) | Pass |
| ffprobe on Dart RTSP stream | H.264 Constrained Baseline, ~30 fps, IDR every ~2 s |
| Browser via bridge | 1280x720, 30 fps decoded |
| Four rapid "Watch camera" clicks | Last session plays; no signalling errors |
| Client killed mid-stream | RTSP server keeps running |
| multicam, 2 tiles (same webcam) | Both tiles attached, 1280x720 |
| nvr_lite recording + live view | Segments valid; tile plays at ~30 fps |
