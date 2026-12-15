# walkie_talkie_client

Flutter walkie-talkie front end for the ion-style SFU running with
`walkieAuth` enabled (see `../ion_style_sfu/bin/walkie_sfu.dart`).

The media path is pure Dart. There is no `flutter_webrtc` or libwebrtc:

```
mic    (dart_usermedia) → Opus (media_codecs) ─┐
camera (dart_usermedia) → VP8  (media_codecs) ─┴→ publisher PC ──► SFU
SFU ──► subscriber PC → Opus → speaker (dart_usermedia AudioPlayer)
                      → VP8  → decoder isolate → RawImage tiles
```

The peer connections come from `pure_dart_webrtc`. They act as the
active ICE/DTLS side through turn_server's `IceAgent`; see
[`../rtc_client`](../rtc_client/README.md).

Supports Windows, Linux, and Android, the platforms dart_usermedia
covers. On Android, camera and microphone permissions are requested
through a small `MethodChannel` in `MainActivity.kt`.

## Running

1. Start the walkie SFU:

   ```powershell
   cd ..\ion_style_sfu
   dart run bin/walkie_sfu.dart --ws-port 9090 --announce-ip <LAN-IP>
   ```

2. Run the client:

   ```powershell
   cd ..\walkie_talkie_client
   flutter pub get
   flutter run -d windows   # or linux, android
   ```

   Build dart-usermedia's native library first
   (`dart-usermedia/native/usermedia_ffi`). The Windows and Linux CMake
   files bundle it next to the executable.

3. Enter the server URL (`http://<LAN-IP>:9090`), register a username,
   then either pick an existing channel from the list or type any name
   to create a new one. Channels are dynamic — the first peer to tune in
   creates the channel.

4. Hold the big PUSH-TO-TALK button to transmit; release to listen.
   Tap the camera icon in the app bar to turn your video on/off — other
   peers see your video tile light up; turn it off again to go back to
   audio-only.

## Protocol

- `POST /auth/register` and `POST /auth/login` return `{uid, token}`.
- WebSocket `/ws/<channel>?token=<jwt>` carries offer/answer/trickle.
  Messages are handled in order. Candidates that arrive before their
  remote description are queued.
- The publisher PeerConnection always has an Opus track. The microphone
  starts muted, and holding PTT unmutes the encoder.
- Camera is acquired lazily on first toggle, which triggers a
  publisher renegotiation (a second `offer`/`answer` exchange).
- The subscriber PC only negotiates once another member publishes, so
  "connected" reflects the publisher PC.

## Tests

```powershell
flutter test        # unit tests; the SFU e2e test skips itself
```

End-to-end test against a live SFU, which needs a camera and a microphone:

```powershell
$env:WALKIE_SFU = 'http://<LAN-IP>:9090'
$env:USERMEDIA_FFI_PATH = '<path>\dart-usermedia\native\usermedia_ffi\build'
flutter test test\sfu_e2e_test.dart
```

The test joins two users. Alice talks with her camera on, and the test
checks that bob decodes her video and receives her audio.

## Limitations

The bundled server uses an **in-memory** user store — registered users
are lost when the SFU restarts. Use this for development only.
