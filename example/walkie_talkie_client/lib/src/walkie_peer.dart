// Walkie-talkie peer — one Publisher + one Subscriber RTCPeerConnection
// mirroring the ion-style SFU's split-PC topology, on the pure-Dart stack:
//
//   mic (dart_usermedia) → Opus (media_codecs) ─┐
//   camera (optional)    → VP8  (media_codecs) ─┴→ publisher PC ──► SFU
//   SFU ──► subscriber PC → Opus → speaker (dart_usermedia AudioPlayer)
//                         → VP8  → decoder isolate → RGBA frames for the UI
//
// Both connections are the *active* ICE/DTLS side (turn_server's IceAgent):
// the SFU is a pure-Dart, answer-only endpoint.

import 'dart:async';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart'
    show parseSdp, SdpSessionMap;
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart';

import 'signaling.dart';

/// One remote publisher (keyed by its SFU stream id).
class RemoteSpeaker {
  RemoteSpeaker(this.uid);
  final String uid;

  /// True while the SFU forwards video for this publisher.
  bool hasVideo = false;

  /// Decoded video frames (RGBA), while [hasVideo].
  Stream<DecodedVideoFrame>? video;

  /// Last time an audio packet arrived (talking indicator).
  DateTime? lastAudioAt;

  bool get talking =>
      lastAudioAt != null &&
      DateTime.now().difference(lastAudioAt!) <
          const Duration(milliseconds: 400);
}

class WalkiePeer {
  final SignalingChannel signaling;
  final String uid;
  final String channelSid;

  /// STUN / TURN URLs for the ICE agents.
  final List<String> iceServers;

  RTCPeerConnection? _pub;
  RTCPeerConnection? _sub;
  MicrophoneCapture? _mic;
  CameraCapture? _camera;
  RTCRtpTransceiver? _camTx;
  StreamSubscription<EncodedVideoFrame>? _camSub;
  final _subs = <StreamSubscription<Object?>>[];
  bool _negotiating = false;
  bool _renegotiateAgain = false;
  final _remoteMedia = <String, _RemoteMedia>{};
  final _remotes = <String, RemoteSpeaker>{};
  final Set<RTCRtpReceiver> _wiredReceivers = {};
  bool _closed = false;
  Future<void> _signalChain = Future.value();

  /// Candidates trickled before the matching remote description.
  final _pendingCandidates = <String, List<RTCIceCandidate>>{};

  /// Called when the set of remotes (or their video state) changes.
  void Function(List<RemoteSpeaker>)? onRemotesChanged;

  /// Local camera preview frames, while the camera is on.
  void Function(PreviewFrame frame)? onLocalPreview;

  /// Called with `true` once the publisher PC is `connected`; `false` after.
  void Function(bool connected)? onConnectionStateChanged;

  /// Surfaced for user-visible error toasts.
  void Function(String message)? onError;

  bool _pubConnected = false;

  WalkiePeer({
    required this.signaling,
    required this.uid,
    required this.channelSid,
    this.iceServers = const [],
  });

  bool get micEnabled => !(_mic?.muted ?? true);
  bool get cameraOn => _camera != null;

  RTCConfiguration get _config => RTCConfiguration(
        defaultAudioCodecs: [OpusCodec()],
        defaultVideoCodecs: [Vp8Codec()],
      );

  TurnIceAgent _agent() => TurnIceAgent(
        iceServers: [
          for (final u in iceServers) IceServer(urls: [u]),
        ],
        onError: (e) => onError?.call('ice: $e'),
      );

  Future<void> connect() async {
    signaling.onMessage = (m) {
      // In order: a trickle must not overtake the offer/answer before it.
      _signalChain = _signalChain.then((_) => _onSignalMessage(m));
    };
    await signaling.connect();

    // Start muted — push-to-talk semantics.
    _mic = await MicrophoneCapture.start(startMuted: true);

    await _ensurePublisher();
    await _ensureSubscriber();

    signaling.send({'type': 'join', 'uid': uid});
    await _sendPublisherOffer();
  }

  Future<void> _ensurePublisher() async {
    final pc = RTCPeerConnection(_config);
    _pub = pc;
    final audioTx = pc.addTransceiver(
      trackOrKind: MediaKind.audio,
      direction: RTCRtpTransceiverDirection.sendonly,
      streams: [MediaStream(id: uid)],
    );
    final audio = RtpSendStream(audioTx.sender,
        payloadType: audioTx.codecs.first.payloadType);
    _subs.add(_mic!.packets.listen(audio.sendOpus));

    pc.onIceCandidate = (cand) => _trickle('pub', cand);
    pc.onConnectionStateChange = (state) {
      _pubConnected = state == RTCPeerConnectionState.connected;
      _emitConnected();
    };
    await pc.bindWithIceAgent(_agent());
  }

  Future<void> _ensureSubscriber() async {
    final pc = RTCPeerConnection(_config);
    _sub = pc;
    pc.onIceCandidate = (cand) => _trickle('sub', cand);
    pc.onTrack = _onTrack;
    await pc.bindWithIceAgent(_agent());
  }

  void _trickle(String target, RTCIceCandidate? cand) {
    if (cand == null) return;
    signaling.send({
      'type': 'trickle',
      'target': target,
      'candidate': cand.candidate,
      'sdpMid': cand.sdpMid,
      'sdpMLineIndex': cand.sdpMLineIndex,
    });
  }

  void _onTrack(RTCTrackEvent event) {
    if (event.streams.isEmpty) return;
    final receiver = event.receiver;
    if (!_wiredReceivers.add(receiver)) return;
    final id = event.streams.first.id;
    final media = _remoteMedia.putIfAbsent(id, _RemoteMedia.new);
    final speaker = _remotes.putIfAbsent(id, () => RemoteSpeaker(id));

    if (event.track.kind == MediaKind.audio) {
      final playback = media.audio ??= OpusPlayback();
      _subs.add(receiver.onRtp.listen((rtp) {
        speaker.lastAudioAt = DateTime.now();
        try {
          playback.add(rtp);
        } catch (e) {
          onError?.call('audio output: $e');
        }
      }));
    } else {
      final assembler = Vp8FrameAssembler();
      _subs.add(receiver.onRtp.listen((rtp) async {
        final frame = assembler.add(rtp);
        if (frame == null) return;
        final worker = await media.videoWorker();
        worker.decode(frame);
      }));
      unawaited(media.videoWorker().then((w) {
        speaker.video = w.frames;
        _notifyRemotes();
      }));
    }
  }

  /// Rebuilds the remote set from the SFU's latest subscriber offer: a
  /// publisher that left disappears from the offer (or goes inactive).
  void _syncRemotesWith(String offerSdp) {
    final active = <String, Set<String>>{}; // stream id -> kinds
    for (final m in parseSdp(offerSdp).mediaList) {
      final dir = '${m['direction'] ?? 'sendrecv'}';
      if (dir != 'sendonly' && dir != 'sendrecv') continue;
      final msid = m['msid']?.toString();
      if (msid == null || msid.isEmpty) continue;
      final stream = msid.split(' ').first;
      if (stream == '-') continue;
      active.putIfAbsent(stream, () => {}).add('${m['type']}');
    }
    for (final id in _remotes.keys.toList()) {
      if (!active.containsKey(id)) {
        _remotes.remove(id);
        _remoteMedia.remove(id)?.close();
      }
    }
    for (final e in active.entries) {
      final r = _remotes.putIfAbsent(e.key, () => RemoteSpeaker(e.key));
      r.hasVideo = e.value.contains('video');
    }
    _notifyRemotes();
  }

  void _emitConnected() {
    // The subscriber PC only negotiates once another member publishes, so a
    // lone user is "connected" as soon as they can be heard.
    onConnectionStateChanged?.call(_pubConnected);
  }

  void _notifyRemotes() {
    onRemotesChanged?.call(_remotes.values.toList(growable: false));
  }

  Future<void> _onSignalMessage(Map<String, dynamic> msg) async {
    try {
      switch (msg['type']) {
        case 'answer':
          if (msg['target'] == 'pub' && _pub != null) {
            await _pub!.setRemoteDescription(
              RTCSessionDescription(RTCSdpType.answer, msg['sdp'] as String),
            );
            await _flushCandidates('pub', _pub!);
            _negotiating = false;
            if (_renegotiateAgain) {
              _renegotiateAgain = false;
              await _sendPublisherOffer();
            }
          }
          break;
        case 'offer':
          if (msg['target'] == 'sub' && _sub != null) {
            final sdp = msg['sdp'] as String;
            await _sub!.setRemoteDescription(
              RTCSessionDescription(RTCSdpType.offer, sdp),
            );
            await _flushCandidates('sub', _sub!);
            final answer = await _sub!.createAnswer();
            await _sub!.setLocalDescription(answer);
            signaling.send({
              'type': 'answer',
              'target': 'sub',
              'sdp': answer.sdp,
            });
            _syncRemotesWith(sdp);
          }
          break;
        case 'trickle':
          final target = msg['target'] == 'pub' ? 'pub' : 'sub';
          final pc = target == 'pub' ? _pub : _sub;
          final cand = msg['candidate'] as String?;
          if (pc == null || cand == null || cand.isEmpty) return;
          final ice = RTCIceCandidate(
            candidate: cand,
            sdpMid: msg['sdpMid'] as String?,
            sdpMLineIndex: (msg['sdpMLineIndex'] as num?)?.toInt(),
          );
          if (pc.remoteDescription == null) {
            _pendingCandidates.putIfAbsent(target, () => []).add(ice);
          } else {
            await pc.addIceCandidate(ice);
          }
          break;
        case 'error':
          onError?.call((msg['reason'] ?? 'unknown').toString());
          break;
      }
    } catch (e) {
      onError?.call('signal: $e');
    }
  }

  Future<void> _flushCandidates(String target, RTCPeerConnection pc) async {
    final pending = _pendingCandidates.remove(target);
    if (pending == null) return;
    for (final c in pending) {
      await pc.addIceCandidate(c);
    }
  }

  /// Hot-mic: start sending encoded audio.
  void pushToTalk() => _mic?.muted = false;

  /// Release the floor: stop sending audio.
  void releaseToTalk() => _mic?.muted = true;

  /// Acquire the camera, add a VP8 track to the publisher and renegotiate.
  /// Idempotent.
  Future<void> enableCamera() async {
    final pc = _pub;
    if (_camera != null || pc == null) return;
    final CameraCapture cam;
    try {
      cam = await CameraCapture.start(width: 640, height: 480, fps: 24);
    } catch (e) {
      onError?.call('camera: $e');
      return;
    }
    _camera = cam;
    _subs.add(cam.previews.listen((f) => onLocalPreview?.call(f)));
    final tx = pc.addTransceiver(
      trackOrKind: MediaKind.video,
      direction: RTCRtpTransceiverDirection.sendonly,
      streams: [MediaStream(id: uid)],
    );
    _camTx = tx;
    final video =
        RtpSendStream(tx.sender, payloadType: tx.codecs.first.payloadType);
    _camSub = cam.frames.listen(video.sendVp8);
    await _sendPublisherOffer();
    // A keyframe right after the SFU knows the track.
    Timer(const Duration(milliseconds: 500), () => _camera?.requestKeyframe());
  }

  /// Stop the camera, drop the track and renegotiate. Idempotent.
  Future<void> disableCamera() async {
    final cam = _camera;
    final pc = _pub;
    if (cam == null || pc == null) return;
    _camera = null;
    await _camSub?.cancel();
    _camSub = null;
    final tx = _camTx;
    _camTx = null;
    if (tx != null) pc.removeTrack(tx.sender);
    await cam.stop();
    await _sendPublisherOffer();
  }

  Future<void> _sendPublisherOffer() async {
    final pc = _pub;
    if (pc == null) return;
    // One offer at a time: a change during negotiation goes in the next.
    if (_negotiating) {
      _renegotiateAgain = true;
      return;
    }
    _negotiating = true;
    try {
      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      signaling.send({'type': 'offer', 'target': 'pub', 'sdp': offer.sdp});
    } catch (e) {
      _negotiating = false;
      onError?.call('renegotiate: $e');
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      signaling.send({'type': 'leave'});
    } catch (_) {}
    await signaling.close();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    await _camSub?.cancel();
    try {
      _pub?.close();
    } catch (_) {}
    try {
      _sub?.close();
    } catch (_) {}
    await _camera?.stop();
    await _mic?.stop();
    for (final m in _remoteMedia.values) {
      m.close();
    }
    _remoteMedia.clear();
    _pub = null;
    _sub = null;
    _camera = null;
    _mic = null;
    _remotes.clear();
    _notifyRemotes();
  }
}

class _RemoteMedia {
  OpusPlayback? audio;
  Future<Vp8DecodeWorker>? _video;

  Future<Vp8DecodeWorker> videoWorker() => _video ??= Vp8DecodeWorker.start();

  void close() {
    audio?.close();
    _video?.then((w) => w.close());
  }
}
