import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/codecs/vpx/ivf.dart';
import 'package:pure_dart_webrtc/src/codecs/vpx/vpx_codec_kind.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';

import 'recording_store.dart';
import 'vp8_reassembler.dart';

/// Pure-Dart WHIP ingest server. Each accepted `POST /whip` opens a
/// new VP8 IVF recording in [outDir]; closing the session (DELETE or
/// peer connection failure) closes the file. Recordings can be listed
/// via `GET /recordings` and downloaded via `GET /recordings/<file>`.
class WhipRecorderServer {
  WhipRecorderServer({
    required this.ip,
    required this.rtpBase,
    required this.outDir,
    this.token = '',
    this.maxPublishers = 16,
  });

  final InternetAddress ip;
  final int rtpBase;
  final Directory outDir;
  final String token;
  final int maxPublishers;

  int _nextPort = 0;
  final _publishers = <String, _Publisher>{};

  /// Returns true if [request] satisfies `Authorization: Bearer <token>`
  /// (or if [token] is empty, in which case auth is disabled).
  bool _authorized(HttpRequest req) {
    if (token.isEmpty) return true;
    final h = req.headers.value(HttpHeaders.authorizationHeader);
    if (h == null) return false;
    if (!h.toLowerCase().startsWith('bearer ')) return false;
    return h.substring(7).trim() == token;
  }

  void _cors(HttpResponse r) {
    r.headers.set('Access-Control-Allow-Origin', '*');
    r.headers.set('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
    r.headers.set('Access-Control-Allow-Headers',
        'Content-Type, Authorization, If-Match');
    r.headers.set('Access-Control-Expose-Headers', 'Location, ETag');
  }

  Future<void> _writeText(HttpResponse r, int status, String body,
      {String contentType = 'text/plain; charset=utf-8'}) async {
    _cors(r);
    r.statusCode = status;
    r.headers.set(HttpHeaders.contentTypeHeader, contentType);
    r.write(body);
    await r.close();
  }

  /// Dispatch a single HTTP request.
  Future<void> handle(HttpRequest req) async {
    final method = req.method;
    final path = req.uri.path;
    if (method == 'OPTIONS') {
      _cors(req.response);
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }
    if (method == 'GET' && (path == '/' || path == '/index.html')) {
      await _writeText(req.response, 200, _statusHtml(),
          contentType: 'text/html; charset=utf-8');
      return;
    }
    if (method == 'GET' && path == '/healthz') {
      await _writeText(req.response, 200, 'ok\n');
      return;
    }
    if (method == 'POST' && path == '/whip') {
      await _onWhip(req);
      return;
    }
    if (method == 'DELETE' && path.startsWith('/resource/')) {
      await _onDelete(req, path.substring('/resource/'.length));
      return;
    }
    if (method == 'GET' && path == '/recordings') {
      await _onListRecordings(req);
      return;
    }
    if (method == 'GET' && path.startsWith('/recordings/')) {
      await _onDownloadRecording(req, path.substring('/recordings/'.length));
      return;
    }
    await _writeText(req.response, 404, 'not found\n');
  }

  Future<void> _onWhip(HttpRequest req) async {
    if (!_authorized(req)) {
      await _writeText(req.response, 401, 'unauthorized\n');
      return;
    }
    if (_publishers.length >= maxPublishers) {
      await _writeText(req.response, 503, 'too many publishers\n');
      return;
    }
    final offer = await utf8.decoder.bind(req).join();
    if (offer.isEmpty) {
      await _writeText(req.response, 400, 'empty offer\n');
      return;
    }
    final rawName = req.uri.queryParameters['name'] ?? 'camera';
    final camera = sanitizeCameraName(rawName);
    final startedAt = DateTime.now();
    final filename = recordingFilename(camera, startedAt);
    final file = File('${outDir.path}/$filename');

    final port = rtpBase + _nextPort++;
    final pc = RTCPeerConnection(RTCConfiguration(
      defaultVideoCodecs: [Vp8Codec()],
    ));

    final id = _newId();
    final pub = _Publisher(
      id: id,
      pc: pc,
      camera: camera,
      filename: filename,
      startedAt: startedAt,
      file: file,
    );

    pc.onTrack = (e) {
      if (e.track.kind != MediaKind.video) return;
      e.receiver.onRtp.listen(pub.onRtp);
    };
    pc.onConnectionStateChange = (s) {
      if (s == RTCPeerConnectionState.failed ||
          s == RTCPeerConnectionState.closed ||
          s == RTCPeerConnectionState.disconnected) {
        _teardown(id);
      }
    };

    await pc.bind(ip, port, announceAddress: ip);

    final cands = <RTCIceCandidate>[];
    final gathered = Completer<void>();
    pc.onIceCandidate = (c) {
      if (c == null) {
        if (!gathered.isCompleted) gathered.complete();
        return;
      }
      cands.add(c);
    };

    await pc.setRemoteDescription(
      RTCSessionDescription(RTCSdpType.offer, offer),
    );
    final ans = await pc.createAnswer();
    await pc.setLocalDescription(ans);
    await gathered.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    final ansSdp = _injectCandidates(ans.sdp, cands);

    _publishers[id] = pub;

    _cors(req.response);
    req.response.statusCode = HttpStatus.created;
    req.response.headers.contentType = ContentType('application', 'sdp');
    req.response.headers.set('Location', '/resource/$id');
    req.response.write(ansSdp);
    await req.response.close();
    stdout.writeln('[whip_recorder] +$id camera=$camera file=$filename '
        'UDP=$port');
  }

  Future<void> _onDelete(HttpRequest req, String id) async {
    if (!_authorized(req)) {
      await _writeText(req.response, 401, 'unauthorized\n');
      return;
    }
    if (!_publishers.containsKey(id)) {
      await _writeText(req.response, 404, 'no such resource\n');
      return;
    }
    await _teardown(id);
    _cors(req.response);
    req.response.statusCode = HttpStatus.ok;
    await req.response.close();
  }

  Future<void> _teardown(String id) async {
    final pub = _publishers.remove(id);
    if (pub == null) return;
    try {
      pub.pc.close();
    } catch (_) {}
    await pub.close();
    stdout.writeln('[whip_recorder] -$id camera=${pub.camera} '
        'frames=${pub.framesWritten}');
  }

  Future<void> _onListRecordings(HttpRequest req) async {
    if (!_authorized(req)) {
      await _writeText(req.response, 401, 'unauthorized\n');
      return;
    }
    final items = listRecordings(outDir);
    await _writeText(req.response, 200, encodeRecordingList(items),
        contentType: 'application/json; charset=utf-8');
  }

  Future<void> _onDownloadRecording(HttpRequest req, String name) async {
    if (!_authorized(req)) {
      await _writeText(req.response, 401, 'unauthorized\n');
      return;
    }
    if (!isSafeRecordingName(name)) {
      await _writeText(req.response, 400, 'bad recording name\n');
      return;
    }
    final f = File('${outDir.path}/$name');
    if (!f.existsSync()) {
      await _writeText(req.response, 404, 'not found\n');
      return;
    }
    _cors(req.response);
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType =
        ContentType('application', 'octet-stream');
    req.response.headers.set('Content-Length', f.lengthSync().toString());
    req.response.headers.set(
        'Content-Disposition', 'attachment; filename="$name"');
    await f.openRead().pipe(req.response);
  }

  /// Stop accepting traffic and close every open recording.
  Future<void> shutdown() async {
    for (final id in _publishers.keys.toList()) {
      await _teardown(id);
    }
  }

  String _newId() {
    final b = Random.secure();
    return List.generate(16, (_) => b.nextInt(16).toRadixString(16)).join();
  }

  String _statusHtml() {
    final rows = _publishers.values
        .map((p) => '<tr><td>${p.id}</td><td>${p.camera}</td>'
            '<td>${p.framesWritten}</td><td>${p.filename}</td></tr>')
        .join();
    return '''<!doctype html><meta charset="utf-8"><title>whip_recorder</title>
<style>body{font:14px sans-serif;background:#111;color:#eee;margin:1em}
table{border-collapse:collapse;width:100%}td,th{padding:.3em .6em;
border-bottom:1px solid #333;text-align:left}</style>
<h2>whip_recorder</h2>
<p>active publishers: ${_publishers.length}</p>
<table><tr><th>id</th><th>camera</th><th>frames</th><th>file</th></tr>$rows</table>
<p><a href="/recordings" style="color:#9cf">/recordings (JSON)</a></p>''';
  }
}

class _Publisher {
  _Publisher({
    required this.id,
    required this.pc,
    required this.camera,
    required this.filename,
    required this.startedAt,
    required this.file,
  });

  final String id;
  final RTCPeerConnection pc;
  final String camera;
  final String filename;
  final DateTime startedAt;
  final File file;
  final Vp8Reassembler _reasm = Vp8Reassembler();

  IvfWriter? _ivf;
  IOSink? _pendingSink; // open before we know w/h
  int framesWritten = 0;
  int _pts = 0;

  /// Called from `Receiver.onRtp` with each raw RTP packet.
  void onRtp(Uint8List rtp) {
    final frame = _reasm.feed(rtp);
    if (frame == null) return;
    if (_ivf == null) {
      final kf = Vp8KeyframeHeader.tryParse(frame);
      if (kf == null) {
        // Drop until we see a keyframe so the IVF header has real
        // dimensions and players don't trip over a garbled prefix.
        return;
      }
      _ivf = IvfWriter.toFile(file,
          codec: VpxCodec.vp8, width: kf.width, height: kf.height, fps: 30);
    }
    _ivf!.writeFrame(frame, _pts);
    _pts += 1;
    framesWritten += 1;
  }

  Future<void> close() async {
    try {
      await _ivf?.close();
    } catch (_) {}
    try {
      await _pendingSink?.close();
    } catch (_) {}
  }
}

String _injectCandidates(String sdp, List<RTCIceCandidate> cands) {
  if (cands.isEmpty) return sdp;
  final lines = sdp.split(RegExp(r'\r?\n'));
  final out = <String>[];
  bool inMedia = false;
  bool injected = false;
  for (final line in lines) {
    if (line.startsWith('m=')) {
      if (inMedia && !injected) {
        for (final c in cands) {
          out.add('a=${c.candidate}');
        }
        out.add('a=end-of-candidates');
        injected = true;
      }
      inMedia = true;
      injected = false;
      out.add(line);
      continue;
    }
    out.add(line);
  }
  if (inMedia && !injected) {
    for (final c in cands) {
      out.add('a=${c.candidate}');
    }
    out.add('a=end-of-candidates');
  }
  return out.join('\r\n');
}
