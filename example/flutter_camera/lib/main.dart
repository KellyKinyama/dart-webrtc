// VPX camera demo:
//   - captures the first camera with dart_usermedia (falls back to a
//     synthetic test pattern when no camera / native library is available),
//   - streams frames into a VP8/VP9 encoder,
//   - immediately decodes them, and
//   - shows the decoded frames side by side with the live preview.
//
// Capture, conversion and encode/decode all run in a background isolate
// (see capture_pipeline.dart); this file is UI only.
//
// Tap the codec chip to cycle VP8 (pure Dart, media_codecs) → VP8 (libvpx)
// → VP9 (libvpx); the pipeline is rebuilt on the fly.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'capture_pipeline.dart';
import 'vpx_pipeline.dart';

/// Android CAMERA runtime permission (see MainActivity.kt). Other platforms
/// need no runtime request.
const _permissions = MethodChannel('vpx_camera_demo/permissions');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const VpxCameraApp());
}

class VpxCameraApp extends StatelessWidget {
  const VpxCameraApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'VPX Camera Demo',
        theme: ThemeData(
            useMaterial3: true,
            colorSchemeSeed: Colors.indigo,
            brightness: Brightness.dark),
        home: const _DemoPage(),
      );
}

class _DemoPage extends StatefulWidget {
  const _DemoPage();
  @override
  State<_DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<_DemoPage> {
  final _capture = CapturePipeline();
  final _subs = <StreamSubscription<Object?>>[];
  DemoCodec _codec = DemoCodec.vp8Dart;
  ui.Image? _previewImage;
  ui.Image? _decodedImage;
  PipelineStats _stats = const PipelineStats(
      encodedFrames: 0, decodedFrames: 0, encodedBytes: 0, keyframes: 0);
  String? _source;
  String? _codecError;
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    if (Platform.isAndroid &&
        await _permissions.invokeMethod<bool>('requestCamera') != true) {
      setState(() => _error = 'Camera permission denied.');
      return;
    }

    _subs
      ..add(_capture.preview.listen(
        (img) {
          if (!mounted) return img.dispose();
          final old = _previewImage;
          setState(() => _previewImage = img);
          old?.dispose();
        },
        onError: (Object e) {
          if (mounted) setState(() => _error = '$e');
        },
      ))
      ..add(_capture.decoded.listen((event) {
        final (img, stats) = event;
        if (!mounted) return img.dispose();
        final old = _decodedImage;
        setState(() {
          _decodedImage = img;
          _stats = stats;
        });
        old?.dispose();
      }))
      ..add(_capture.source.listen((s) {
        if (mounted) setState(() => _source = s);
      }))
      ..add(_capture.codecErrors.listen((e) {
        if (mounted) setState(() => _codecError = e);
      }));

    await _capture.start(codec: _codec);
  }

  void _switchCodec() {
    final next = _codec.next;
    final old = _decodedImage;
    setState(() {
      _codec = next;
      _codecError = null;
      _decodedImage = null;
    });
    old?.dispose();
    _capture.switchCodec(next);
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _capture.dispose();
    _previewImage?.dispose();
    _decodedImage?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final codecLabel = _codec.label;
    return Scaffold(
      appBar: AppBar(
        title: const Text('VPX Camera Demo'),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: ActionChip(
              avatar: const Icon(Icons.swap_horiz, size: 18),
              label: Text(codecLabel),
              onPressed: _switchCodec,
            ),
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(_error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.red)),
            ))
          : _previewImage == null
              ? const Center(child: CircularProgressIndicator())
              : LayoutBuilder(
                  builder: (ctx, c) {
                    final wide = c.maxWidth > c.maxHeight;
                    final children = [
                      Expanded(
                        child: _LabeledBox(
                          'Camera${_source == null ? '' : ' — $_source'}',
                          RawImage(image: _previewImage, fit: BoxFit.contain),
                        ),
                      ),
                      Expanded(
                        child: _LabeledBox(
                          'Decoded ($codecLabel)',
                          _codecError != null
                              ? Center(
                                  child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Text(_codecError!,
                                      textAlign: TextAlign.center,
                                      style:
                                          const TextStyle(color: Colors.red)),
                                ))
                              : _decodedImage == null
                                  ? const Center(child: Text('warming up…'))
                                  : RawImage(
                                      image: _decodedImage,
                                      fit: BoxFit.contain),
                        ),
                      ),
                    ];
                    return Column(
                      children: [
                        Expanded(
                            child: wide
                                ? Row(children: children)
                                : Column(children: children)),
                        _StatsBar(
                          stats: _stats,
                          size: _previewImage == null
                              ? null
                              : '${_previewImage!.width}×${_previewImage!.height}',
                        ),
                      ],
                    );
                  },
                ),
    );
  }
}

class _LabeledBox extends StatelessWidget {
  final String label;
  final Widget child;
  const _LabeledBox(this.label, this.child);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(8),
        child: Column(children: [
          Text(label,
              style: Theme.of(context).textTheme.titleMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
          const SizedBox(height: 4),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Container(color: Colors.black, child: child),
            ),
          ),
        ]),
      );
}

class _StatsBar extends StatelessWidget {
  final PipelineStats stats;
  final String? size;
  const _StatsBar({required this.stats, this.size});
  @override
  Widget build(BuildContext context) {
    final kb = (stats.encodedBytes / 1024).toStringAsFixed(1);
    final perFrame = stats.avgBytesPerFrame.toStringAsFixed(0);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: Colors.black54,
      child: Wrap(
        spacing: 16,
        runSpacing: 4,
        children: [
          if (size != null) Text('capture: $size'),
          Text('encoded: ${stats.encodedFrames}'),
          Text('decoded: ${stats.decodedFrames}'),
          Text('keyframes: ${stats.keyframes}'),
          Text('total: $kb KB'),
          Text('avg: $perFrame B/frame'),
        ],
      ),
    );
  }
}
