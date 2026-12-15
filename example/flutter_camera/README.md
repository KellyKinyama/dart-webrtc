# VPX Camera Demo (Flutter)

Flutter app that:

1. Captures the camera with **[dart_usermedia](../../../dart-usermedia)**
   (`getUserMedia`: Media Foundation on Windows, V4L2 on Linux, Camera2 NDK
   on Android),
2. Converts each frame to **I420** ([video_frame_to_i420.dart](lib/video_frame_to_i420.dart)),
3. Encodes it with **VP8 or VP9**,
4. Decodes the resulting bitstream back to I420,
5. Renders the decoded frame next to the live preview so you can visually confirm the round-trip.

Tap the codec chip in the app bar to cycle through three implementations:

| Chip | Implementation | Native library |
| --- | --- | --- |
| **VP8 · Dart** (default) | [media_codecs](../../../media-codecs) `Vp8EncoderDart` / `Vp8DecoderDart` — pure Dart ([dart_vp8_pipeline.dart](lib/dart_vp8_pipeline.dart)) | none |
| **VP8 · libvpx** | `pure_dart_webrtc` libvpx FFI wrapper ([vpx_pipeline.dart](lib/vpx_pipeline.dart)) | libvpx |
| **VP9 · libvpx** | same, VP9 | libvpx with VP9 |

The pure-Dart VP8 path uses the encoder's fastest preset (`speed: 2`) and
keeps up with a 640x480 @ 30 fps camera even in a debug (JIT) build. It
crops frames to multiples of 16 (the encoder's macroblock grid).

A live stats bar shows capture size, encoded/decoded frame counts, keyframe
count, total bytes, and average bytes per frame.

Capture, conversion and encode/decode run in a **background isolate**
([capture_pipeline.dart](lib/capture_pipeline.dart)) — `dart_usermedia` reads
block until the next frame, and the pixel work is CPU-heavy — so the UI
thread only uploads finished images.

If no camera (or no `usermedia_ffi` library) is available, capture falls back
to `dart_usermedia`'s synthetic **videotest** pattern so the codec loopback
still runs; the source is shown above the preview. Codec failures (libvpx
missing, VP9 not built in, ABI mismatch) are shown in the decoded panel while
the preview keeps running.

## Project layout

```
example/flutter_camera/
├── lib/
│   ├── main.dart                  # UI only
│   ├── capture_pipeline.dart      # isolate: getUserMedia -> I420 -> codec loopback; DemoCodec
│   ├── video_frame_to_i420.dart   # VideoFrame (RGB32 / I420) -> I420Frame; I420 -> BGRA
│   ├── dart_vp8_pipeline.dart     # pure-Dart VP8 loopback (media_codecs)
│   └── vpx_pipeline.dart          # LoopbackPipeline + libvpx VP8/VP9 loopback + stats
├── android/.../MainActivity.kt    # CAMERA runtime permission (method channel)
├── pubspec.yaml
└── README.md
```

## Setup

```bash
cd example/flutter_camera
flutter pub get
```

Path dependencies: `pure_dart_webrtc` (`../../`), plus sibling checkouts of
[dart-usermedia](https://github.com/KellyKinyama/dart-usermedia)
(`../../../dart-usermedia`) and media-codecs (`../../../media-codecs`).

### Native libraries

Camera capture needs `usermedia_ffi`. libvpx is **optional** — only the
`VP8 · libvpx` / `VP9 · libvpx` chips use it; the default `VP8 · Dart` codec
is pure Dart.

**1. `usermedia_ffi` (camera capture, from dart-usermedia)**

| Platform | How |
| --- | --- |
| **Windows** | `dart-usermedia\native\scripts\build_native.ps1`. The Windows CMake build copies `usermedia_ffi.dll` next to the `.exe` automatically. |
| **Linux** | `dart-usermedia/native/scripts/build-linux.sh`. The Linux CMake build copies `libusermedia_ffi.so` into the bundle root. |
| **Android** | `dart-usermedia\native\scripts\build-android.ps1`, then put the per-ABI `libusermedia_ffi.so` files in `android/app/src/main/jniLibs/<abi>/`. |
| **macOS / iOS** | Not implemented by dart_usermedia — the app runs with the videotest source. |

Override the location with `USERMEDIA_FFI_PATH=<dir containing the library>`.

**2. libvpx (optional; libvpx chips only)** — the wrapper is pure Dart FFI and does not bundle
libvpx. Its bindings target the libvpx ABI documented in
`lib/src/codecs/vpx/README.md` (encoder ABI 34); a newer libvpx (e.g. 1.16)
reports `VPX_CODEC_ABI_MISMATCH`.

| Platform | What to install / bundle |
| --- | --- |
| **Windows** | `pacman -S mingw-w64-x86_64-libvpx` (MSYS2). Either run with `C:\msys64\mingw64\bin` on `PATH`, or copy `libvpx-1.dll` next to the built `.exe`, or set `VPX_LIB_PATH=C:\full\path\to\libvpx-1.dll`. |
| **Linux** | `apt install libvpx7` (or `libvpx6`). Already on the loader path. |
| **Android** | Build libvpx for `arm64-v8a` / `armeabi-v7a` / `x86_64` and drop the `.so` files into `android/app/src/main/jniLibs/<abi>/libvpx.so`. |

> The loader's search order is documented in `lib/src/codecs/vpx/vpx_loader.dart`. The simplest portable override is the `VPX_LIB_PATH` env var.

### Camera permission

* **Android** — `CAMERA` is declared in `AndroidManifest.xml` and requested
  at startup through a small method channel in `MainActivity.kt`
  (no permission plugin, so desktop builds have no extra native deps).
* **Windows** — allow desktop apps under *Settings → Privacy & security →
  Camera*.
* **Linux** — the user needs access to `/dev/video*` (usually the `video`
  group).

## Run

```bash
flutter run -d windows
flutter run -d linux
flutter run -d <android-id>
```

You should see two panels (live preview + decoded round-trip) plus a stats
bar. Press the codec chip to cycle codecs — the encoder and decoder are
rebuilt in the isolate and the next frame becomes a fresh keyframe under the
new codec.

## How it works

```
             background isolate                               UI isolate
 ───────────────────────────────────────────────────    ───────────────────────
 getUserMedia (camera | videotest)
        │ VideoFrame (RGB32 / I420)
        ├─► toRgba() ─────────── TransferableTypedData ─►  preview RawImage
        │
        └─► videoFrameToI420
                 │
                 ▼
        LoopbackPipeline.process   (VP8 · Dart | VP8/VP9 · libvpx)
                 ├─ encode  --> VP8 / VP9 frame
                 └─ decode  --> I420Frame
                                   │
                          i420ToBgra8888
                                   └──── TransferableTypedData ─►  decoded RawImage
                                                                   + stats bar
```

Capture runs at the camera's rate; the UI drops a frame if the previous one
is still being uploaded, so a slow display never backs up the capture loop.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| Preview title says `videotest (camera unavailable: …)` | No camera, camera busy in another app, or `usermedia_ffi` not found — build it / set `USERMEDIA_FFI_PATH`. |
| Decoded panel: `Could not load libvpx. Tried: …` | You picked a libvpx chip without libvpx installed; set `VPX_LIB_PATH`, or switch back to `VP8 · Dart`. |
| Decoded panel: `VPX_CODEC_ABI_MISMATCH` | The libvpx found is a different ABI version than the bindings (e.g. libvpx 1.16). Use the MSYS2 build or regenerate the bindings. |
| Decoded panel: `Failed to lookup symbol 'vpx_codec_vp9_cx'` | libvpx was built without VP9 — use a VP8 chip. |
| `VP8 · Dart` decoded panel lags the preview | Higher capture sizes cost more CPU in pure Dart (≈15–27 fps at 1280x720 AOT); use a release build or 640x480. |
| Black "Decoded" panel for >1s | First keyframe hasn't arrived yet (libvpx may buffer the very first frame) — wait one beat. |
| `Camera permission denied.` (Android) | Grant CAMERA in system settings and restart the app. |
