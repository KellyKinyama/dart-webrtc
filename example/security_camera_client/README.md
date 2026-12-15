# security_camera_client

A Flutter app that captures the device's **camera + microphone** and
publishes the stream into a [WHIP](https://datatracker.ietf.org/doc/rfc9725/)
ingest server (such as the bundled [`whip_recorder`](../whip_recorder/))
for cloud / on-prem video recording. Intended use case: hand a phone,
tablet, or laptop to the **security department** as a no-fuss
networked camera.

```
phone/tablet/laptop ─[WHIP POST]──► whip_recorder ─► .ivf on disk
        (camera+mic)
```

## Platforms

The media stack is pure Dart: capture comes from `dart_usermedia`, VP8
and Opus from `media_codecs`, and WebRTC from `pure_dart_webrtc` acting as
the active ICE/DTLS side (see [`../rtc_client`](../rtc_client/README.md)).
There is no `flutter_webrtc` or `permission_handler`.

| Platform | Status                                                   |
|----------|----------------------------------------------------------|
| Windows  | Media Foundation + WASAPI via dart_usermedia             |
| Linux    | V4L2 + ALSA via dart_usermedia                           |
| Android  | Camera2 + AAudio; permissions through a `MethodChannel`  |

Build `dart-usermedia/native/usermedia_ffi` first. The Windows and Linux
CMake files bundle the library next to the executable.

## Run

```powershell
cd dart-webrtc\example\security_camera_client
flutter pub get
flutter run -d windows       # or linux, android
```

On first launch the app shows a **Settings** screen — fill in:

- **WHIP server**: e.g. `http://192.168.0.10:8080` (the address where
  `whip_recorder` is listening). HTTPS is supported.
- **Bearer token**: matches `--token` on the recorder; leave empty in
  dev.
- **Camera label**: becomes the filename prefix on the server, e.g.
  `lobby` → `lobby_20260520T100322Z.ivf`.
- **Width / Height / FPS**: capture resolution. 640×480@24 is a sensible
  default and works on every backend.

Tap **Save & continue** to reach the broadcast screen, then **START
BROADCAST**. The badge in the top-left turns red when the publisher is
live. **STOP BROADCAST** issues a WHIP `DELETE` so the server closes
the recording cleanly.

## Architecture

- `lib/src/app_settings.dart` — typed settings backed by
  `SharedPreferences`.
- `lib/src/whip_publisher.dart`: the WHIP state machine. Camera (VP8)
  and microphone (Opus) capture → `RTCPeerConnection` (sendonly, bound
  through `TurnIceAgent`) → `POST /whip` → apply answer → live.
  `stop()` sends `DELETE <Location>`.
- `lib/screens/settings_screen.dart` — form with URL / token / camera /
  resolution validation.
- `lib/screens/broadcast_screen.dart` — live local preview, big
  START/STOP button, scrolling log, settings shortcut (disabled while
  broadcasting).

## Tests

```powershell
flutter test
```

The included unit tests exercise the settings store and WHIP URL
construction without requiring a camera, microphone, or network.

## Caveats

- Audio is included in the offer but the bundled `whip_recorder`
  records **video only** — the audio m-section is negotiated and
  discarded server-side.
- The app reconnects only when the user re-taps START. There is no
  automatic retry loop or backoff yet.
- The bearer token is stored in `SharedPreferences` (not encrypted).
  For real security deployments, swap in `flutter_secure_storage` or a
  short-lived JWT.
- On Android, the screen-off behavior depends on OEM battery-saver
  policy. To keep recording reliably with the screen off, add a
  foreground service via `flutter_foreground_task`.
