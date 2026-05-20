import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

import '../src/app_settings.dart';
import '../src/whip_publisher.dart';
import 'settings_screen.dart';

class BroadcastScreen extends StatefulWidget {
  const BroadcastScreen({super.key, required this.settings});
  final AppSettings settings;

  @override
  State<BroadcastScreen> createState() => _BroadcastScreenState();
}

class _BroadcastScreenState extends State<BroadcastScreen> {
  final RTCVideoRenderer _renderer = RTCVideoRenderer();
  WhipPublisher? _pub;
  WhipState _state = WhipState.idle;
  String? _error;
  final List<String> _log = [];

  @override
  void initState() {
    super.initState();
    _renderer.initialize();
  }

  @override
  void dispose() {
    _renderer.srcObject = null;
    _renderer.dispose();
    _pub?.stop();
    super.dispose();
  }

  Future<bool> _requestPermissions() async {
    final res = await [Permission.camera, Permission.microphone].request();
    return res.values.every((s) => s.isGranted);
  }

  Future<void> _start() async {
    final ok = await _requestPermissions();
    if (!ok) {
      setState(() => _error = 'Camera or microphone permission denied');
      return;
    }
    setState(() {
      _error = null;
      _log.clear();
    });
    final pub = WhipPublisher(
      whipUri: widget.settings.whipUri,
      token: widget.settings.token,
      captureWidth: widget.settings.captureWidth,
      captureHeight: widget.settings.captureHeight,
      captureFps: widget.settings.captureFps,
    );
    pub.onStateChanged = (s) {
      if (!mounted) return;
      setState(() => _state = s);
    };
    pub.onLocalStream = (s) {
      if (!mounted) return;
      setState(() => _renderer.srcObject = s);
    };
    pub.onLog = (line) {
      if (!mounted) return;
      setState(() {
        _log.add(line);
        if (_log.length > 50) _log.removeAt(0);
      });
    };
    _pub = pub;
    try {
      await pub.start();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    }
  }

  Future<void> _stop() async {
    await _pub?.stop();
    _pub = null;
    if (mounted) setState(() => _renderer.srcObject = null);
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SettingsScreen(settings: widget.settings),
      ),
    );
  }

  Color get _statusColor => switch (_state) {
    WhipState.live => Colors.red,
    WhipState.connecting => Colors.amber,
    WhipState.error => Colors.deepOrange,
    WhipState.stopping => Colors.grey,
    WhipState.idle => Colors.grey,
  };

  String get _statusLabel => switch (_state) {
    WhipState.live => 'LIVE',
    WhipState.connecting => 'CONNECTING',
    WhipState.error => 'ERROR',
    WhipState.stopping => 'STOPPING',
    WhipState.idle => 'OFFLINE',
  };

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final live = _state == WhipState.live;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.cameraName),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: live ? null : _openSettings,
            tooltip: 'Settings',
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Container(
                color: Colors.black,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: _renderer.srcObject == null
                          ? const Center(
                              child: Icon(
                                Icons.videocam_off,
                                size: 96,
                                color: Colors.white24,
                              ),
                            )
                          : RTCVideoView(
                              _renderer,
                              objectFit: RTCVideoViewObjectFit
                                  .RTCVideoViewObjectFitCover,
                              mirror: false,
                            ),
                    ),
                    Positioned(
                      top: 12,
                      left: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: _statusColor.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 10,
                              height: 10,
                              decoration: const BoxDecoration(
                                color: Colors.white,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _statusLabel,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 1.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_error != null)
              Container(
                width: double.infinity,
                color: Colors.red.shade900,
                padding: const EdgeInsets.all(8),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: live
                            ? Colors.grey.shade700
                            : Colors.red,
                        padding: const EdgeInsets.symmetric(vertical: 18),
                      ),
                      onPressed:
                          _state == WhipState.connecting ||
                              _state == WhipState.stopping
                          ? null
                          : (live ? _stop : _start),
                      icon: Icon(
                        live ? Icons.stop_circle : Icons.fiber_manual_record,
                      ),
                      label: Text(
                        live ? 'STOP BROADCAST' : 'START BROADCAST',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 1.2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (_log.isNotEmpty)
              Container(
                height: 96,
                width: double.infinity,
                color: Colors.black,
                padding: const EdgeInsets.all(8),
                child: SingleChildScrollView(
                  reverse: true,
                  child: Text(
                    _log.join('\n'),
                    style: const TextStyle(
                      color: Colors.greenAccent,
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
