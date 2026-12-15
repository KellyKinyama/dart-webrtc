import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart';

/// WHIP publisher state.
enum WhipState { idle, connecting, live, error, stopping }

/// One-shot WHIP publisher on the pure-Dart stack:
///
///   dart_usermedia camera → pure-Dart VP8 ┐
///   dart_usermedia mic    → pure-Dart Opus ┴→ RTCPeerConnection (sendonly,
///   active ICE via turn_server's agent) → WHIP POST → answer → live.
///
/// `stop()` sends `DELETE <Location>` so the server closes the recording.
class WhipPublisher {
  WhipPublisher({
    required this.whipUri,
    required this.token,
    this.captureWidth = 640,
    this.captureHeight = 480,
    this.captureFps = 24,
    this.videoBitrate = 800000,
    this.iceServers = const ['stun:stun.l.google.com:19302'],
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final Uri whipUri;
  final String token;
  final int captureWidth;
  final int captureHeight;
  final int captureFps;
  final int videoBitrate;

  /// STUN / TURN URLs (`stun:host:port`, `turn:host:port?transport=udp`).
  final List<String> iceServers;
  final http.Client _http;

  WhipState state = WhipState.idle;
  String? lastError;
  RTCPeerConnectionState? connectionState;

  RTCPeerConnection? _pc;
  CameraCapture? _camera;
  MicrophoneCapture? _mic;
  final List<StreamSubscription<Object?>> _subs = [];
  Uri? _resourceUri;

  void Function(WhipState)? onStateChanged;
  void Function(String)? onLog;

  /// Local preview (RGBA) while capturing.
  void Function(PreviewFrame frame)? onPreview;

  Uri? get resourceUri => _resourceUri;

  /// Camera label once capture started.
  String? get cameraLabel => _camera?.deviceLabel;

  /// Open camera + mic, negotiate via WHIP, and start sending. Throws on
  /// failure (after cleaning up).
  Future<void> start() async {
    if (state == WhipState.live || state == WhipState.connecting) return;
    _setState(WhipState.connecting);
    try {
      final cam = await CameraCapture.start(
        width: captureWidth,
        height: captureHeight,
        fps: captureFps,
        bitrate: videoBitrate,
        keyframeInterval: captureFps * 2,
      );
      _camera = cam;
      _subs.add(cam.previews.listen((f) => onPreview?.call(f)));
      onLog?.call('camera: ${cam.deviceLabel} ${cam.width}x${cam.height} '
          'VP8 (pure Dart)');
      try {
        _mic = await MicrophoneCapture.start();
        onLog?.call('microphone: ${_mic!.deviceLabel} Opus 48 kHz');
      } catch (e) {
        onLog?.call('no microphone, video only ($e)');
      }

      final pc = RTCPeerConnection(RTCConfiguration(
        defaultVideoCodecs: [Vp8Codec()],
        defaultAudioCodecs: [OpusCodec()],
      ));
      _pc = pc;
      final videoTx = pc.addTransceiver(
        trackOrKind: MediaKind.video,
        direction: RTCRtpTransceiverDirection.sendonly,
        streams: [MediaStream(id: 'whip')],
      );
      final audioTx = _mic == null
          ? null
          : pc.addTransceiver(
              trackOrKind: MediaKind.audio,
              direction: RTCRtpTransceiverDirection.sendonly,
              streams: [MediaStream(id: 'whip')],
            );

      final connected = Completer<void>();
      pc.onConnectionStateChange = (s) {
        connectionState = s;
        onLog?.call('peer state: ${s.name}');
        if (s == RTCPeerConnectionState.connected) {
          if (!connected.isCompleted) connected.complete();
        } else if (s == RTCPeerConnectionState.failed ||
            s == RTCPeerConnectionState.closed) {
          if (!connected.isCompleted) {
            connected.completeError(StateError('connection ${s.name}'));
          } else if (state == WhipState.live) {
            lastError = 'connection ${s.name}';
            _setState(WhipState.error);
          }
        }
      };

      // WHIP servers usually don't take trickle ICE: gather first, then
      // offer with every candidate inline.
      final gathered = Completer<void>();
      pc.onIceCandidate = (c) {
        if (c == null && !gathered.isCompleted) gathered.complete();
      };
      await pc.bindWithIceAgent(TurnIceAgent(
        iceServers: [
          for (final u in iceServers) IceServer(urls: [u]),
        ],
        onError: (e) => onLog?.call('ice: $e'),
      ));
      await gathered.future
          .timeout(const Duration(seconds: 3), onTimeout: () {});

      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);

      onLog?.call('POST $whipUri');
      final resp = await _http.post(
        whipUri,
        headers: {
          'Content-Type': 'application/sdp',
          if (token.isNotEmpty) 'Authorization': 'Bearer $token',
        },
        body: offer.sdp,
      );
      if (resp.statusCode != 201) {
        throw StateError('WHIP POST failed: ${resp.statusCode} ${resp.body}');
      }
      final loc = resp.headers['location'];
      if (loc == null) throw StateError('WHIP answer missing Location');
      _resourceUri = whipUri.resolve(loc);
      onLog?.call('resource: $_resourceUri');

      await pc.setRemoteDescription(
          RTCSessionDescription(RTCSdpType.answer, resp.body));
      await connected.future.timeout(const Duration(seconds: 15));

      final video = RtpSendStream(videoTx.sender,
          payloadType: videoTx.codecs.first.payloadType);
      _subs.add(cam.frames.listen(video.sendVp8));
      cam.requestKeyframe();
      final mic = _mic;
      if (mic != null && audioTx != null) {
        final audio = RtpSendStream(audioTx.sender,
            payloadType: audioTx.codecs.first.payloadType);
        _subs.add(mic.packets.listen(audio.sendOpus));
      }
      _setState(WhipState.live);
    } catch (e) {
      lastError = '$e';
      onLog?.call('error: $e');
      await _safeStop();
      _setState(WhipState.error);
      rethrow;
    }
  }

  /// Send the WHIP DELETE and tear everything down.
  Future<void> stop() async {
    if (state == WhipState.idle || state == WhipState.stopping) return;
    _setState(WhipState.stopping);
    if (_resourceUri != null) {
      try {
        await _http
            .delete(
              _resourceUri!,
              headers: {if (token.isNotEmpty) 'Authorization': 'Bearer $token'},
            )
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        onLog?.call('DELETE failed (ignored): $e');
      }
    }
    await _safeStop();
    _setState(WhipState.idle);
  }

  Future<void> _safeStop() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    try {
      _pc?.close();
    } catch (_) {}
    _pc = null;
    await _camera?.stop();
    _camera = null;
    await _mic?.stop();
    _mic = null;
    _resourceUri = null;
  }

  void _setState(WhipState s) {
    state = s;
    onStateChanged?.call(s);
  }
}
