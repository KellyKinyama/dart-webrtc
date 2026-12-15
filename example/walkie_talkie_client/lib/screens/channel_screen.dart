// Single-channel walkie-talkie view: video tile grid for remote
// peers + self-preview, a push-to-talk button for audio, and a
// camera toggle. Remote audio plays through dart_usermedia's AudioPlayer
// inside WalkiePeer; tiles render RGBA frames (decoded VP8 for remotes, the
// camera preview for yourself).

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart'
    show DecodedVideoFrame, PreviewFrame;

import '../src/app_session.dart';
import '../src/signaling.dart';
import '../src/walkie_peer.dart';

/// Android RECORD_AUDIO / CAMERA runtime permissions (MainActivity.kt).
const _permissions = MethodChannel('walkie_talkie_client/permissions');

Future<bool> _request(String permission) async {
  if (!Platform.isAndroid) return true;
  return await _permissions.invokeMethod<bool>('request', permission) ??
      false;
}

/// An RGBA frame from either source.
typedef _Frame = (int width, int height, Uint8List rgba);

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
  final _localFrames = StreamController<_Frame>.broadcast();
  Timer? _talkTicker;

  @override
  void initState() {
    super.initState();
    _connect();
    // Refresh remote talking indicators.
    _talkTicker = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (mounted && _remotes.isNotEmpty) setState(() {});
    });
  }

  Future<void> _connect() async {
    if (!await _request('microphone')) {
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
            iceServers: const ['stun:stun.l.google.com:19302'],
          )
          ..onConnectionStateChanged = (c) {
            if (mounted) setState(() => _connected = c);
          }
          ..onRemotesChanged = (remotes) {
            if (mounted) setState(() => _remotes = remotes);
          }
          ..onLocalPreview = (PreviewFrame f) {
            if (!_localFrames.isClosed) {
              _localFrames.add((f.width, f.height, f.rgba));
            }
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
        if (!await _request('camera')) {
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
    _talkTicker?.cancel();
    _peer?.close();
    _localFrames.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tiles = <_Tile>[
      _Tile(
        label: '${widget.session.uid} (you)',
        frames: _cameraOn ? _localFrames.stream : null,
        talking: _talking,
        mirror: true,
      ),
      for (final r in _remotes)
        _Tile(
          label: r.uid,
          frames: r.hasVideo
              ? r.video?.map<_Frame>(
                  (DecodedVideoFrame f) => (f.width, f.height, f.rgba))
              : null,
          talking: r.talking,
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
          if (t.frames != null)
            _FrameView(
              key: ValueKey(t.frames),
              frames: t.frames!,
              mirror: t.mirror,
            )
          else
            const Center(
              child: Icon(Icons.person, size: 64, color: Colors.white38),
            ),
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
  final Stream<_Frame>? frames;
  final bool talking;
  final bool mirror;
  _Tile({
    required this.label,
    required this.frames,
    required this.talking,
    this.mirror = false,
  });
}

/// Renders the latest RGBA frame of [frames], dropping frames while the
/// previous one is still being uploaded to the GPU.
class _FrameView extends StatefulWidget {
  const _FrameView({super.key, required this.frames, this.mirror = false});
  final Stream<_Frame> frames;
  final bool mirror;

  @override
  State<_FrameView> createState() => _FrameViewState();
}

class _FrameViewState extends State<_FrameView> {
  StreamSubscription<_Frame>? _sub;
  ui.Image? _image;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _sub = widget.frames.listen((f) {
      if (_busy) return;
      _busy = true;
      final (w, h, rgba) = f;
      ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, (img) {
        _busy = false;
        if (!mounted) return img.dispose();
        final old = _image;
        setState(() => _image = img);
        old?.dispose();
      });
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final img = _image;
    if (img == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    final view = RawImage(image: img, fit: BoxFit.cover);
    return widget.mirror
        ? Transform.flip(flipX: true, child: view)
        : view;
  }
}
