import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:media_termination/media_termination.dart';

import 'events.dart';
import 'pcap.dart';
import 'sdp.dart';
import 'udp_send_queue.dart';

/// A request the engine refuses: [status] is the HTTP status the control
/// server answers with, [message] goes in its `{"error": ...}` body.
final class MediaProxyException implements Exception {
  const MediaProxyException(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => 'MediaProxyException($status): $message';
}

/// Options of an offer or answer (`flags` in the REST body).
final class OfferAnswerFlags {
  const OfferAnswerFlags({
    this.replaceOrigin = true,
    this.replaceSessionConnection = true,
    this.iceLite = false,
    this.rtcpMux,
    this.transportProtocol,
    this.addressFamily,
    this.label,
  });

  factory OfferAnswerFlags.fromJson(Map<String, Object?>? j) {
    if (j == null) return const OfferAnswerFlags();
    T? field<T>(String name) {
      final v = j[name];
      if (v == null || v is T) return v as T?;
      throw FormatException('flags.$name has the wrong type');
    }

    return OfferAnswerFlags(
      replaceOrigin: field<bool>('replaceOrigin') ?? true,
      replaceSessionConnection: field<bool>('replaceSessionConnection') ?? true,
      iceLite: field<bool>('iceLite') ?? false,
      rtcpMux: field<bool>('rtcpMux'),
      transportProtocol: field<String>('transportProtocol'),
      addressFamily: field<String>('addressFamily'),
      label: field<String>('label'),
    );
  }

  /// Put the anchor's address in `o=` (else the sender's stays there).
  final bool replaceOrigin;

  /// Put the anchor's address in the session-level `c=`. Media-level
  /// `c=` lines always name the anchor.
  final bool replaceSessionConnection;

  /// Offer ICE-lite (RFC 8445 §2.5) to the side that gets this SDP: the
  /// anchor's credentials and host candidates, and answers to its
  /// connectivity checks. Sides whose own SDP has ICE get it anyway.
  final bool iceLite;

  /// Offer `a=rtcp-mux` to the side that gets this SDP; the anchor joins
  /// or splits RTCP as each side needs.
  final bool? rtcpMux;

  /// The protocol the side that gets an offer should use. The anchor
  /// converts between plain RTP (`RTP/AVP`, `RTP/AVPF`), SDES-SRTP
  /// (`RTP/SAVP`, `RTP/SAVPF`) and DTLS-SRTP (`UDP/TLS/RTP/SAVP`,
  /// `UDP/TLS/RTP/SAVPF`), terminating SRTP on each side that needs it.
  /// An answer always goes back in the protocol its offer came in
  /// (RFC 3264), so this flag is ignored on answers.
  final String? transportProtocol;

  /// `IP4` or `IP6`: must be the advertised address's family.
  final String? addressFamily;

  /// Free-form tag, shown in the leg's stats.
  final String? label;
}

/// An RTP anchor: every call's media goes through it, so neither side
/// learns the other's address and NATed phones are reachable.
///
/// Each offer and answer is rewritten so its sender's peer sends media
/// to ports of the anchor ([advertiseAddress], an even RTP port from
/// [portMin]..[portMax] and the next one for RTCP); the anchor relays
/// whatever arrives on one leg's ports to the other leg. It is a relay,
/// not a media endpoint: RTP, SRTP (SDES keys pass through) and DTLS
/// bytes are forwarded as they came.
///
/// Symmetric RTP (RFC 4961): the first packet a leg sends fixes where
/// the anchor sends that leg's media, whatever its SDP said (NAT). A new
/// source is accepted once the old one has been quiet for [relearnAfter]
/// (a phone that moved); before that its packets are dropped
/// (`leg.peer_relearn` with `rejected: true`).
///
/// A leg that sent media and stopped for [idleTimeout] is reported
/// (`leg.timeout`); a call without media or signalling for
/// [finalTimeout] is deleted (`call.deleted`).
final class MediaProxy {
  MediaProxy({
    required this.advertiseAddress,
    InternetAddress? bindAddress,
    this.portMin = 30000,
    this.portMax = 40000,
    this.idleTimeout = const Duration(seconds: 30),
    this.finalTimeout = const Duration(minutes: 10),
    this.relearnAfter = const Duration(seconds: 3),
    String? recordingDir,
    MediaEventLog? events,
    DateTime Function()? clock,
    DtlsIdentity? dtlsIdentity,
  })  : _dtlsIdentity = dtlsIdentity,
        bindAddress = bindAddress ??
            (advertiseAddress.type == InternetAddressType.IPv6
                ? InternetAddress.anyIPv6
                : InternetAddress.anyIPv4),
        recordingDir = recordingDir ??
            '${Directory.systemTemp.path}${Platform.pathSeparator}'
                'rtpengine_dart',
        events = events ?? MediaEventLog(clock: clock),
        _clock = clock ?? DateTime.now {
    if (portMin < 1 || portMax > 65535 || portMax - portMin < 3) {
      throw ArgumentError('the port range $portMin-$portMax is too small');
    }
    _next = _firstPort;
  }

  /// The address put in rewritten SDP.
  final InternetAddress advertiseAddress;

  /// The address media sockets bind to.
  final InternetAddress bindAddress;
  final int portMin;
  final int portMax;
  final Duration idleTimeout;
  final Duration finalTimeout;
  final Duration relearnAfter;

  /// Where recordings (pcap) go.
  final String recordingDir;
  final MediaEventLog events;
  final DateTime Function() _clock;

  DtlsIdentity? _dtlsIdentity;

  /// The anchor's DTLS certificate (made on first use).
  DtlsIdentity get dtlsIdentity => _dtlsIdentity ??= DtlsIdentity();

  final Map<String, _Call> _calls = {};
  final Set<int> _usedPorts = {};
  final Map<String, Future<void>> _locks = {};
  late int _next;
  Timer? _sweeper;
  var _relayed = 0;
  var _relayedBytes = 0;
  var _dropped = 0;
  var _closed = false;

  int get _firstPort => portMin.isEven ? portMin : portMin + 1;

  /// Call-IDs of the calls the anchor has, oldest first.
  List<String> get callIds => _calls.keys.toList();

  /// The offer from [fromTag]; returns it rewritten for the other side.
  /// Repeating an offer (a retransmission) returns the same SDP.
  Future<String> offer({
    required String callId,
    required String fromTag,
    required String sdp,
    OfferAnswerFlags flags = const OfferAnswerFlags(),
  }) =>
      _serial(callId, () async {
        final parsed = _parse(sdp, flags);
        final targets = [
          for (final m in parsed.media) flags.transportProtocol ?? m.proto,
        ];
        _checkConversion(parsed, targets, null);
        final call = _calls.putIfAbsent(callId, () => _Call(callId, _clock()));
        call.lastActivity = _clock();
        _sweeper ??= Timer.periodic(const Duration(seconds: 1), (_) => sweep());
        final leg = call.legs.putIfAbsent(fromTag, () => _Leg(fromTag));
        if (leg.sdpIn == sdp && leg.sdpOut != null) return leg.sdpOut!;
        final other = call.otherThan(leg) ?? (call.legs[''] = _Leg(''));
        return _take(call, leg, other, parsed, sdp, flags, targets,
            offer: true);
      });

  /// The answer from [toTag] to [fromTag]'s offer; returns it rewritten
  /// for [fromTag].
  Future<String> answer({
    required String callId,
    required String fromTag,
    required String toTag,
    required String sdp,
    OfferAnswerFlags flags = const OfferAnswerFlags(),
  }) =>
      _serial(callId, () async {
        final parsed = _parse(sdp, flags);
        final call = _calls[callId];
        if (call == null) throw const MediaProxyException(404, 'Unknown call');
        final offerer = call.legs[fromTag];
        if (offerer == null) {
          throw MediaProxyException(404, 'Unknown leg $fromTag');
        }
        // The answer goes back in the protocol each offer media came in.
        final offered = offerer.sdp?.media ?? const <SdpMedia>[];
        final targets = [
          for (var i = 0; i < parsed.media.length; i++)
            i < offered.length ? offered[i].proto : parsed.media[i].proto,
        ];
        _checkConversion(parsed, targets, call.legs[toTag] ?? call.legs['']);
        call.lastActivity = _clock();
        var leg = call.legs[toTag];
        if (leg == null) {
          // The side the offer went to, named now.
          leg = call.legs.remove('') ?? _Leg(toTag);
          leg.tag = toTag;
          call.legs[toTag] = leg;
        }
        if (leg.sdpIn == sdp && leg.sdpOut != null) return leg.sdpOut!;
        return _take(call, leg, offerer, parsed, sdp, flags, targets,
            offer: false);
      });

  /// Deletes call [callId], or only its leg [tag]; returns what was
  /// deleted (empty when it wasn't there: deleting twice is harmless).
  Future<List<String>> delete(String callId, {String? tag}) =>
      _serial(callId, () async {
        final call = _calls[callId];
        if (call == null) return const <String>[];
        if (tag != null) {
          final leg = call.legs.remove(tag);
          if (leg == null) return const <String>[];
          _closeLeg(leg);
          return [tag];
        }
        await _deleteCall(call, reason: 'deleted');
        return [callId];
      });

  /// The call as `GET /calls/{id}` shows it; `null` when unknown.
  Map<String, Object?>? describe(String callId) {
    final call = _calls[callId];
    if (call == null) return null;
    return {
      'callId': callId,
      'createdAt': call.createdAt.toUtc().toIso8601String(),
      'legStats': {for (final l in call.legs.values) l.tag: l.toJson()},
      if (call.recorder case final r?) 'recording': r.path,
    };
  }

  /// Blocks or unblocks media or DTMF from leg [tag].
  void block(
    String callId,
    String tag, {
    required bool dtmf,
    required bool blocked,
  }) {
    final leg = _leg(callId, tag);
    if (dtmf) {
      leg.blockDtmf = blocked;
    } else {
      leg.blockMedia = blocked;
    }
  }

  /// Starts recording [callId] to a pcap file; returns its path.
  Future<String> startRecording(String callId) => _serial(callId, () async {
        final call = _call(callId);
        final existing = call.recorder;
        if (existing != null) return existing.path;
        await Directory(recordingDir).create(recursive: true);
        final safe = callId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
        final path = '$recordingDir${Platform.pathSeparator}'
            '$safe-${_clock().millisecondsSinceEpoch}.pcap';
        final r = await PcapRecorder.open(path);
        call.recorder = r;
        return path;
      });

  /// Stops recording [callId]; returns the file, `null` when it wasn't
  /// recording.
  Future<String?> stopRecording(String callId) => _serial(callId, () async {
        final call = _call(callId);
        final r = call.recorder;
        call.recorder = null;
        await r?.close();
        return r?.path;
      });

  /// Sends DTMF [event] (`0`-`9`, `*`, `#`, `A`-`D`) to leg [tag] as RFC
  /// 4733 packets on its audio stream, for [durationMs]. Returns once
  /// the first packet is sent.
  Future<void> injectDtmf(
    String callId, {
    required String tag,
    required String event,
    int durationMs = 200,
    int volume = 10,
  }) async {
    final code = _dtmfCodes[event.toUpperCase()];
    if (code == null) {
      throw MediaProxyException(400, 'not a DTMF event: "$event"');
    }
    if (durationMs < 20 || durationMs > 5000) {
      throw const MediaProxyException(400, 'durationMs is 20..5000');
    }
    final leg = _leg(callId, tag);
    final sdp = leg.sdp;
    final i = sdp?.media.indexWhere((m) => m.type == 'audio') ?? -1;
    if (sdp == null || i < 0 || i >= leg.sides.length) {
      throw MediaProxyException(409, 'leg $tag has no audio');
    }
    final te = sdp.media[i].telephoneEvents;
    if (te.isEmpty) {
      throw MediaProxyException(409, 'leg $tag did not offer telephone-event');
    }
    final pt = te.keys.first;
    // Timestamp units per 50 ms at the event's clock rate.
    final step = te[pt]! ~/ 20;
    final side = leg.sides[i];
    final host = side.rtpHost;
    final port = side.rtpPort;
    if (host == null || port == null || port == 0) {
      throw MediaProxyException(409, 'leg $tag has no media address yet');
    }
    final rng = Random();
    final ssrc = side.ssrc ?? rng.nextInt(1 << 32);
    final ts = side.ssrc == null ? rng.nextInt(1 << 32) : (side.ts + step);
    final steps = max(1, durationMs ~/ 50);

    void send(int duration, {required bool end, required bool marker}) {
      side.seqShift = (side.seqShift + 1) & 0xffff;
      side.seq = (side.seq + 1) & 0xffff;
      side.ssrc ??= ssrc;
      final p = ByteData(16)
        ..setUint8(0, 0x80)
        ..setUint8(1, (marker ? 0x80 : 0) | pt)
        ..setUint16(2, side.seq)
        ..setUint32(4, ts)
        ..setUint32(8, ssrc)
        ..setUint8(12, code)
        ..setUint8(13, (end ? 0x80 : 0) | (volume & 0x3f))
        ..setUint16(14, min(duration, 0xffff));
      final packet = p.buffer.asUint8List();
      if (leg.terminated == null) {
        side.rtpOut.send(packet, host, port);
      } else if (side.cryptoReady) {
        side.cryptoOut = side.cryptoOut.then((_) async {
          side.rtpOut.send(await side.protect(packet, rtcp: false), host, port);
        });
      }
      leg
        ..packetsOut += 1
        ..bytesOut += 16;
    }

    // A packet every 50 ms with the duration so far; the end three times.
    send(step, end: false, marker: true);
    unawaited(() async {
      for (var k = 2; k <= steps; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        send(k * step, end: false, marker: false);
      }
      for (var k = 0; k < 3; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        send(steps * step, end: true, marker: false);
      }
    }());
  }

  static const _dtmfCodes = {
    '0': 0, '1': 1, '2': 2, '3': 3, '4': 4, '5': 5, '6': 6, '7': 7, //
    '8': 8, '9': 9, '*': 10, '#': 11, 'A': 12, 'B': 13, 'C': 14, 'D': 15,
  };

  /// Counters for `GET /stats`.
  Map<String, Object?> stats() => {
        'calls': _calls.length,
        'legs': _calls.values.fold<int>(0, (n, c) => n + c.legs.length),
        'portsInUse': _usedPorts.length * 2,
        'portsFree':
            (portMax - _firstPort + 1) ~/ 2 * 2 - _usedPorts.length * 2,
        'packetsRelayed': _relayed,
        'bytesRelayed': _relayedBytes,
        'packetsDropped': _dropped,
        'recording': _calls.values.where((c) => c.recorder != null).length,
      };

  /// Reports idle legs and deletes dead calls; runs every second.
  void sweep() {
    final now = _clock();
    for (final call in _calls.values.toList()) {
      if (now.difference(call.lastActivity) >= finalTimeout) {
        unawaited(_serial(call.id, () => _deleteCall(call, reason: 'timeout')));
        continue;
      }
      for (final leg in call.legs.values) {
        final last = leg.lastPacketAt;
        if (last == null || leg.timeoutReported) continue;
        final silence = now.difference(last);
        if (silence < idleTimeout) continue;
        leg.timeoutReported = true;
        final side = leg.sides.firstOrNull;
        events.add(
          MediaEventKind.legTimeout,
          call.id,
          tag: leg.tag,
          fields: {
            'silenceMs': silence.inMilliseconds,
            'thresholdMs': idleTimeout.inMilliseconds,
            if (side?.rtpHost case final h?)
              'peerAddress': '${h.address}:${side!.rtpPort}',
          },
        );
      }
    }
  }

  Future<void> close() async {
    _closed = true;
    _sweeper?.cancel();
    for (final call in _calls.values.toList()) {
      await _deleteCall(call, reason: 'shutdown');
    }
    await events.close();
  }

  // ---- internals ----------------------------------------------------

  Future<T> _serial<T>(String callId, Future<T> Function() body) {
    if (_closed) {
      return Future.error(const MediaProxyException(503, 'shutting down'));
    }
    final before = _locks[callId] ?? Future<void>.value();
    final run = before.then((_) => body());
    final done = run.then<void>((_) {}, onError: (Object _) {});
    _locks[callId] = done;
    unawaited(done.then((_) {
      if (identical(_locks[callId], done)) _locks.remove(callId);
    }));
    return run;
  }

  _Call _call(String callId) =>
      _calls[callId] ?? (throw const MediaProxyException(404, 'Unknown call'));

  _Leg _leg(String callId, String tag) =>
      _call(callId).legs[tag] ??
      (throw const MediaProxyException(404, 'Unknown leg'));

  Sdp _parse(String text, OfferAnswerFlags flags) {
    final Sdp sdp;
    try {
      sdp = Sdp.parse(text);
    } on FormatException catch (e) {
      throw MediaProxyException(400, 'bad SDP: ${e.message}');
    }
    final family = flags.addressFamily;
    if (family != null) {
      final ours =
          advertiseAddress.type == InternetAddressType.IPv6 ? 'IP6' : 'IP4';
      if (family != ours) {
        throw MediaProxyException(
            501, 'addressFamily $family: the anchor advertises $ours');
      }
    }
    return sdp;
  }

  static _Kind? _kindOf(String? proto) => switch (proto) {
        'RTP/AVP' || 'RTP/AVPF' => _Kind.plain,
        'RTP/SAVP' || 'RTP/SAVPF' => _Kind.sdes,
        'UDP/TLS/RTP/SAVP' || 'UDP/TLS/RTP/SAVPF' => _Kind.dtls,
        _ => null,
      };

  /// The `a=fingerprint` of media [i] of [sdp] (or its session's).
  static String? _fingerprintOf(Sdp sdp, int i) =>
      (i < sdp.media.length
          ? sdp.media[i].attributes('fingerprint').firstOrNull
          : null) ??
      sdp.session
          .where((l) => l.startsWith('a=fingerprint:'))
          .map((l) => l.substring(14))
          .firstOrNull;

  /// Refuses, before anything changes, what [sdp] can't be converted to
  /// [targets] for. [answering] is the leg an answer comes from.
  void _checkConversion(Sdp sdp, List<String> targets, _Leg? answering) {
    for (var i = 0; i < sdp.media.length; i++) {
      final m = sdp.media[i];
      final want = targets[i];
      if (m.port == 0 || want == m.proto) continue;
      final from = _kindOf(m.proto);
      final to = _kindOf(want);
      if (from == null || to == null) {
        throw MediaProxyException(
            501, 'converting ${m.proto} to $want is not supported');
      }
      if (from == to) continue;
      if (from == _Kind.dtls &&
          m.attributes('setup').firstOrNull == 'passive') {
        throw const MediaProxyException(
          501,
          'a=setup:passive: the anchor is only a DTLS server so far',
        );
      }
      if (from == _Kind.sdes) {
        final cryptos = _cryptos(m);
        if (cryptos.isEmpty) {
          throw const MediaProxyException(
            501,
            'no a=crypto the anchor supports (AES_CM_128_HMAC_SHA1_80 or '
            '_32, one inline key, no MKI or session parameters)',
          );
        }
        final tag = answering != null && i < answering.sides.length
            ? answering.sides[i].sdesTag
            : null;
        if (tag != null && !cryptos.any((c) => c.tag == tag)) {
          throw MediaProxyException(
              400, 'the answer has no a=crypto with tag $tag');
        }
      }
    }
  }

  /// The supported `a=crypto` lines of [m] (RFC 4568).
  static List<_Crypto> _cryptos(SdpMedia m) => [
        for (final v in m.attributes('crypto'))
          if (_parseCrypto(v) case final c?) c,
      ];

  static _Crypto? _parseCrypto(String value) {
    final parts = value.trim().split(RegExp(r'\s+'));
    if (parts.length != 3 || !parts[2].startsWith('inline:')) return null;
    final tag = int.tryParse(parts[0]);
    final suite = SrtpSuite.fromSdpName(parts[1]);
    // `inline:<key||salt>[|lifetime][|MKI:length]`: no MKI.
    final params = parts[2].substring(7).split('|');
    if (params.skip(1).any((p) => p.contains(':'))) return null;
    final key = SrtpKeyMaterial.fromInline(params.first);
    if (tag == null || suite == null || key == null) return null;
    return (tag: tag, suite: suite, key: key);
  }

  /// Keys [leg]'s SDES-SRTP media once both sides' `a=crypto` are known;
  /// a new key from it (re-INVITE) keeps the anchor's outbound state.
  static void _keySdes(_Leg leg) {
    final media = leg.sdp?.media;
    if (media == null) return;
    for (var i = 0; i < leg.sides.length && i < media.length; i++) {
      final side = leg.sides[i];
      final suite = side.sdesSuite;
      final local = side.sdesLocal;
      if (suite == null || local == null) continue;
      final remote = _cryptos(media[i])
          .where((c) => c.tag == side.sdesTag && c.suite == suite)
          .firstOrNull
          ?.key;
      if (remote == null || remote == side.sdesRemote) continue;
      side
        ..sdes = side.sdes?.withRemote(remote) ??
            SrtpSession(suite: suite, local: local, remote: remote)
        ..sdesRemote = remote;
    }
  }

  /// Takes [sender]'s SDP: where its media goes, and the SDP its peer
  /// gets (pointing at [other]'s ports).
  Future<String> _take(
    _Call call,
    _Leg sender,
    _Leg other,
    Sdp sdp,
    String raw,
    OfferAnswerFlags flags,
    List<String> targets, {
    required bool offer,
  }) async {
    final n = sdp.media.length;
    for (final leg in [sender, other]) {
      while (leg.sides.length < n) {
        final index = leg.sides.length;
        final side = await _allocate();
        leg.sides.add(side);
        _listen(call, leg, index, side);
      }
    }
    sender
      ..sdp = sdp
      ..iceAgent = sdp.sessionHas('ice-ufrag') ||
          sdp.media.any((m) => m.has('ice-ufrag'))
      ..label = flags.label ?? sender.label
      ..srtp = sdp.media.any((m) => m.proto.contains('SAVP'))
      ..dtmfPts = {
        for (final m in sdp.media)
          if (m.type == 'audio') ...m.telephoneEvents.keys,
      };
    for (var i = 0; i < n; i++) {
      await _target(sender.sides[i], sdp, sdp.media[i]);
      // A re-INVITE may bring a new DTLS certificate: checked again.
      sender.sides[i].dtls?.expectFingerprint(_fingerprintOf(sdp, i));
    }

    final out = Sdp.parse(raw);
    final c = 'c=${connectionField(advertiseAddress)}';
    var toDtls = false;
    var fromDtls = false;
    for (var i = 0; i < n; i++) {
      final m = out.media[i];
      if (m.port != 0) m.port = other.sides[i].port;
      final want = targets[i];
      if (m.port != 0 && want != m.proto) {
        final from = _kindOf(m.proto)!;
        final to = _kindOf(want)!;
        if (from != to) {
          if (from == _Kind.dtls) {
            // Nothing of the DTLS side's transport goes on.
            fromDtls = true;
            for (final a in const [
              'fingerprint',
              'setup',
              'tls-id',
              'rtcp-mux',
              'rtcp-rsize',
              'extmap',
              'extmap-allow-mixed',
            ]) {
              m.removeAttributes(a);
            }
          }
          // The sender's keys stay between it and the anchor.
          if (from == _Kind.sdes) m.removeAttributes('crypto');
          if (to == _Kind.dtls) {
            // The anchor's certificate, as the DTLS server.
            toDtls = true;
            m.lines.addAll([
              'a=fingerprint:${dtlsIdentity.fingerprint}',
              'a=setup:${offer ? 'actpass' : 'passive'}',
              if (!m.has('mid')) 'a=mid:$i',
              if (!m.has('rtcp-mux')) 'a=rtcp-mux',
            ]);
          } else if (to == _Kind.sdes) {
            // The anchor's own key toward [other]: in an offer one suite,
            // in an answer the first of [other]'s offer it supports.
            final side = other.sides[i];
            final theirs =
                offer ? null : _cryptos(other.sdp!.media[i]).firstOrNull;
            side
              ..sdesTag = theirs?.tag ?? 1
              ..sdesSuite = theirs?.suite ?? SrtpSuite.aesCm128HmacSha1_80
              ..sdesLocal ??= SrtpKeyMaterial.random();
            m.lines.add('a=crypto:${side.sdesTag} '
                '${side.sdesSuite!.sdpName} inline:${side.sdesLocal!.inline}');
          }
        }
        if (!want.endsWith('F')) m.removeAttributes('rtcp-fb');
        m.proto = want;
      }
      // An answer can't add rtcp-mux; an offer may ask for it.
      if (m.port != 0 && offer && flags.rtcpMux == true && !m.has('rtcp-mux')) {
        m.lines.add('a=rtcp-mux');
      }
      // [other] offered rtcp-mux: the anchor accepts it on its side
      // whatever [sender] does, and splits or joins RTCP between them.
      if (m.port != 0 && other.muxes(i) && !m.has('rtcp-mux')) {
        m.lines.add('a=rtcp-mux');
      }
      m
        ..setConnection(c)
        ..removeAttributes('rtcp');
      for (final a in _iceAttributes) {
        m.removeAttributes(a);
      }
    }
    final session = out.session;
    session.removeWhere(
      (l) => _iceAttributes.any((a) => l == 'a=$a' || l.startsWith('a=$a:')),
    );
    if (fromDtls) {
      session.removeWhere((l) =>
          l.startsWith('a=group:BUNDLE') ||
          l.startsWith('a=fingerprint:') ||
          l.startsWith('a=setup:') ||
          l == 'a=extmap-allow-mixed' ||
          l.startsWith('a=msid-semantic'));
    }
    // ICE-lite toward [other] when an offer asks, or when it is an ICE
    // agent (its own SDP had ICE); once offered, it stays for re-offers.
    // WebRTC requires ICE: a side converted to DTLS gets it too. An
    // answer has it only if its offer did.
    if ((offer && flags.iceLite) ||
        toDtls ||
        other.iceAgent ||
        other.ice != null) {
      final ice = other.ice ??= Stun.newCredentials();
      session.add('a=ice-lite');
      final host = advertiseAddress.address;
      for (var i = 0; i < n; i++) {
        final m = out.media[i];
        if (m.port == 0) continue;
        final port = other.sides[i].port;
        m.lines.addAll([
          'a=ice-ufrag:${ice.ufrag}',
          'a=ice-pwd:${ice.pwd}',
          'a=candidate:1 1 UDP 2130706431 $host $port typ host',
          if (!m.has('rtcp-mux'))
            'a=candidate:1 2 UDP 2130706430 $host ${port + 1} typ host',
          'a=end-of-candidates',
        ]);
      }
    }
    for (var i = 0; i < session.length; i++) {
      final l = session[i];
      if (flags.replaceSessionConnection && l.startsWith('c=')) {
        session[i] = c;
      } else if (flags.replaceOrigin && l.startsWith('o=')) {
        final parts = l.split(' ');
        if (parts.length >= 6) {
          final f = connectionField(advertiseAddress).split(' ');
          parts[parts.length - 2] = f[1];
          parts[parts.length - 1] = f[2];
          session[i] = parts.join(' ');
        }
      }
    }
    final text = out.toString();
    sender
      ..sdpIn = raw
      ..sdpOut = text;
    other.sentProto =
        out.media.where((m) => m.port != 0).map((m) => m.proto).firstOrNull;
    // A leg terminates SRTP (DTLS or SDES) when its side speaks it and
    // its peer's side doesn't speak the same; when both do, the anchor
    // relays it untouched, keys and all.
    for (final (leg, peer) in [(sender, other), (other, sender)]) {
      final mine = _kindOf(leg.proto);
      final theirs = _kindOf(peer.proto);
      leg.terminated = mine == null ||
              theirs == null ||
              mine == _Kind.plain ||
              mine == theirs
          ? null
          : mine;
      if (leg.terminated == _Kind.sdes) _keySdes(leg);
    }
    return text;
  }

  static const _iceAttributes = [
    'candidate',
    'ice-ufrag',
    'ice-pwd',
    'ice-options',
    'ice-lite',
    'end-of-candidates',
    'remote-candidates',
  ];

  /// Where [side]'s endpoint gets media, from its SDP. A change of SDP
  /// address undoes what was learnt from packets.
  Future<void> _target(_Side side, Sdp sdp, SdpMedia m) async {
    final addr = m.connectionAddress ?? sdp.connectionAddress;
    final key = '$addr ${m.port}';
    if (key == side.sdpKey) return;
    side.sdpKey = key;
    side.rtpLatched = false;
    side.rtcpLatched = false;
    final host = addr == null || m.port == 0 ? null : await _resolve(addr);
    if (host == null || isWildcard(host)) {
      // Held, disabled, or unknown: send nothing until packets arrive.
      side
        ..rtpHost = null
        ..rtpPort = null
        ..rtcpHost = null
        ..rtcpPort = null;
      return;
    }
    final rtcp = m.rtcp;
    side
      ..rtpHost = host
      ..rtpPort = m.port
      ..rtcpHost = rtcp?.address == null
          ? host
          : (await _resolve(rtcp!.address!) ?? host)
      ..rtcpPort = m.has('rtcp-mux') ? m.port : (rtcp?.port ?? m.port + 1);
  }

  static Future<InternetAddress?> _resolve(String host) async {
    final ip = InternetAddress.tryParse(host);
    if (ip != null) return ip;
    try {
      return (await InternetAddress.lookup(host)).firstOrNull;
    } on SocketException {
      return null;
    }
  }

  Future<_Side> _allocate() async {
    final pairs = (portMax - _firstPort + 1) ~/ 2;
    for (var tries = 0; tries < pairs; tries++) {
      final p = _next;
      _next += 2;
      if (_next + 1 > portMax) _next = _firstPort;
      if (_usedPorts.contains(p)) continue;
      final RawDatagramSocket rtp;
      try {
        rtp = await RawDatagramSocket.bind(bindAddress, p);
      } on SocketException {
        continue;
      }
      try {
        final rtcp = await RawDatagramSocket.bind(bindAddress, p + 1);
        _usedPorts.add(p);
        return _Side(p, rtp, rtcp);
      } on SocketException {
        rtp.close();
      }
    }
    throw const MediaProxyException(503, 'no free media ports');
  }

  void _listen(_Call call, _Leg leg, int index, _Side side) {
    for (final rtcp in [false, true]) {
      final socket = rtcp ? side.rtcp : side.rtp;
      socket.listen((ev) {
        if (ev == RawSocketEvent.write) {
          (rtcp ? side.rtcpOut : side.rtpOut).flush();
          return;
        }
        if (ev != RawSocketEvent.read) return;
        Datagram? dg;
        while ((dg = socket.receive()) != null) {
          _onPacket(call, leg, index, side, dg!, rtcp: rtcp);
        }
      });
    }
  }

  void _onPacket(
    _Call call,
    _Leg leg,
    int index,
    _Side side,
    Datagram dg, {
    required bool rtcp,
  }) {
    final now = _clock();
    final data = dg.data;
    if (Stun.isStun(data)) {
      // Connectivity checks are the anchor's, never relayed.
      _onStun(leg, side, dg, now, rtcp: rtcp);
      return;
    }
    call.recorder?.record(
      dg.address,
      dg.port,
      advertiseAddress,
      rtcp ? side.port + 1 : side.port,
      data,
      now,
    );
    if (leg.iceAgent && leg.ice != null) {
      // ICE chose where this leg is: media from anywhere else is not
      // its (and none counts before a check).
      final selected = rtcp
          ? side.rtcpHost == dg.address && side.rtcpPort == dg.port
          : side.rtpHost == dg.address && side.rtpPort == dg.port;
      if (side.lastCheckAt == null || !selected) return _drop(leg);
    } else if (rtcp) {
      side
        ..rtcpHost = dg.address
        ..rtcpPort = dg.port
        ..rtcpLatched = true;
    } else if (!_learn(call, leg, side, dg, now)) {
      return _drop(leg);
    } else if (leg.muxes(index)) {
      // rtcp-mux: RTCP comes and goes on the RTP flow.
      side
        ..rtcpHost = side.rtpHost
        ..rtcpPort = side.rtpPort;
    }
    if (leg.dtls && data.isNotEmpty && data[0] >= 20 && data[0] <= 63) {
      // A DTLS record (RFC 7983): the anchor's handshake, never relayed.
      if (rtcp) return _drop(leg);
      // The peer must hold the certificate its SDP announced.
      final dtls = side.dtls ??= DtlsSrtpEndpoint(
        dtlsIdentity,
        (bytes) {
          final h = side.rtpHost;
          final p = side.rtpPort;
          if (h != null && p != null) side.rtpOut.send(bytes, h, p);
        },
      )..expectFingerprint(
          leg.sdp == null ? null : _fingerprintOf(leg.sdp!, index));
      unawaited(dtls.handleDtls(data));
      return;
    }
    leg
      ..packetsIn += 1
      ..bytesIn += data.length
      ..lastPacketAt = now
      ..timeoutReported = false;
    call.lastActivity = now;
    if (leg.blockMedia) return _drop(leg);
    final isRtp = !rtcp && _isRtp(data);
    if (isRtp && leg.blockDtmf && leg.dtmfPts.contains(data[1] & 0x7f)) {
      return _drop(leg);
    }
    final peer = call.otherThan(leg);
    if (peer == null || index >= peer.sides.length) return _drop(leg);
    final out = peer.sides[index];
    // RTCP muxed on the RTP port (RFC 5761) counts as RTCP.
    final isRtcp = rtcp || (!isRtp && data.length >= 8 && _isRtcp(data));
    final host = isRtcp ? out.rtcpHost : out.rtpHost;
    final port = isRtcp ? out.rtcpPort : out.rtpPort;
    if (host == null || port == null || port == 0) return _drop(leg);
    if (peer.iceAgent && peer.ice != null) {
      // Consent freshness (RFC 7675): only while its checks keep coming.
      final check = out.lastCheckAt;
      if (check == null || now.difference(check) > consentTimeout) {
        return _drop(leg);
      }
    }
    if (leg.terminated == null) {
      return _deliver(leg, peer, index, out, data, isRtp, isRtcp, host, port);
    }
    // SRTP from a terminated leg: decrypted in order, then relayed.
    if (!side.cryptoReady) return _drop(leg);
    side.cryptoIn = side.cryptoIn.then((_) async {
      final Uint8List plain;
      try {
        plain = await side.unprotect(data, rtcp: isRtcp);
      } on Object {
        leg.decryptFailures++;
        return _drop(leg);
      }
      _deliver(leg, peer, index, out, plain, isRtp, isRtcp, host, port);
    });
  }

  /// Sends [data] (plain RTP or RTCP) on to [peer]'s media [index],
  /// encrypting it when [peer] terminates SRTP.
  void _deliver(
    _Leg leg,
    _Leg peer,
    int index,
    _Side out,
    Uint8List data,
    bool isRtp,
    bool isRtcp,
    InternetAddress host,
    int port,
  ) {
    final bytes = isRtp ? out.egress(data) : data;
    final socket = isRtcp && !peer.muxes(index) ? out.rtcpOut : out.rtpOut;
    if (peer.terminated == null) {
      socket.send(bytes, host, port);
      return _counted(peer, bytes.length);
    }
    if (!out.cryptoReady) return _drop(leg);
    out.cryptoOut = out.cryptoOut.then((_) async {
      final Uint8List sealed;
      try {
        sealed = await out.protect(bytes, rtcp: isRtcp);
      } on Object {
        return _drop(leg);
      }
      socket.send(sealed, host, port);
      _counted(peer, sealed.length);
    });
  }

  void _counted(_Leg peer, int length) {
    peer
      ..packetsOut += 1
      ..bytesOut += length;
    _relayed++;
    _relayedBytes += length;
  }

  /// How long a leg that does ICE keeps getting media without a check.
  static const consentTimeout = Duration(seconds: 30);

  /// A STUN message on [leg]'s socket: answers a Binding request that
  /// carries [leg]'s credentials, and takes its source as where the leg
  /// is (on the first check, then on each nomination).
  void _onStun(
    _Leg leg,
    _Side side,
    Datagram dg,
    DateTime now, {
    required bool rtcp,
  }) {
    final ice = leg.ice;
    final msg = StunMessage.parse(dg.data);
    if (ice == null || msg == null || msg.type != Stun.bindingRequest) {
      return _drop(leg);
    }
    final out = rtcp ? side.rtcpOut : side.rtpOut;
    final user = msg.username;
    if (user == null ||
        !user.startsWith('${ice.ufrag}:') ||
        !msg.verify(ice.pwd)) {
      leg.stunRejected++;
      final error = Uint8List(4)
        ..[2] = 4
        ..[3] = 1;
      out.send(
        Stun.build(Stun.bindingError, msg.transactionId, [
          (
            Stun.errorCode,
            Uint8List.fromList([...error, ...'Unauthorized'.codeUnits])
          ),
        ]),
        dg.address,
        dg.port,
      );
      return;
    }
    out.send(
      Stun.build(
        Stun.bindingSuccess,
        msg.transactionId,
        [
          (
            Stun.xorMappedAddress,
            Stun.xorAddress(dg.address, dg.port, msg.transactionId)
          )
        ],
        key: ice.pwd,
      ),
      dg.address,
      dg.port,
    );
    leg.stunChecks++;
    side.lastCheckAt = now;
    final nominated = msg.has(Stun.useCandidate);
    if (rtcp) {
      if (nominated || side.rtcpHost == null || !side.rtcpLatched) {
        side
          ..rtcpHost = dg.address
          ..rtcpPort = dg.port
          ..rtcpLatched = true;
      }
    } else if (nominated || !side.rtpLatched) {
      side
        ..rtpHost = dg.address
        ..rtpPort = dg.port
        ..rtpLatched = true
        ..rtpSeenAt = now;
      // rtcp-mux: RTCP comes and goes on the same flow.
      if (leg.sdp?.media.any((m) => m.has('rtcp-mux')) ?? false) {
        side
          ..rtcpHost = dg.address
          ..rtcpPort = dg.port;
      }
    }
  }

  void _drop(_Leg leg) {
    leg.packetsDropped++;
    _dropped++;
  }

  /// Symmetric RTP: whether to take a packet from [dg]'s source.
  bool _learn(_Call call, _Leg leg, _Side side, Datagram dg, DateTime now) {
    final src = dg.address;
    if (!side.rtpLatched) {
      side
        ..rtpHost = src
        ..rtpPort = dg.port
        ..rtpLatched = true
        ..rtpSeenAt = now;
      return true;
    }
    if (side.rtpHost == src && side.rtpPort == dg.port) {
      side.rtpSeenAt = now;
      return true;
    }
    final quiet = now.difference(side.rtpSeenAt!) >= relearnAfter;
    final from = '${src.address}:${dg.port}';
    if (quiet || side.lastRejected != from) {
      events.add(
        MediaEventKind.legPeerRelearn,
        call.id,
        tag: leg.tag,
        fields: {
          'peerAddress': from,
          'previousAddress': '${side.rtpHost!.address}:${side.rtpPort}',
          'rejected': !quiet,
        },
      );
    }
    if (!quiet) {
      if (side.lastRejected != from) leg.peerRelearnRejections++;
      side.lastRejected = from;
      return false;
    }
    side
      ..rtpHost = src
      ..rtpPort = dg.port
      ..rtpSeenAt = now
      ..lastRejected = null;
    return true;
  }

  static bool _isRtcp(Uint8List d) =>
      d[0] >> 6 == 2 && d[1] >= 192 && d[1] <= 223;

  static bool _isRtp(Uint8List d) =>
      d.length >= 12 && d[0] >> 6 == 2 && (d[1] < 192 || d[1] > 223);

  Future<void> _deleteCall(_Call call, {required String reason}) async {
    if (!identical(_calls[call.id], call)) return;
    _calls.remove(call.id);
    for (final leg in call.legs.values) {
      _closeLeg(leg);
    }
    await call.recorder?.close();
    events.add(
      MediaEventKind.callDeleted,
      call.id,
      fields: {'reason': reason},
    );
    if (_calls.isEmpty) {
      _sweeper?.cancel();
      _sweeper = null;
    }
  }

  void _closeLeg(_Leg leg) {
    for (final s in leg.sides) {
      s.dtls?.close();
      s.close();
      _usedPorts.remove(s.port);
    }
    leg.sides.clear();
  }
}

/// What a leg's media is: plain RTP, SDES-SRTP or DTLS-SRTP.
enum _Kind { plain, sdes, dtls }

typedef _Crypto = ({int tag, SrtpSuite suite, SrtpKeyMaterial key});

final class _Call {
  _Call(this.id, this.createdAt) : lastActivity = createdAt;

  final String id;
  final DateTime createdAt;
  DateTime lastActivity;
  final Map<String, _Leg> legs = {};
  PcapRecorder? recorder;

  /// The leg [leg] talks to: the latest other one.
  _Leg? otherThan(_Leg leg) =>
      legs.values.where((l) => !identical(l, leg)).lastOrNull;
}

final class _Leg {
  _Leg(this.tag);

  String tag;
  String? label;
  final List<_Side> sides = [];
  Sdp? sdp;
  String? sdpIn;
  String? sdpOut;
  bool srtp = false;
  Set<int> dtmfPts = {};
  bool blockMedia = false;
  bool blockDtmf = false;
  int packetsIn = 0;
  int packetsOut = 0;
  int packetsDropped = 0;
  int bytesIn = 0;
  int bytesOut = 0;
  int peerRelearnRejections = 0;
  DateTime? lastPacketAt;
  bool timeoutReported = false;

  /// Its own SDP has ICE: it checks connectivity, and gets media only
  /// while it does (consent).
  bool iceAgent = false;

  /// The protocol the anchor last sent toward it.
  String? sentProto;

  /// Its side's protocol: its own SDP's, else what it was sent.
  String? get proto =>
      sdp?.media.where((m) => m.port != 0).map((m) => m.proto).firstOrNull ??
      sentProto;

  /// The SRTP the anchor terminates toward it (null: relayed as it is).
  _Kind? terminated;
  bool get dtls => terminated == _Kind.dtls;
  int decryptFailures = 0;

  /// Whether its media [index] muxes RTCP on the RTP port (its SDP said
  /// `a=rtcp-mux`).
  bool muxes(int index) {
    final media = sdp?.media;
    return media != null &&
        index < media.length &&
        media[index].has('rtcp-mux');
  }

  /// The anchor's ICE-lite credentials toward it, once offered.
  ({String ufrag, String pwd})? ice;
  int stunChecks = 0;
  int stunRejected = 0;

  Map<String, Object?> toJson() {
    final s = sides.firstOrNull;
    return {
      'packetsIn': packetsIn,
      'packetsOut': packetsOut,
      'packetsDropped': packetsDropped,
      'bytesIn': bytesIn,
      'bytesOut': bytesOut,
      if (s?.rtpHost case final h?) 'peerAddress': h.address,
      if (s?.rtpPort case final p?) 'peerRtpPort': p,
      if (s?.rtcpPort case final p?) 'peerRtcpPort': p,
      if (s != null) 'localRtpPort': s.port,
      if (lastPacketAt case final t?)
        'lastPacketAt': t.toUtc().toIso8601String(),
      'peerRelearnRejections': peerRelearnRejections,
      'srtp': srtp || terminated != null,
      'dtls': dtls,
      'sdes': terminated == _Kind.sdes,
      if (dtls) 'dtlsConnected': s?.dtls?.connected ?? false,
      if (s?.dtls?.failure case final f?) 'dtlsFailure': f,
      if (s?.dtls?.handshakeTime case final t?)
        'dtlsHandshakeMs': t.inMilliseconds,
      if (terminated == _Kind.sdes) 'sdesKeyed': s?.sdes != null,
      if (terminated != null) 'decryptFailures': decryptFailures,
      'ice': ice != null,
      if (ice != null) 'stunChecks': stunChecks,
      if (ice != null) 'stunRejected': stunRejected,
      'blockedMedia': blockMedia,
      'blockedDtmf': blockDtmf,
      if (label != null) 'label': label,
    };
  }
}

/// One media section of a leg: the anchor's RTP and RTCP sockets the
/// leg's endpoint sends to (and receives from), and where that endpoint
/// is.
final class _Side {
  _Side(this.port, this.rtp, this.rtcp)
      : rtpOut = UdpSendQueue(rtp),
        rtcpOut = UdpSendQueue(rtcp);

  final int port;
  final RawDatagramSocket rtp;
  final RawDatagramSocket rtcp;
  final UdpSendQueue rtpOut;
  final UdpSendQueue rtcpOut;

  String? sdpKey;
  InternetAddress? rtpHost;
  int? rtpPort;
  InternetAddress? rtcpHost;
  int? rtcpPort;
  bool rtpLatched = false;
  bool rtcpLatched = false;
  DateTime? rtpSeenAt;

  /// The last valid ICE connectivity check on this media.
  DateTime? lastCheckAt;

  /// The DTLS-SRTP association when its leg terminates DTLS, and the
  /// chains that keep decryption and encryption in packet order.
  DtlsSrtpEndpoint? dtls;
  Future<void> cryptoIn = Future.value();
  Future<void> cryptoOut = Future.value();

  /// SDES-SRTP toward its leg: the `a=crypto` tag and suite in use, the
  /// anchor's key, the leg's key, and the session made from them.
  int? sdesTag;
  SrtpSuite? sdesSuite;
  SrtpKeyMaterial? sdesLocal;
  SrtpKeyMaterial? sdesRemote;
  SrtpSession? sdes;

  bool get cryptoReady => sdes != null || (dtls?.connected ?? false);

  /// Decrypts SRTP or SRTCP from its leg; throws when it doesn't verify.
  Future<Uint8List> unprotect(Uint8List data, {required bool rtcp}) async {
    if (sdes case final s?) {
      return (rtcp
              ? s.inbound.unprotectRtcp(data)
              : s.inbound.unprotectRtp(data)) ??
          (throw const FormatException('SRTP authentication failed'));
    }
    final d = dtls!;
    return rtcp ? d.decryptRtcp(data) : d.decryptRtp(data);
  }

  /// Encrypts RTP or RTCP toward its leg.
  Future<Uint8List> protect(Uint8List data, {required bool rtcp}) async {
    if (sdes case final s?) {
      return rtcp ? s.outbound.protectRtcp(data) : s.outbound.protectRtp(data);
    }
    final d = dtls!;
    return rtcp ? d.encryptRtcp(data) : d.encryptRtp(data);
  }

  String? lastRejected;

  // The RTP stream sent to the endpoint, for injected packets.
  int? ssrc;
  int seq = 0;
  int ts = 0;

  /// Sequence numbers taken by injected packets: added to relayed ones.
  int seqShift = 0;

  /// Relays [d] to the endpoint: renumbered after injected packets.
  Uint8List egress(Uint8List d) {
    var out = d;
    final view = ByteData.sublistView(d);
    var s = view.getUint16(2);
    if (seqShift != 0) {
      out = Uint8List.fromList(d);
      s = (s + seqShift) & 0xffff;
      ByteData.sublistView(out).setUint16(2, s);
    }
    ssrc = view.getUint32(8);
    ts = view.getUint32(4);
    seq = s;
    return out;
  }

  void close() {
    rtp.close();
    rtcp.close();
  }
}
