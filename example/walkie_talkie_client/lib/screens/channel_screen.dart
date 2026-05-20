// Single-channel walkie-talkie view: video tile grid for remote
// peers + self-preview, a push-to-talk button for audio, and a
// camera toggle. Remote audio is driven by the RTCVideoView's
// underlying audio sink (works even for audio-only remotes via a
// zero-sized hidden view).

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

import '../src/app_session.dart';
import '../src/signaling.dart';
import '../src/walkie_peer.dart';

class ChannelScreen extends StatefulWidget {
  final AppSession session;
  final String channelSid;
  const ChannelScreen({
    super.key,
    required this.session,
    required this.channelSid,
  });

  @override
  State<ChannelScreen> createState() => _ChannelScreenState();
}

class _ChannelScreenState extends State<ChannelScreen> {
  WalkiePeer? _peer;
  bool _connected = false;
  bool _talking = false;
  bool _cameraOn = false;
  bool _cameraBusy = false;
  String? _error;
  List<RemoteSpeaker> _remotes = const [];
  final Map<String, RTCVideoRenderer> _renderers = {};
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();

  @override
  void initState() {
    super.initState();
    _localRenderer.initialize();
    _connect();
  }

  Future<void> _connect() async {
    final status = await Permission.microphone.request();
    if (!status.isGranted) {
      setState(() => _error = 'Microphone permission denied');
      return;
    }

    final wsUri = widget.session.wsForChannel(widget.channelSid);
    if (wsUri == null) {
      setState(() => _error = 'No server URL or token');
      return;
    }

    final peer =
        WalkiePeer(
            signaling: SignalingChannel(wsUri),
            uid: widget.session.uid!,
            channelSid: widget.channelSid,
            iceServers: const [
              {'urls': 'stun:stun.l.google.com:19302'},
            ],
          )
          ..onConnectionStateChanged = (c) {
            if (mounted) setState(() => _connected = c);
          }
          ..onRemotesChanged = _onRemotes
          ..onLocalStreamChanged = (stream) {
            if (!mounted) return;
            _localRenderer.srcObject = stream;
            setState(() {});
          }
          ..onError = (m) {
            if (mounted) setState(() => _error = m);
          };
    _peer = peer;
    try {
      await peer.connect();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _onRemotes(List<RemoteSpeaker> remotes) async {
    final activeIds = remotes.map((r) => r.uid).toSet();
    for (final id in _renderers.keys.toList()) {
      if (!activeIds.contains(id)) {
        final r = _renderers.remove(id);
        r?.srcObject = null;
        await r?.dispose();
      }
    }
    for (final r in remotes) {
      var renderer = _renderers[r.uid];
      if (renderer == null) {
        renderer = RTCVideoRenderer();
        await renderer.initialize();
        _renderers[r.uid] = renderer;
      }
      renderer.srcObject = r.stream;
    }
    if (mounted) setState(() => _remotes = remotes);
  }

  void _pttDown(_) {
    _peer?.pushToTalk();
    setState(() => _talking = true);
  }

  void _pttUp([_]) {
    _peer?.releaseToTalk();
    setState(() => _talking = false);
  }

  Future<void> _toggleCamera() async {
    final peer = _peer;
    if (peer == null || _cameraBusy) return;
    setState(() => _cameraBusy = true);
    try {
      if (peer.cameraOn) {
        await peer.disableCamera();
        if (mounted) setState(() => _cameraOn = false);
      } else {
        final s = await Permission.camera.request();
        if (!s.isGranted) {
          if (mounted) setState(() => _error = 'Camera permission denied');
          return;
        }
        await peer.enableCamera();
        if (mounted) setState(() => _cameraOn = peer.cameraOn);
      }
    } finally {
      if (mounted) setState(() => _cameraBusy = false);
    }
  }

  @override
  void dispose() {
    for (final r in _renderers.values) {
      r.srcObject = null;
      r.dispose();
    }
    _renderers.clear();
    _localRenderer.srcObject = null;
    _localRenderer.dispose();
    _peer?.close();
    super.dispose();
  }

  bool _streamHasVideo(MediaStream s) {
    final tracks = s.getVideoTracks();
    return tracks.any((t) => t.enabled);
  }

  @override
  Widget build(BuildContext context) {
    final tiles = <_Tile>[
      _Tile(
        label: '${widget.session.uid} (you)',
        renderer: _localRenderer,
        hasVideo: _cameraOn,
        talking: _talking,
        mirror: true,
      ),
      for (final r in _remotes)
        _Tile(
          label: r.uid,
          renderer: _renderers[r.uid],
          hasVideo:
              _renderers[r.uid]?.srcObject != null && _streamHasVideo(r.stream),
          talking: false,
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text('#${widget.channelSid}'),
        actions: [
          IconButton(
            tooltip: _cameraOn ? 'Turn camera off' : 'Turn camera on',
            onPressed: _cameraBusy ? null : _toggleCamera,
            icon: Icon(_cameraOn ? Icons.videocam : Icons.videocam_off),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Icon(
              _connected ? Icons.wifi : Icons.wifi_off,
              color: _connected ? Colors.green : Colors.red,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_error != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              color: Colors.red.withValues(alpha: 0.1),
              child: Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final cols = constraints.maxWidth > 720 ? 3 : 2;
                return GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    childAspectRatio: 4 / 3,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                  ),
                  itemCount: tiles.length,
                  itemBuilder: (_, i) => _buildTile(tiles[i]),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(24),
            child: GestureDetector(
              onTapDown: _pttDown,
              onTapUp: _pttUp,
              onTapCancel: _pttUp,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 100),
                width: 180,
                height: 180,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _talking ? Colors.red : Colors.blueGrey,
                  boxShadow: [
                    if (_talking)
                      const BoxShadow(
                        color: Colors.red,
                        blurRadius: 24,
                        spreadRadius: 4,
                      ),
                  ],
                ),
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        _talking ? Icons.mic : Icons.mic_none,
                        color: Colors.white,
                        size: 56,
                      ),
                      Text(
                        _talking ? 'TALKING' : 'PUSH TO TALK',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTile(_Tile t) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(8),
        border: t.talking
            ? Border.all(color: Colors.red, width: 3)
            : Border.all(color: Colors.white24, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (t.hasVideo && t.renderer != null)
            RTCVideoView(
              t.renderer!,
              mirror: t.mirror,
              objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
            )
          else ...[
            const Center(
              child: Icon(Icons.person, size: 64, color: Colors.white38),
            ),
            // Keep an invisible video view so the audio sink stays
            // connected for audio-only remotes.
            if (t.renderer != null)
              Offstage(
                offstage: true,
                child: SizedBox(
                  width: 1,
                  height: 1,
                  child: RTCVideoView(t.renderer!),
                ),
              ),
          ],
          Positioned(
            left: 8,
            bottom: 8,
            right: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  Icon(
                    t.talking ? Icons.mic : Icons.mic_none,
                    color: t.talking ? Colors.red : Colors.white70,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      t.label,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Tile {
  final String label;
  final RTCVideoRenderer? renderer;
  final bool hasVideo;
  final bool talking;
  final bool mirror;
  _Tile({
    required this.label,
    required this.renderer,
    required this.hasVideo,
    required this.talking,
    this.mirror = false,
  });
}
