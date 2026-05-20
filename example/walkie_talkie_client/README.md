# walkie_talkie_client

Flutter walkie-talkie front end for the ion-style SFU running with
`walkieAuth` enabled (see `../ion_style_sfu/bin/walkie_sfu.dart`).

Supports Android, iOS, web, Windows, macOS, and Linux.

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
   flutter run -d windows   # or chrome, android, ios, macos, linux
   ```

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
- The publisher PeerConnection always has an audio track attached but
  starts disabled; pressing PTT toggles `track.enabled`.
- Camera is acquired lazily on first toggle, which triggers a
  publisher renegotiation (a second `offer`/`answer` exchange).

## Limitations

The bundled server uses an **in-memory** user store — registered users
are lost when the SFU restarts. Use this for development only.
