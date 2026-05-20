import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

/// WHIP publisher state.
enum WhipState { idle, connecting, live, error, stopping }

/// One-shot WHIP publisher built on top of `flutter_webrtc`. Captures a
/// local audio+video stream, opens a sendonly PeerConnection, POSTs the
/// offer to the WHIP endpoint, applies the answer, and tracks the
/// resource URL for clean teardown.
class WhipPublisher {
  WhipPublisher({
    required this.whipUri,
    required this.token,
    this.captureWidth = 640,
    this.captureHeight = 480,
    this.captureFps = 24,
    this.iceServers = const ['stun:stun.l.google.com:19302'],
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final Uri whipUri;
  final String token;
  final int captureWidth;
  final int captureHeight;
  final int captureFps;
  final List<String> iceServers;
  final http.Client _http;

  WhipState state = WhipState.idle;
  String? lastError;
  RTCPeerConnectionState? connectionState;

  RTCPeerConnection? _pc;
  MediaStream? _local;
  Uri? _resourceUri;

  void Function(WhipState)? onStateChanged;
  void Function(MediaStream?)? onLocalStream;
  void Function(String)? onLog;

  MediaStream? get localStream => _local;
  Uri? get resourceUri => _resourceUri;

  /// Acquire camera+mic, open the PeerConnection, exchange SDP via
  /// WHIP, and start sending. Throws on failure.
  Future<void> start() async {
    if (state == WhipState.live || state == WhipState.connecting) return;
    _setState(WhipState.connecting);
    try {
      _local = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': {
          'width': captureWidth,
          'height': captureHeight,
          'frameRate': captureFps,
          'facingMode': 'environment',
        },
      });
      onLocalStream?.call(_local);

      _pc = await createPeerConnection({
        'iceServers': [
          for (final s in iceServers) {'urls': s},
        ],
        'sdpSemantics': 'unified-plan',
      });

      _pc!.onConnectionState = (s) {
        connectionState = s;
        onLog?.call('peer state: $s');
        if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
            s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          if (state == WhipState.live) {
            lastError = 'connection $s';
            _setState(WhipState.error);
          }
        }
      };

      for (final t in _local!.getTracks()) {
        await _pc!.addTrack(t, _local!);
      }

      final offer = await _pc!.createOffer({});
      await _pc!.setLocalDescription(offer);
      await _waitForGather(_pc!);

      final local = await _pc!.getLocalDescription();
      if (local == null || local.sdp == null) {
        throw StateError('no local SDP after gather');
      }

      onLog?.call('POST ${whipUri.toString()}');
      final resp = await _http.post(
        whipUri,
        headers: {
          'Content-Type': 'application/sdp',
          if (token.isNotEmpty) 'Authorization': 'Bearer $token',
        },
        body: local.sdp,
      );
      if (resp.statusCode != 201) {
        throw StateError('WHIP POST failed: ${resp.statusCode} ${resp.body}');
      }
      final loc = resp.headers['location'];
      if (loc == null) throw StateError('WHIP answer missing Location');
      _resourceUri = whipUri.resolve(loc);
      onLog?.call('resource: $_resourceUri');

      await _pc!.setRemoteDescription(
        RTCSessionDescription(resp.body, 'answer'),
      );

      _setState(WhipState.live);
    } catch (e) {
      lastError = '$e';
      onLog?.call('error: $e');
      await _safeStop();
      _setState(WhipState.error);
      rethrow;
    }
  }

  /// Send the WHIP DELETE and tear down the local PeerConnection.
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
    try {
      await _pc?.close();
    } catch (_) {}
    _pc = null;
    if (_local != null) {
      for (final t in _local!.getTracks()) {
        try {
          await t.stop();
        } catch (_) {}
      }
      try {
        await _local!.dispose();
      } catch (_) {}
      _local = null;
      onLocalStream?.call(null);
    }
    _resourceUri = null;
  }

  void _setState(WhipState s) {
    state = s;
    onStateChanged?.call(s);
  }

  /// Block until ICE gathering reaches `complete`, or 3 s elapses.
  static Future<void> _waitForGather(RTCPeerConnection pc) async {
    if (pc.iceGatheringState ==
        RTCIceGatheringState.RTCIceGatheringStateComplete) {
      return;
    }
    final c = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !c.isCompleted) {
        c.complete();
      }
    };
    await c.future.timeout(const Duration(seconds: 3), onTimeout: () {});
  }
}
