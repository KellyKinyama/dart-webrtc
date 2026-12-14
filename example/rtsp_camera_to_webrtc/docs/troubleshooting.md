# Troubleshooting

Issues hit during bring-up, in the order they're most likely to appear.

## Bridge: `The remote computer refused the network connection ... port = <n>`

Nothing is listening on the RTSP port. Start
`dart run bin\webcam_rtsp_server.dart` first and wait for
`Webcam available at rtsp://...` — the server only binds once the encoder
has produced SPS/PPS (a few seconds). The single-camera bridge does not
retry; restart it once the server is up.

```powershell
Get-NetTCPConnection -LocalPort 8554 -State Listen   # should list one entry
```

## Webcam server: `Failed to start` / `no camera found`

- Another app holds the camera exclusively — close Teams/Camera app/etc.
- Windows privacy: *Settings → Privacy & security → Camera* → allow desktop
  apps.
- DLL not found: build it with
  `dart-usermedia\native\scripts\build_native.ps1`, or pass
  `--usermedia-lib <path-to-usermedia_ffi.dll>`.

## Port 8554 already in use

MediaMTX (or a previous server) is still running. Stop it with Ctrl+C, or
run the Dart server on another port (`--port 8555`) and point the bridge at
`rtsp://127.0.0.1:8555/webcam`.

## Video shows a crossed-out camera icon

The image comes from the HP camera driver, not the pipeline: the privacy
shutter is closed or the camera kill key is on. Slide the shutter open /
press the camera key (F8–F12 area) and click **Watch camera** again.

## Browser stuck at `ice: checking` / `disconnected`

The bridge advertises only the address given by `--ip` (default
`127.0.0.1`). Edge/Chrome normally don't gather loopback ICE candidates, so
they can't reach a loopback-only candidate. Use the LAN address of the
active adapter:

```powershell
Get-NetIPAddress -AddressFamily IPv4 | Where-Object AddressState -eq Preferred
dart run bin\rtsp_camera_to_webrtc.dart --ip 10.1.208.79 rtsp://127.0.0.1:8554/webcam
# open http://10.1.208.79:8080/
```

Binding to an address on a disconnected adapter fails with `errno = 10049`
(`The requested address is not valid in its context`).

## Browser connected, black video, many NACKs/PLIs

Out-of-order SRTP sends (fixed — see [changes.md](changes.md)). If it
reappears after edits, check that every path calling `RTCRtpSender.send`
for a given SSRC sends packets strictly in sequence order.

## `addIceCandidate requires a remote description`

Signalling race (fixed). Messages must be handled sequentially; don't make
the WebSocket `listen` callback `async` without chaining.

## multicam / nvr_lite: connected but tiles stay empty

Tiles are matched by `ontrack` `e.streams[0].id` == camera name. Set the
stream id with `addTransceiver(streams: [MediaStream(id: name)])`; don't
inject `a=ssrc`/`msid` lines into the SDP — the library emits its own and
the browser picks those (fixed, see [changes.md](changes.md)).

## Only 640x480 despite `--width 1280 --height 720`

- Make sure the rebuilt `usermedia_ffi.dll` (with the native-mode fix) is
  the one loaded.
- The size must be a native camera mode; otherwise capture falls back to
  the camera default. List modes with any camera tool, or try `640x480`.

## Bridge log noise

- `[rtsp] client exited` right after `PLAY OK` is harmless: the RTSP setup
  future completes and streaming continues on the socket.
- `decripted data: [...]`, `Fingerprint: ...` and `Exporting keying
  material ...` are debug prints from `pure_dart_webrtc`'s DTLS layer.
