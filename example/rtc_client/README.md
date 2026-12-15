# pure_dart_webrtc_rtc_client

The shared client stack for the pure-Dart example apps
([`walkie_talkie_client`](../walkie_talkie_client/README.md),
[`security_camera_client`](../security_camera_client/README.md)). It
contains no Flutter, flutter_webrtc or libwebrtc.

| File | Purpose |
|------|---------|
| `lib/src/turn_ice_agent.dart` | `TurnIceAgent`, an `RTCIceAgent` backed by dart-turn-server's full `IceAgent` (controlling, STUN/TURN). It makes `pure_dart_webrtc` the **active** ICE + DTLS-client side. |
| `lib/src/capture.dart` | `CameraCapture` (dart_usermedia → I420 → pure-Dart VP8, in an isolate, with RGBA previews) and `MicrophoneCapture` (48 kHz PCM → Opus 20 ms, `muted` for push-to-talk). |
| `lib/src/rtp_media.dart` | `RtpSendStream` (VP8/Opus packetisation; sends are serialized so the SRTP ROC stays valid), `Vp8FrameAssembler`, `OpusPlayback` (Opus → dart_usermedia `AudioPlayer`). |
| `lib/src/video_decoder.dart` | `Vp8DecodeWorker`, a decoder isolate that emits RGBA frames. |

## Usage

```dart
final pc = RTCPeerConnection(RTCConfiguration(
  defaultAudioCodecs: [OpusCodec()],
  defaultVideoCodecs: [Vp8Codec()],
));
await pc.bindWithIceAgent(TurnIceAgent(
  iceServers: [IceServer(urls: ['stun:stun.l.google.com:19302'])],
));
// addTransceiver / createOffer / setRemoteDescription as usual;
// trickled candidates go through pc.addIceCandidate.
```

`bindWithIceAgent` (in `pure_dart_webrtc`) routes STUN to the agent. After
the remote description is set it runs connectivity checks. Once a pair
is selected it starts the DTLS client, unless the remote SDP says
`a=setup:active`. The adapter lives here rather than in the library
because turn_server already depends on pure_dart_webrtc.

## Tests

```powershell
dart test test\active_ice_test.dart     # loopback: agent PC ↔ passive PC, agent ↔ agent
$env:USERMEDIA_FFI_PATH = '<path>\dart-usermedia\native\usermedia_ffi\build'
dart test test\media_e2e_test.dart      # needs camera + microphone
```
