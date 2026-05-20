# whip_recorder

Pure-Dart **WHIP ingest** server that records every incoming VP8 stream
to disk as an `.ivf` file. Built for unattended security-camera capture:
each camera (or the bundled `security_camera_client` Flutter app) does
nothing more than a standard WHIP `POST`, and the recorder writes a
new file per session.

```
camera ─POST /whip?name=lobby─► whip_recorder ─► recordings/lobby_20260520T100322Z.ivf
                                       │
                                       └─ GET /recordings  (auth)
                                       └─ GET /recordings/<file>  (auth, download)
```

The IVF files can be played directly with `ffplay` / VLC / mpv or
remuxed to MP4 with `ffmpeg -i file.ivf -c copy file.mp4`.

## Endpoints

| Method   | Path                  | Purpose                                           |
|----------|-----------------------|---------------------------------------------------|
| `POST`   | `/whip?name=<id>`     | WHIP ingest. `name` becomes the recording prefix. |
| `DELETE` | `/resource/<id>`      | Stop a recording session cleanly.                 |
| `GET`    | `/recordings`         | JSON list of recordings on disk.                  |
| `GET`    | `/recordings/<file>`  | Download a single recording.                      |
| `GET`    | `/healthz`            | Liveness probe.                                   |
| `GET`    | `/`                   | Minimal HTML status page.                         |

If `--token` is non-empty, every request (including `/recordings`)
requires `Authorization: Bearer <token>`. The empty default is for
local development only.

## Run

```powershell
cd C:\www\dart\dart-webrtc\example\whip_recorder
dart pub get
dart run bin\whip_recorder.dart `
  --ip 192.168.56.1 `
  --token supersecret `
  --out C:\security\recordings
```

Push from the bundled `whip_publisher` (test signal):

```powershell
cd ..\whip_publisher
dart run bin\whip_publisher.dart `
  --url http://192.168.56.1:8080/whip?name=lobby `
  --file ..\..\example.ivf
```

…or use the Flutter app in
[`example/security_camera_client/`](../security_camera_client/) to push
live camera video from a phone, tablet, or laptop.

List recordings:

```powershell
curl -H "Authorization: Bearer supersecret" http://192.168.56.1:8080/recordings
```

Download one:

```powershell
curl -H "Authorization: Bearer supersecret" `
     http://192.168.56.1:8080/recordings/lobby_20260520T100322Z.ivf `
     -o lobby.ivf
ffplay lobby.ivf
```

## Flags

| Flag              | Default      | Meaning                                          |
|-------------------|--------------|--------------------------------------------------|
| `--ip`            | `127.0.0.1`  | HTTP bind + WebRTC ICE candidate address.        |
| `--http-port`     | `8080`       | HTTP port.                                       |
| `--rtp-port`      | `50300`      | First UDP port; each PC takes the next one.     |
| `--out`           | `recordings` | Directory to write IVF files into.               |
| `--token`         | *(empty)*    | Static bearer token; empty disables auth.        |
| `--max-publishers`| `16`         | Hard cap on concurrent recordings.               |

## File naming

`<sanitized-camera>_<UTC-ISO-stamp>.ivf`, e.g.
`lobby_20260520T100322Z.ivf`. Unsafe characters in `name` are replaced
with `_`; the result is clamped to 64 characters. Names sort
lexicographically by start time.

## Limitations

- **VP8 only** (matches `whip_server`). VP9/H.264 ingest is a small
  change — the same `Receiver.onRtp` stream works; you'd just swap the
  reassembler for the corresponding payload format and adjust the IVF
  fourcc.
- **No audio.** Recordings are video only.
- **No retransmission / NACK / PLI** — if the publisher drops a packet,
  the IVF file gets a glitched frame. Recommended for LAN / wired
  cameras; over the public Internet add a TURN server upstream.
- **No trickle ICE.** Both sides gather fully (3 s timeout) before the
  answer is returned.
- **Single-tenant auth.** A static bearer token is the only authn; this
  is good enough for "all cameras share one site key" deployments.

## See also

- [whip_server](../whip_server/) — sibling example that does WHEP
  playback fan-out instead of recording.
- [security_camera_client](../security_camera_client/) — Flutter app
  that publishes a phone/laptop camera into this recorder.
