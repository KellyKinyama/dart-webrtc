# rtsp_camera_to_webrtc — documentation

Engineering notes for the webcam → RTSP → WebRTC work done on this example.

| Document | Contents |
|---|---|
| [architecture.md](architecture.md) | End-to-end pipeline, components, isolates, ports, data flow |
| [changes.md](changes.md) | Every change made (this example, `dart-rtsp`, `dart-usermedia`) with root causes |
| [troubleshooting.md](troubleshooting.md) | Symptoms seen during bring-up and how to fix them |

## Summary

The local laptop webcam is now served as an H.264 RTSP camera **from Dart**
and bridged to the browser over WebRTC — no MediaMTX, FFmpeg or ffprobe in
the pipeline.

```
webcam ─► webcam_rtsp_server.dart ─RTSP─► rtsp_camera_to_webrtc.dart ─WebRTC─► browser
          (dart_usermedia + dart_rtsp)     (pure_dart_webrtc)
```

Verified: 1280x720, ~30 fps, Constrained Baseline H.264, IDR every ~2 s,
playing in the browser.

## Quick start

```powershell
cd C:\projects\zteams\dart-webrtc\example\rtsp_camera_to_webrtc
dart run bin\webcam_rtsp_server.dart                                   # terminal 1 — wait for "Webcam available at ..."
dart run bin\rtsp_camera_to_webrtc.dart rtsp://127.0.0.1:8554/webcam   # terminal 2
```

Open `http://127.0.0.1:8080/` and click **Watch camera**. If the browser
stalls at `ice: checking`, see
[troubleshooting.md](troubleshooting.md#browser-stuck-at-ice-checking--disconnected).

## History

1. **MediaMTX + FFmpeg** were used first to turn the webcam into an RTSP
   source ([../mediamtx.yml](../mediamtx.yml), kept as an alternative).
2. Bringing the bridge up exposed three bugs in the bridge itself (ICE
   candidate race, out-of-order SRTP sends, duplicate sessions) — fixed.
3. MediaMTX + FFmpeg were replaced by a Dart RTSP server built from
   `dart_usermedia` (capture + encode) and `dart_rtsp` (RTSP server).
4. A capture-resolution bug in `dart_usermedia` (always 640x480) was fixed
   so the webcam delivers 1280x720.
