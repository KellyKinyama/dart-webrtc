import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart' show PreviewFrame;

import '../src/app_settings.dart';
import '../src/whip_publisher.dart';
import 'settings_screen.dart';

/// Android CAMERA + RECORD_AUDIO runtime permissions (MainActivity.kt).
const _permissions = MethodChannel('security_camera_client/permissions');

class BroadcastScreen extends StatefulWidget {
  const BroadcastScreen({super.key, required this.settings});
  final AppSettings settings;

  @override
  State<BroadcastScreen> createState() => _BroadcastScreenState();
}

class _BroadcastScreenState extends State<BroadcastScreen> {
  ui.Image? _preview;
  bool _previewBusy = false;
  WhipPublisher? _pub;
  WhipState _state = WhipState.idle;
  String? _error;
  final List<String> _log = [];

  @override
  void dispose() {
    _pub?.stop();
    _preview?.dispose();
    super.dispose();
  }

  Future<bool> _requestPermissions() async {
    if (!Platform.isAndroid) return true;
    return await _permissions.invokeMethod<bool>('requestCameraAndMic') ??
        false;
  }

  void _onPreview(PreviewFrame f) {
    // Drop frames while the previous one is still being uploaded.
    if (_previewBusy || !mounted) return;
    _previewBusy = true;
    ui.decodeImageFromPixels(f.rgba, f.width, f.height, ui.PixelFormat.rgba8888,
        (img) {
      _previewBusy = false;
      if (!mounted) return img.dispose();
      final old = _preview;
      setState(() => _preview = img);
      old?.dispose();
    });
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
    pub.onPreview = _onPreview;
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
    if (!mounted) return;
    final old = _preview;
    setState(() => _preview = null);
    old?.dispose();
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
                      child: _preview == null
                          ? const Center(
                              child: Icon(
                                Icons.videocam_off,
                                size: 96,
                                color: Colors.white24,
                              ),
                            )
                          : RawImage(image: _preview, fit: BoxFit.cover),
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
