// Builders that produce WebRTC offer / answer session maps in the
// `sdp_transform` shape. Use `writeSdp(map)` to serialize.

import 'sdp_codec.dart';
import 'sdp_session.dart';

/// One ICE candidate in `a=candidate:...`.
class IceCandidate {
  final String foundation;
  final int component; // 1 = RTP, 2 = RTCP (unused with rtcp-mux)
  final String transport; // 'udp' / 'tcp'
  final int priority;
  final String address;
  final int port;
  final String type; // 'host' / 'srflx' / 'relay'

  const IceCandidate({
    required this.foundation,
    this.component = 1,
    this.transport = 'udp',
    this.priority = 2113937151,
    required this.address,
    required this.port,
    this.type = 'host',
  });

  Map<String, dynamic> toMap() => {
        'foundation': foundation,
        'component': component,
        'transport': transport,
        'priority': priority,
        'ip': address,
        'port': port,
        'type': type,
      };
}

/// DTLS setup attribute (`a=setup:`).
enum DtlsSetup { actpass, active, passive }

extension on DtlsSetup {
  String get attr => name;
}

/// Identity material the server contributes to every media section.
class IceDtlsParams {
  final String iceUfrag;
  final String icePwd;

  /// Hex fingerprint with `:` separators.
  final String fingerprintHash;
  final String fingerprintAlg; // e.g. 'sha-256'

  const IceDtlsParams({
    required this.iceUfrag,
    required this.icePwd,
    required this.fingerprintHash,
    this.fingerprintAlg = 'sha-256',
  });
}

/// Identity of the local sender in one m-section: emitted as `a=msid` and
/// `a=ssrc` (`cname`, `msid`) lines.
class SdpSenderInfo {
  final int ssrc;
  final String cname;

  /// `msid` stream id; defaults to the builder's session-wide stream id.
  final String? streamId;

  /// `msid` track id; a random id is used when null.
  final String? trackId;

  const SdpSenderInfo({
    required this.ssrc,
    required this.cname,
    this.streamId,
    this.trackId,
  });
}

void _applySender(Map<String, dynamic> m, SdpSenderInfo s, String msid) {
  m['msid'] = msid;
  m['ssrcs'] = [
    {'id': s.ssrc, 'attribute': 'cname', 'value': s.cname},
    {'id': s.ssrc, 'attribute': 'msid', 'value': msid},
  ];
}

/// Builds a complete WebRTC offer.
class SdpOfferBuilder {
  final IceDtlsParams identity;
  final List<IceCandidate> candidates;
  final String streamId;
  final String sessionId;

  /// When true, emits `a=ice-lite` at session level. Browsers treat the
  /// remote agent as ICE-lite and won't expect connectivity checks from
  /// us. Defaults to true since this codebase only acts as a server.
  final bool iceLite;

  /// RTP header extensions to advertise on every media section. Use the
  /// well-known URIs on [SdpRtpExtension] for the WebRTC defaults
  /// (transport-cc, abs-send-time, sdes:mid).
  final List<SdpRtpExtension> extensions;

  final List<Map<String, dynamic>> _media = [];

  SdpOfferBuilder({
    required this.identity,
    this.candidates = const [],
    String? streamId,
    String? sessionId,
    this.iceLite = true,
    this.extensions = const [],
  })  : streamId = streamId ?? _newId(),
        sessionId = sessionId ?? _newSessionId();

  /// Add a video section. [sender] adds the local sender's msid / SSRC.
  void addVideo({
    required String mid,
    required List<SdpCodec> codecs,
    SdpDirection direction = SdpDirection.sendrecv,
    DtlsSetup setup = DtlsSetup.actpass,
    String? trackId,
    SdpSenderInfo? sender,
    List<SdpRtpExtension>? extensions,
  }) {
    if (codecs.isEmpty) {
      throw ArgumentError('addVideo requires at least one codec');
    }
    final m = _newMedia(
        'video', mid, direction, setup, trackId, sender, extensions);
    for (final c in codecs) {
      c.applyTo(m);
    }
    _media.add(m);
  }

  /// Add an audio section. [sender] adds the local sender's msid / SSRC.
  void addAudio({
    required String mid,
    required List<SdpCodec> codecs,
    SdpDirection direction = SdpDirection.sendrecv,
    DtlsSetup setup = DtlsSetup.actpass,
    String? trackId,
    SdpSenderInfo? sender,
    List<SdpRtpExtension>? extensions,
  }) {
    if (codecs.isEmpty) {
      throw ArgumentError('addAudio requires at least one codec');
    }
    final m = _newMedia(
        'audio', mid, direction, setup, trackId, sender, extensions);
    for (final c in codecs) {
      c.applyTo(m);
    }
    _media.add(m);
  }

  Map<String, dynamic> _newMedia(String type, String mid, SdpDirection dir,
      DtlsSetup setup, String? trackId, SdpSenderInfo? sender,
      [List<SdpRtpExtension>? sectionExtensions]) {
    final tid = sender?.trackId ?? trackId ?? _newId();
    final m = <String, dynamic>{
      'type': type,
      'port': 9,
      'protocol': 'UDP/TLS/RTP/SAVPF',
      'payloads': '',
      'connection': {'version': 4, 'ip': '0.0.0.0'},
      'rtcp': {'port': 9, 'netType': 'IN', 'ipVer': 4, 'address': '0.0.0.0'},
      'iceUfrag': identity.iceUfrag,
      'icePwd': identity.icePwd,
      'iceOptions': 'trickle',
      'fingerprint': {
        'type': identity.fingerprintAlg,
        'hash': identity.fingerprintHash,
      },
      'setup': setup.attr,
      'mid': mid,
      'direction': dir.attr,
      'rtcpMux': 'rtcp-mux',
      'rtcpRsize': 'rtcp-rsize',
      'msid': '$streamId $tid',
      'candidates': candidates.map((c) => c.toMap()).toList(),
    };
    for (final ext in sectionExtensions ?? extensions) {
      ext.applyTo(m);
    }
    if (sender != null) {
      _applySender(m, sender, '${sender.streamId ?? streamId} $tid');
    }
    return m;
  }

  /// Produce the final session map.
  Map<String, dynamic> build() {
    final mids = _media
        .map((m) => m['mid']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();

    return <String, dynamic>{
      'version': 0,
      'origin': {
        'username': '-',
        'sessionId': sessionId,
        'sessionVersion': 2,
        'netType': 'IN',
        'ipVer': 4,
        'address': '127.0.0.1',
      },
      'name': '-',
      'timing': {'start': 0, 'stop': 0},
      if (iceLite) 'icelite': 'ice-lite',
      if (mids.isNotEmpty)
        'groups': [
          {'type': 'BUNDLE', 'mids': mids.join(' ')},
        ],
      // Marker consumed by `writeSdp` (sdp_transform 0.3.2 has no formatter
      // for `a=extmap-allow-mixed`).
      'extmapAllowMixed': true,
      'msidSemantic': {'semantic': 'WMS', 'token': streamId},
      'media': _media,
    };
  }

  /// Convenience: build and serialize in one call.
  String toSdp() => writeSdp(build());
}

/// Builds an answer SDP that mirrors a remote offer.
///
/// For each section in the offer this picks **one** payload type whose
/// rtpmap matches the first compatible entry in [supportedCodecs]. Sections
/// with no compatible codec are echoed back with `port=0`, signalling
/// rejection per RFC 3264.
class SdpAnswerBuilder {
  final Map<String, dynamic> offer;
  final IceDtlsParams identity;
  final List<IceCandidate> candidates;

  /// Codecs this endpoint accepts. Order is preference.
  final List<SdpCodec> supportedCodecs;

  /// Per-section overrides of [supportedCodecs], keyed by `mid` (used for
  /// `RTCRtpTransceiver.setCodecPreferences`).
  final Map<String, List<SdpCodec>> codecsForMid;

  /// Per-media-kind (`audio` / `video`) overrides of [supportedExtensions].
  final Map<String, Set<String>> extensionsForKind;

  /// Mirror offered `a=rid … send` / `a=simulcast:send` as `recv`.
  final bool acceptSimulcast;

  /// Local senders keyed by `mid`; advertised only in sections whose
  /// answered direction includes sending.
  final Map<String, SdpSenderInfo> sendersForMid;

  final String streamId;
  final String sessionId;

  /// Emit `a=ice-lite` at session level. Default true; this codebase only
  /// acts as the server side of a WebRTC session.
  final bool iceLite;

  /// DTLS role to advertise. Defaults to [DtlsSetup.passive] because the
  /// underlying `DtlsSession` only implements the server side of the
  /// handshake. Override only if the offer pinned `setup:passive`.
  final DtlsSetup dtlsRole;

  /// Allowlist of RTP header extension URIs that we'll echo back in the
  /// answer (using the IDs the offer chose). Defaults to the WebRTC set:
  /// sdes:mid, abs-send-time, transport-cc.
  final Set<String> supportedExtensions;

  /// When true, RTX entries (`rtx/90000`) in the offer are echoed back
  /// with their `apt=` mapping intact, provided the primary PT was
  /// accepted. Browsers need this to perform NACK retransmissions.
  final bool acceptRtx;

  SdpAnswerBuilder({
    required this.offer,
    required this.identity,
    required this.supportedCodecs,
    this.codecsForMid = const {},
    this.sendersForMid = const {},
    this.extensionsForKind = const {},
    this.acceptSimulcast = false,
    this.candidates = const [],
    String? streamId,
    String? sessionId,
    this.iceLite = true,
    this.dtlsRole = DtlsSetup.passive,
    Set<String>? supportedExtensions,
    this.acceptRtx = true,
  })  : streamId = streamId ?? _newId(),
        sessionId = sessionId ?? _newSessionId(),
        supportedExtensions = supportedExtensions ??
            const {
              SdpRtpExtension.midUri,
              SdpRtpExtension.absSendTimeUri,
              SdpRtpExtension.transportCcUri,
            };

  Map<String, dynamic> build() {
    final answeredMids = <String>[];
    final answerMedia = <Map<String, dynamic>>[];

    for (final om in offer.mediaList) {
      final picked = _pickCodec(om);
      if (picked == null) {
        answerMedia.add(<String, dynamic>{
          'type': om['type'],
          'port': 0,
          'protocol': om['protocol'] ?? 'UDP/TLS/RTP/SAVPF',
          'payloads': om['payloads']?.toString().split(' ').first ?? '0',
          if (om['mid'] != null) 'mid': om['mid'],
        });
        continue;
      }
      final mid = om['mid']?.toString() ?? '0';
      answeredMids.add(mid);
      final am = <String, dynamic>{
        'type': om['type'],
        'port': 9,
        'protocol': om['protocol'] ?? 'UDP/TLS/RTP/SAVPF',
        'payloads': '',
        'connection': {'version': 4, 'ip': '0.0.0.0'},
        'rtcp': {'port': 9, 'netType': 'IN', 'ipVer': 4, 'address': '0.0.0.0'},
        'iceUfrag': identity.iceUfrag,
        'icePwd': identity.icePwd,
        'iceOptions': 'trickle',
        'fingerprint': {
          'type': identity.fingerprintAlg,
          'hash': identity.fingerprintHash,
        },
        'setup': _answerSetupFor(om).attr,
        'mid': mid,
        'direction': _mirrorDirection(om).attr,
        'rtcpMux': 'rtcp-mux',
        'rtcpRsize': 'rtcp-rsize',
        'msid': '$streamId ${_newId()}',
        'candidates': candidates.map((c) => c.toMap()).toList(),
      };
      picked.applyTo(am);

      final dir = _mirrorDirection(om);
      if (acceptSimulcast) _mirrorSimulcast(om, am);
      final sender = sendersForMid[mid];
      if (sender != null &&
          (dir == SdpDirection.sendrecv || dir == SdpDirection.sendonly)) {
        _applySender(am, sender,
            '${sender.streamId ?? streamId} ${sender.trackId ?? _newId()}');
      }

      // Echo RTX entry for the picked primary, if the offer carried one.
      if (acceptRtx) {
        final rtxPt = _findRtxFor(om, picked.payloadType);
        if (rtxPt != null) {
          RtxCodec(payloadType: rtxPt, apt: picked.payloadType).applyTo(am);
        }
      }

      // Mirror header extensions whose URIs are on our allowlist, keeping
      // the offerer's IDs (BUNDLE requires identical IDs across sections).
      final offeredExt = (om['ext'] as List?)?.cast<Map>() ?? const [];
      final allowed =
          extensionsForKind[om['type']?.toString()] ?? supportedExtensions;
      for (final e in offeredExt) {
        final uri = e['uri']?.toString();
        final id = e['value'];
        if (uri == null || id is! int) continue;
        if (!allowed.contains(uri)) continue;
        SdpRtpExtension(id: id, uri: uri).applyTo(am);
      }

      answerMedia.add(am);
    }

    return <String, dynamic>{
      'version': 0,
      'origin': {
        'username': '-',
        'sessionId': sessionId,
        'sessionVersion': 2,
        'netType': 'IN',
        'ipVer': 4,
        'address': '127.0.0.1',
      },
      'name': '-',
      'timing': {'start': 0, 'stop': 0},
      if (iceLite) 'icelite': 'ice-lite',
      if (answeredMids.isNotEmpty)
        'groups': [
          {'type': 'BUNDLE', 'mids': answeredMids.join(' ')},
        ],
      'extmapAllowMixed': true,
      'msidSemantic': {'semantic': 'WMS', 'token': streamId},
      'media': answerMedia,
    };
  }

  /// Convenience: build and serialize in one call.
  String toSdp() => writeSdp(build());

  /// Answer the offer's send-side RIDs / simulcast list as recv.
  static void _mirrorSimulcast(
      Map<String, dynamic> om, Map<String, dynamic> am) {
    final rids = [
      for (final r in (om['rids'] as List? ?? const []).cast<Map>())
        if (r['direction'] == 'send') {'id': r['id'], 'direction': 'recv'},
    ];
    if (rids.isEmpty) return;
    am['rids'] = rids;
    final sc = om['simulcast'] as Map?;
    if (sc == null) return;
    final list = sc['dir1'] == 'send'
        ? sc['list1']
        : (sc['dir2'] == 'send' ? sc['list2'] : null);
    if (list != null) am['simulcast'] = {'dir1': 'recv', 'list1': list};
  }

  SdpCodec? _pickCodec(Map<String, dynamic> om) {
    final candidates =
        codecsForMid[om['mid']?.toString()] ?? supportedCodecs;
    for (final cand in candidates) {
      for (final pt in om.payloadTypeList) {
        final r = om.rtpmapFor(pt);
        if (r == null) continue;
        final codec = (r['codec'] as String? ?? '').toUpperCase();
        final rate = r['rate'] is int
            ? r['rate'] as int
            : int.tryParse('${r['rate']}') ?? 0;
        if (codec != cand.name.toUpperCase() || rate != cand.clockRate) {
          continue;
        }
        // An absent channel count means 1 (RFC 4566 §6).
        final offeredChannels = int.tryParse('${r['encoding'] ?? 1}') ?? 1;
        if (offeredChannels != (cand.channels ?? 1)) continue;
        if (!cand.matchesFmtp(_fmtpFor(om, pt))) continue;
        // Reuse the offer's PT so PT mappings stay aligned.
        return cand.withPayloadType(pt);
      }
    }
    return null;
  }

  static String? _fmtpFor(Map<String, dynamic> om, int pt) {
    final fmtps = (om['fmtp'] as List?)?.cast<Map>() ?? const [];
    for (final f in fmtps) {
      if (f['payload'] == pt) return f['config']?.toString();
    }
    return null;
  }

  /// Find the RTX payload type whose `apt=<primaryPt>` matches [primaryPt],
  /// or null if the offer didn't pair one.
  int? _findRtxFor(Map<String, dynamic> om, int primaryPt) {
    for (final pt in om.payloadTypeList) {
      final r = om.rtpmapFor(pt);
      if (r == null) continue;
      final codec = (r['codec'] as String? ?? '').toUpperCase();
      if (codec != 'RTX') continue;
      final fmtps = (om['fmtp'] as List?)?.cast<Map>() ?? const [];
      for (final f in fmtps) {
        if (f['payload'] != pt) continue;
        final cfg = f['config']?.toString() ?? '';
        for (final part in cfg.split(';')) {
          final kv = part.trim().split('=');
          if (kv.length == 2 && kv[0] == 'apt' && kv[1] == '$primaryPt') {
            return pt;
          }
        }
      }
    }
    return null;
  }

  DtlsSetup _answerSetupFor(Map<String, dynamic> om) {
    final s = om['setup'];
    // Honour our hardcoded role: this codebase only implements the DTLS
    // server side, so pick `passive` whenever the offer leaves it open.
    if (s == 'actpass' || s == null) return dtlsRole;
    if (s == 'active') return DtlsSetup.passive;
    if (s == 'passive') return DtlsSetup.active; // we'd be the client
    return dtlsRole;
  }

  SdpDirection _mirrorDirection(Map<String, dynamic> om) {
    final d = om['direction'];
    if (d == 'sendonly') return SdpDirection.recvonly;
    if (d == 'recvonly') return SdpDirection.sendonly;
    if (d == 'inactive') return SdpDirection.inactive;
    return SdpDirection.sendrecv;
  }
}

String _newId() {
  final sb = StringBuffer();
  for (var i = 0; i < 16; i++) {
    sb.write(_rand.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

String _newSessionId() {
  final n = _rand.nextInt(0x7fffffff);
  return '${DateTime.now().microsecondsSinceEpoch}$n';
}

final _rand = _SeededRandom();

/// Tiny xorshift PRNG to avoid `Random.secure()` (which can throw on some
/// embedded VMs without a CSPRNG).
class _SeededRandom {
  int _state = DateTime.now().microsecondsSinceEpoch ^ 0xdeadbeef;
  int nextInt(int max) {
    _state ^= _state << 13;
    _state ^= _state >> 7;
    _state ^= _state << 17;
    _state &= 0x7fffffffffffffff;
    return _state % max;
  }
}
