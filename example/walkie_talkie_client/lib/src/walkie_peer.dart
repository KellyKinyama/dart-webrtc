// Walkie-talkie peer — one Publisher + one Subscriber RTCPeerConnection
// mirroring the ion-style SFU's split-PC topology, audio-only.

import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'signaling.dart';

class RemoteSpeaker {
  final String uid;
  final MediaStream stream;
  RemoteSpeaker(this.uid, this.stream);
}

class WalkiePeer {
  final SignalingChannel signaling;
  final String uid;
  final String channelSid;
  final List<Map<String, dynamic>> iceServers;

  RTCPeerConnection? _pub;
  RTCPeerConnection? _sub;
  MediaStream? _local;
  MediaStreamTrack? _micTrack;
  MediaStreamTrack? _camTrack;
  RTCRtpSender? _camSender;
  bool _negotiating = false;

  final _remotes = <String, RemoteSpeaker>{};

  /// Called when the set of remote audio streams changes.
  void Function(List<RemoteSpeaker>)? onRemotesChanged;

  /// Called whenever the local camera track is added or removed so
  /// the UI can show/hide the self-preview.
  void Function(MediaStream? localStream)? onLocalStreamChanged;

  /// Called with `true` once both publisher + subscriber PCs reach
  /// `connected`; `false` on disconnect.
  void Function(bool connected)? onConnectionStateChanged;

  /// Surfaced for user-visible error toasts.
  void Function(String message)? onError;

  bool _pubConnected = false;
  bool _subConnected = false;

  WalkiePeer({
    required this.signaling,
    required this.uid,
    required this.channelSid,
    this.iceServers = const [],
  });

  bool get micEnabled => _micTrack?.enabled ?? false;
  bool get cameraOn => _camTrack != null;
  MediaStream? get localStream => _local;

  Future<void> connect() async {
    signaling.onMessage = _onSignalMessage;
    await signaling.connect();

    await _ensurePublisher();
    await _ensureSubscriber();

    signaling.send({'type': 'join', 'uid': uid});

    final offer = await _pub!.createOffer({
      'offerToReceiveAudio': false,
      'offerToReceiveVideo': false,
    });
    await _pub!.setLocalDescription(offer);
    signaling.send({'type': 'offer', 'target': 'pub', 'sdp': offer.sdp});
  }

  Future<void> _ensurePublisher() async {
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    _pub = pc;

    final local = await navigator.mediaDevices.getUserMedia({
      'audio': {
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
      },
      'video': false,
    });
    _local = local;
    for (final t in local.getAudioTracks()) {
      _micTrack = t;
      // Start muted — push-to-talk semantics.
      t.enabled = false;
      await pc.addTrack(t, local);
    }

    pc.onIceCandidate = (cand) {
      if (cand.candidate == null) return;
      signaling.send({
        'type': 'trickle',
        'target': 'pub',
        'candidate': cand.candidate,
        'sdpMid': cand.sdpMid,
        'sdpMLineIndex': cand.sdpMLineIndex,
      });
    };
    pc.onConnectionState = (state) {
      _pubConnected =
          state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      _emitConnected();
    };
  }

  Future<void> _ensureSubscriber() async {
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    _sub = pc;

    pc.onIceCandidate = (cand) {
      if (cand.candidate == null) return;
      signaling.send({
        'type': 'trickle',
        'target': 'sub',
        'candidate': cand.candidate,
        'sdpMid': cand.sdpMid,
        'sdpMLineIndex': cand.sdpMLineIndex,
      });
    };
    pc.onConnectionState = (state) {
      _subConnected =
          state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      _emitConnected();
    };
    pc.onTrack = (event) {
      if (event.streams.isEmpty) return;
      final stream = event.streams.first;
      // Use the stream id as the key; the SFU labels streams per
      // publishing peer so this keeps one entry per remote uid.
      final key = stream.id;
      _remotes[key] = RemoteSpeaker(key, stream);
      _notifyRemotes();
      stream.onRemoveTrack = (_) {
        _remotes.remove(key);
        _notifyRemotes();
      };
    };
  }

  void _emitConnected() {
    onConnectionStateChanged?.call(_pubConnected && _subConnected);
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
              RTCSessionDescription(msg['sdp'] as String, 'answer'),
            );
          }
          break;
        case 'offer':
          if (msg['target'] == 'sub' && _sub != null) {
            await _sub!.setRemoteDescription(
              RTCSessionDescription(msg['sdp'] as String, 'offer'),
            );
            final answer = await _sub!.createAnswer({});
            await _sub!.setLocalDescription(answer);
            signaling.send({
              'type': 'answer',
              'target': 'sub',
              'sdp': answer.sdp,
            });
          }
          break;
        case 'trickle':
          final pc = msg['target'] == 'pub' ? _pub : _sub;
          if (pc == null) return;
          await pc.addCandidate(
            RTCIceCandidate(
              msg['candidate'] as String?,
              msg['sdpMid'] as String?,
              (msg['sdpMLineIndex'] as num?)?.toInt(),
            ),
          );
          break;
        case 'error':
          onError?.call((msg['reason'] ?? 'unknown').toString());
          break;
      }
    } catch (e) {
      onError?.call('signal: $e');
    }
  }

  /// Hot-mic: enable the local audio track so it actually publishes.
  void pushToTalk() {
    final t = _micTrack;
    if (t == null) return;
    t.enabled = true;
  }

  /// Release the floor: mute locally.
  void releaseToTalk() {
    final t = _micTrack;
    if (t == null) return;
    t.enabled = false;
  }

  /// Lazily acquire the camera, add its track to the publisher PC,
  /// and renegotiate. Idempotent.
  Future<void> enableCamera() async {
    if (_camTrack != null) return;
    final pc = _pub;
    final local = _local;
    if (pc == null || local == null) return;
    final MediaStream camStream;
    try {
      camStream = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          'width': {'ideal': 640},
          'height': {'ideal': 480},
          'frameRate': {'ideal': 24},
          'facingMode': 'user',
        },
      });
    } catch (e) {
      onError?.call('camera: $e');
      return;
    }
    final tracks = camStream.getVideoTracks();
    if (tracks.isEmpty) {
      onError?.call('camera: no video track');
      return;
    }
    final t = tracks.first;
    _camTrack = t;
    // Attach to the same local stream id so the SFU groups them.
    await local.addTrack(t);
    _camSender = await pc.addTrack(t, local);
    onLocalStreamChanged?.call(_local);
    await _renegotiatePublisher();
  }

  /// Stop the camera, drop the sender, and renegotiate. Idempotent.
  Future<void> disableCamera() async {
    final t = _camTrack;
    final pc = _pub;
    if (t == null || pc == null) return;
    _camTrack = null;
    try {
      if (_camSender != null) {
        await pc.removeTrack(_camSender!);
      }
    } catch (_) {}
    _camSender = null;
    try {
      await _local?.removeTrack(t);
    } catch (_) {}
    try {
      await t.stop();
    } catch (_) {}
    onLocalStreamChanged?.call(_local);
    await _renegotiatePublisher();
  }

  Future<void> _renegotiatePublisher() async {
    final pc = _pub;
    if (pc == null) return;
    if (_negotiating) return;
    _negotiating = true;
    try {
      final offer = await pc.createOffer({
        'offerToReceiveAudio': false,
        'offerToReceiveVideo': false,
      });
      await pc.setLocalDescription(offer);
      signaling.send({'type': 'offer', 'target': 'pub', 'sdp': offer.sdp});
    } catch (e) {
      onError?.call('renegotiate: $e');
    } finally {
      _negotiating = false;
    }
  }

  Future<void> close() async {
    try {
      signaling.send({'type': 'leave'});
    } catch (_) {}
    await signaling.close();
    try {
      await _pub?.close();
    } catch (_) {}
    try {
      await _sub?.close();
    } catch (_) {}
    try {
      for (final t in _local?.getTracks() ?? const <MediaStreamTrack>[]) {
        await t.stop();
      }
      await _local?.dispose();
    } catch (_) {}
    _pub = null;
    _sub = null;
    _local = null;
    _micTrack = null;
    _camTrack = null;
    _camSender = null;
    _remotes.clear();
    _notifyRemotes();
    onLocalStreamChanged?.call(null);
  }
}
