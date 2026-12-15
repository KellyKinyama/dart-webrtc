// `RTCPeerConnection` — browser-shaped façade over the lower-level
// DTLS/SRTP/ICE primitives in `lib/src/`.
//
// Mirrors https://www.w3.org/TR/webrtc/#rtcpeerconnection-interface as
// closely as the rest of this codebase allows. The state machines
// (signaling / ICE / connection / ICE-gathering) match the spec verbatim,
// and the offer/answer pipeline delegates to [SdpOfferBuilder] /
// [SdpAnswerBuilder] from `signal/sdp_v2.dart`.
//
// What this class does today:
//   * Generates a self-signed ECDSA cert + ICE ufrag/pwd on first use, so
//     every peer has a stable identity for the SDP fingerprint.
//   * `addTransceiver` / `getTransceivers` book-keeping with mid assignment.
//   * `createOffer` / `createAnswer` / `setLocalDescription` /
//     `setRemoteDescription`, with the spec's signaling-state transitions.
//   * `addIceCandidate`, `localDescription`, `remoteDescription`,
//     `onicecandidate`, `oniceconnectionstatechange`,
//     `onconnectionstatechange`, `onsignalingstatechange`, `ontrack`,
//     `ondatachannel`, `close`.
//   * `bind(address, port)` — starts an [RtcUdpTransport] and emits a real
//     host candidate via `onIceCandidate`; once DTLS completes for a peer,
//     `connectionState` advances to `connected` and decrypted RTP/RTCP is
//     surfaced through the matching `RTCRtpReceiver`.
//   * `RTCRtpSender.send(rtpBytes)` — encrypts and sends an RTP packet
//     to the bound peer.
//   * `createDataChannel` / `onDataChannel` (skeleton; SCTP-over-DTLS not
//     implemented yet — see `rtc_data_channel.dart`).
//   * `getStats()` — returns counters from the bound transport.
//
// What is NOT wired up yet (kept as integration work):
//   * TURN allocation / relay candidates (only host + STUN srflx are
//     gathered; `turn:` URLs in `iceServers` are ignored).
//   * Trickle ICE on the *remote* side (`addIceCandidate` is accepted but
//     not forwarded to the agent).
//   * SCTP framing on data channels.
//
// The shape is what matters: code written against this class can swap in
// the real transport later without changing call sites.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';
import 'package:pure_dart_webrtc/src/dtls/cert/ecdsa_cert.dart'
    show EcdsaCert, generateSelfSignedCertificate;
import 'package:pure_dart_webrtc/signal/fingerprint.dart' as fp;
import 'package:uuid/v4.dart';

import 'media_stream.dart';
import 'rtc_data_channel.dart';
import 'rtc_ice_agent.dart';
import 'rtc_ice_candidate.dart';
import 'rtc_rtp_transceiver.dart';
import 'rtc_session_description.dart';
import 'rtc_stats.dart';
import 'rtc_udp_transport.dart';
import 'rtp_demux.dart';
import 'rtp_stats.dart';

export 'media_stream.dart';
export 'rtc_data_channel.dart';
export 'rtc_ice_candidate.dart';
export 'rtc_rtp_transceiver.dart';
export 'rtc_session_description.dart';
export 'rtc_stats.dart';
export 'rtc_udp_transport.dart';

/// `RTCSignalingState` — drives the offer/answer state machine.
enum RTCSignalingState {
  stable,
  haveLocalOffer,
  haveRemoteOffer,
  haveLocalPranswer,
  haveRemotePranswer,
  closed,
}

/// `RTCIceConnectionState`.
enum RTCIceConnectionState {
  newState,
  checking,
  connected,
  completed,
  failed,
  disconnected,
  closed,
}

/// `RTCPeerConnectionState`.
enum RTCPeerConnectionState {
  newState,
  connecting,
  connected,
  disconnected,
  failed,
  closed,
}

/// `RTCIceGatheringState`.
enum RTCIceGatheringState { newState, gathering, complete }

/// `RTCIceTransportPolicy`.
enum RTCIceTransportPolicy { all, relay }

/// `RTCBundlePolicy`.
enum RTCBundlePolicy { balanced, maxCompat, maxBundle }

/// One STUN/TURN server entry, matching `RTCIceServer` in the browser.
class RTCIceServer {
  final List<String> urls;
  final String? username;
  final String? credential;

  const RTCIceServer({
    required this.urls,
    this.username,
    this.credential,
  });
}

/// How inbound RTP/RTCP on a BUNDLEd connection is handed to transceivers.
enum RTCRtpDemuxPolicy {
  /// Route each packet to its own transceiver (mid extension, SSRC,
  /// payload type). Unattributable RTP goes to
  /// [RTCPeerConnection.onUnhandledRtp], or to every receiving transceiver
  /// when that callback is not set.
  route,

  /// Legacy: every packet is delivered to every transceiver.
  broadcast,
}

/// `RTCConfiguration` (subset).
class RTCConfiguration {
  final List<RTCIceServer> iceServers;
  final RTCIceTransportPolicy iceTransportPolicy;
  final RTCBundlePolicy bundlePolicy;

  /// Pre-built codec preferences; if a transceiver doesn't set its own
  /// codec list, these are used.
  final List<SdpCodec> defaultVideoCodecs;
  final List<SdpCodec> defaultAudioCodecs;

  /// Optional pre-generated DTLS certificate. If null, a fresh self-signed
  /// ECDSA P-256 cert is generated lazily on first `createOffer` /
  /// `createAnswer`.
  final EcdsaCert? certificate;

  /// Inbound packet routing; see [RTCRtpDemuxPolicy].
  final RTCRtpDemuxPolicy rtpDemux;

  /// RTP header extensions offered on audio / video sections and accepted
  /// in answers (offer ids are kept). Null means the default set: mid,
  /// abs-send-time, transport-cc with ids 1-3. Ids must be consistent
  /// across kinds for BUNDLE.
  final List<SdpRtpExtension>? audioHeaderExtensions;
  final List<SdpRtpExtension>? videoHeaderExtensions;

  /// Opt in to receiving simulcast: answers mirror the offer's `a=rid`
  /// (as `recv`) and `a=simulcast`, accept the RID header extensions, and
  /// `onTrack` fires once per RID. Off by default because every layer is
  /// then delivered on the same receiver.
  final bool acceptSimulcast;

  const RTCConfiguration({
    this.iceServers = const [],
    this.iceTransportPolicy = RTCIceTransportPolicy.all,
    this.bundlePolicy = RTCBundlePolicy.balanced,
    this.defaultVideoCodecs = const [],
    this.defaultAudioCodecs = const [],
    this.certificate,
    this.rtpDemux = RTCRtpDemuxPolicy.route,
    this.audioHeaderExtensions,
    this.videoHeaderExtensions,
    this.acceptSimulcast = false,
  });
}

/// Argument passed to [RTCPeerConnection.onTrack].
class RTCTrackEvent {
  final MediaStreamTrack track;
  final RTCRtpReceiver receiver;
  final RTCRtpTransceiver transceiver;
  final List<MediaStream> streams;

  /// Simulcast layer of this track; null when not simulcast.
  final String? rid;

  const RTCTrackEvent({
    required this.track,
    required this.receiver,
    required this.transceiver,
    required this.streams,
    this.rid,
  });
}

/// Pure-Dart analogue of the browser's `RTCPeerConnection`.
class RTCPeerConnection {
  RTCConfiguration _config;
  final List<RTCRtpTransceiver> _transceivers = [];
  final String _streamId = UuidV4().generate();

  RTCSessionDescription? _localDescription;
  RTCSessionDescription? _remoteDescription;
  RTCSessionDescription? _pendingLocalDescription;
  RTCSessionDescription? _pendingRemoteDescription;
  RTCSessionDescription? _currentLocalDescription;
  RTCSessionDescription? _currentRemoteDescription;

  RTCSignalingState _signalingState = RTCSignalingState.stable;
  RTCIceConnectionState _iceConnectionState = RTCIceConnectionState.newState;
  RTCPeerConnectionState _connectionState = RTCPeerConnectionState.newState;
  RTCIceGatheringState _iceGatheringState = RTCIceGatheringState.newState;

  EcdsaCert? _certificate;
  String? _iceUfrag;
  String? _icePwd;
  String? _fingerprintHash;

  /// Bound UDP transport. Created by [bind].
  RtcUdpTransport? _transport;

  /// Optional override for the address advertised in host ICE candidates.
  /// When the transport is bound to a wildcard address (`0.0.0.0` / `::`)
  /// the bound address is not routable, so callers can pass an explicit
  /// announce address (e.g. the host's LAN IP, or `127.0.0.1` for local
  /// testing) via [bind].
  InternetAddress? _announceAddress;
  RtcPeerTransport? _activePeer;
  final List<RTCDataChannel> _dataChannels = [];

  bool _closed = false;

  /// Serial gate for SDP-mutating operations
  /// (`setLocalDescription` / `setRemoteDescription`). Two simultaneous
  /// calls would otherwise both pass `_expectSignalingIn` from the
  /// `stable` state and both try to advance the signaling-state
  /// machine, corrupting `_pendingLocalDescription`.
  Future<void> _sdpQueue = Future<void>.value();

  Future<T> _serializeSdp<T>(Future<T> Function() body) {
    final next = _sdpQueue.then((_) => body());
    // Swallow errors on the queue chain so one failure doesn't poison
    // every future SDP op; callers still receive the error via [next].
    _sdpQueue = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  // ---- Browser-style event callbacks. ---------------------------------

  /// Fired with each newly gathered local ICE candidate. The final call
  /// passes `null` to mark the end of gathering (matches the browser).
  void Function(RTCIceCandidate? candidate)? onIceCandidate;

  /// Fired when [iceConnectionState] changes.
  void Function(RTCIceConnectionState state)? onIceConnectionStateChange;

  /// Fired when [connectionState] changes.
  void Function(RTCPeerConnectionState state)? onConnectionStateChange;

  /// Fired when [signalingState] changes.
  void Function(RTCSignalingState state)? onSignalingStateChange;

  /// Fired when [iceGatheringState] changes.
  void Function(RTCIceGatheringState state)? onIceGatheringStateChange;

  /// Fired when the remote description introduces a track. Mirrors
  /// `RTCPeerConnection.ontrack`.
  void Function(RTCTrackEvent event)? onTrack;

  /// Fired when (re)negotiation is required (e.g. after [addTransceiver]).
  void Function()? onNegotiationNeeded;

  /// Fired when the remote peer creates a data channel via
  /// [createDataChannel]. Only relevant once SCTP is wired up.
  void Function(RTCDataChannel channel)? onDataChannel;

  /// Fired with inbound RTP that can't be attributed to a transceiver
  /// (see [RTCRtpDemuxPolicy.route]). When null, such packets are
  /// delivered to every receiving transceiver.
  void Function(Uint8List rtp)? onUnhandledRtp;

  final RtpDemuxer _demux = RtpDemuxer();
  final RtpStatsCollector _stats = RtpStatsCollector();

  /// RTP clock rate of [t]'s first codec (the one offers / answers prefer).
  static int _clockRate(RTCRtpTransceiver t) => t.codecs.isNotEmpty
      ? t.codecs.first.clockRate
      : (t.kind == MediaKind.video ? 90000 : 48000);

  RTCPeerConnection([RTCConfiguration? configuration])
      : _config = configuration ?? const RTCConfiguration();

  // ---- Identity / configuration ---------------------------------------

  RTCConfiguration getConfiguration() => _config;
  void setConfiguration(RTCConfiguration configuration) {
    _checkNotClosed();
    _config = configuration;
  }

  /// Returns the cert in use, generating a fresh self-signed P-256 one on
  /// the first call. Mirrors `RTCPeerConnection.generateCertificate`'s
  /// effect, but is synchronous.
  EcdsaCert get certificate {
    return _certificate ??=
        _config.certificate ?? generateSelfSignedCertificate();
  }

  String get _fingerprint =>
      _fingerprintHash ??= fp.fingerprint(certificate.cert);

  String get _ufrag => _iceUfrag ??= _randomToken(4);
  String get _pwd => _icePwd ??= _randomToken(22);

  IceDtlsParams get _identity => IceDtlsParams(
        iceUfrag: _ufrag,
        icePwd: _pwd,
        fingerprintHash: _fingerprint,
      );

  // ---- State accessors -------------------------------------------------

  RTCSessionDescription? get localDescription => _localDescription;
  RTCSessionDescription? get remoteDescription => _remoteDescription;
  RTCSessionDescription? get pendingLocalDescription =>
      _pendingLocalDescription;
  RTCSessionDescription? get pendingRemoteDescription =>
      _pendingRemoteDescription;
  RTCSessionDescription? get currentLocalDescription =>
      _currentLocalDescription;
  RTCSessionDescription? get currentRemoteDescription =>
      _currentRemoteDescription;

  RTCSignalingState get signalingState => _signalingState;
  RTCIceConnectionState get iceConnectionState => _iceConnectionState;
  RTCPeerConnectionState get connectionState => _connectionState;
  RTCIceGatheringState get iceGatheringState => _iceGatheringState;

  // ---- Transceivers / senders / receivers -----------------------------

  List<RTCRtpTransceiver> getTransceivers() => List.unmodifiable(_transceivers);
  List<RTCRtpSender> getSenders() =>
      _transceivers.map((t) => t.sender).toList(growable: false);
  List<RTCRtpReceiver> getReceivers() =>
      _transceivers.map((t) => t.receiver).toList(growable: false);

  /// Add a transceiver in the same way the browser does.
  ///
  /// [trackOrKind] may be a [MediaStreamTrack] or a [MediaKind].
  RTCRtpTransceiver addTransceiver({
    required Object trackOrKind,
    RTCRtpTransceiverDirection direction = RTCRtpTransceiverDirection.sendrecv,
    List<SdpCodec>? codecs,
    List<MediaStream> streams = const [],
  }) {
    _checkNotClosed();
    MediaStreamTrack? track;
    MediaKind kind;
    if (trackOrKind is MediaStreamTrack) {
      track = trackOrKind;
      kind = trackOrKind.kind;
    } else if (trackOrKind is MediaKind) {
      kind = trackOrKind;
    } else {
      throw ArgumentError.value(
          trackOrKind, 'trackOrKind', 'expected MediaStreamTrack or MediaKind');
    }

    final picked = codecs ?? _defaultCodecsFor(kind);
    if (picked.isEmpty) {
      throw StateError(
          'No codecs available for $kind; pass `codecs:` or set them in '
          'RTCConfiguration.default${kind == MediaKind.video ? 'Video' : 'Audio'}Codecs.');
    }

    final t = RTCRtpTransceiver(
      kind: kind,
      codecs: List.unmodifiable(picked),
      direction: direction,
      sendTrack: track,
      streamIds: [for (final s in streams) s.id],
    );
    _transceivers.add(t);
    _installHooks(t);
    _scheduleNegotiationNeeded();
    return t;
  }

  /// Convenience that wraps [addTransceiver] in the browser's `addTrack`
  /// shape. Unlike the browser, every call creates a new transceiver — we
  /// don't try to reuse `recvonly` slots. [stream] sets the `msid` stream
  /// id.
  RTCRtpSender addTrack(MediaStreamTrack track, [MediaStream? stream]) {
    return addTransceiver(
      trackOrKind: track,
      streams: [if (stream != null) stream],
    ).sender;
  }

  void removeTrack(RTCRtpSender sender) {
    _checkNotClosed();
    for (final t in _transceivers) {
      if (identical(t.sender, sender)) {
        sender.track = null;
        if (t.direction == RTCRtpTransceiverDirection.sendrecv) {
          t.direction = RTCRtpTransceiverDirection.recvonly;
        } else if (t.direction == RTCRtpTransceiverDirection.sendonly) {
          t.direction = RTCRtpTransceiverDirection.inactive;
        }
        _scheduleNegotiationNeeded();
        return;
      }
    }
  }

  // ---- Offer / answer --------------------------------------------------

  /// Build a local offer. Does **not** mutate signaling state — call
  /// [setLocalDescription] to apply it. With [iceRestart] (or after
  /// [restartIce]) the offer carries fresh ICE credentials.
  Future<RTCSessionDescription> createOffer({bool iceRestart = false}) async {
    _checkNotClosed();
    if (_transceivers.isEmpty) {
      throw StateError(
          'createOffer needs at least one transceiver — call addTransceiver() first.');
    }
    if (iceRestart || _restartIcePending) {
      _regenerateIceCredentials();
      _restartIcePending = false;
    }
    final builder = SdpOfferBuilder(
      identity: _identity,
      streamId: _streamId,
      candidates: _hostCandidates(),
      extensions: _defaultExtensions,
    );
    for (var i = 0; i < _transceivers.length; i++) {
      final t = _transceivers[i];
      t.mid ??= '$i';
      final dir = _toSdpDirection(t.direction);
      final sender =
          dir == SdpDirection.sendrecv || dir == SdpDirection.sendonly
              ? _senderInfo(t)
              : null;
      if (t.kind == MediaKind.video) {
        builder.addVideo(
            mid: t.mid!,
            codecs: t.codecs,
            direction: dir,
            sender: sender,
            extensions: _extensionsFor(MediaKind.video));
      } else {
        builder.addAudio(
            mid: t.mid!,
            codecs: t.codecs,
            direction: dir,
            sender: sender,
            extensions: _extensionsFor(MediaKind.audio));
      }
    }
    return RTCSessionDescription(RTCSdpType.offer, builder.toSdp());
  }

  static const List<SdpRtpExtension> _defaultExtensions = [
    SdpRtpExtension(id: 1, uri: SdpRtpExtension.midUri),
    SdpRtpExtension(id: 2, uri: SdpRtpExtension.absSendTimeUri),
    SdpRtpExtension(id: 3, uri: SdpRtpExtension.transportCcUri),
  ];

  List<SdpRtpExtension> _extensionsFor(MediaKind kind) =>
      (kind == MediaKind.video
          ? _config.videoHeaderExtensions
          : _config.audioHeaderExtensions) ??
      _defaultExtensions;

  /// After an answer is applied, record the extension ids each section
  /// actually negotiated.
  void _applyNegotiatedExtensions(RTCSessionDescription answer) {
    final byMid = <String, Map<String, int>>{};
    for (final m in parseSdp(answer.sdp).mediaList) {
      final mid = m['mid']?.toString();
      if (mid == null) continue;
      byMid[mid] = {
        for (final e in (m['ext'] as List? ?? const []).cast<Map>())
          if (e['value'] is int) '${e['uri']}': e['value'] as int,
      };
    }
    for (final t in _transceivers) {
      final ext = byMid[t.mid];
      if (ext != null) t.negotiatedExtensions = Map.unmodifiable(ext);
    }
  }

  /// RTCP CNAME shared by every sender of this connection.
  String get cname => _cname;
  final String _cname = UuidV4().generate();

  SdpSenderInfo _senderInfo(RTCRtpTransceiver t) => SdpSenderInfo(
        ssrc: t.sender.ssrc,
        cname: _cname,
        streamId:
            t.sender.streamIds.isEmpty ? null : t.sender.streamIds.first,
        trackId: t.sender.track?.id,
      );

  /// Build an answer to the currently-set remote offer.
  Future<RTCSessionDescription> createAnswer() async {
    _checkNotClosed();
    final remote = _remoteDescription;
    if (remote == null || remote.type != RTCSdpType.offer) {
      throw StateError('createAnswer requires a remote offer to be set first.');
    }
    final offerMap = parseSdp(remote.sdp);
    if (_remoteIceRestart) {
      // RFC 8445 §9: answer a remote ICE restart with new credentials too.
      _regenerateIceCredentials();
      _remoteIceRestart = false;
    }
    // Transceivers were already aligned in setRemoteDescription, but call
    // it again here to be safe in case the caller mutated state.
    _alignTransceiversWithOffer(offerMap);

    // Each section answers from its own transceiver's codecs (W3C); the
    // pooled list only covers sections without one.
    final supported = <SdpCodec>[];
    final perMid = <String, List<SdpCodec>>{};
    final senders = <String, SdpSenderInfo>{};
    for (final t in _transceivers) {
      supported.addAll(t.codecs);
      final mid = t.mid;
      if (mid == null) continue;
      perMid[mid] = t.codecs;
      if (t.direction == RTCRtpTransceiverDirection.sendrecv ||
          t.direction == RTCRtpTransceiverDirection.sendonly) {
        senders[mid] = _senderInfo(t);
      }
    }
    final answer = SdpAnswerBuilder(
      offer: offerMap,
      identity: _identity,
      supportedCodecs: supported,
      codecsForMid: perMid,
      sendersForMid: senders,
      // With an active ICE agent we also drive DTLS (client) when the
      // offerer leaves the role open, so a passive pure-Dart offerer works.
      dtlsRole: _iceAgent != null ? DtlsSetup.active : DtlsSetup.passive,
      extensionsForKind: {
        'audio': {for (final e in _extensionsFor(MediaKind.audio)) e.uri},
        'video': {
          for (final e in _extensionsFor(MediaKind.video)) e.uri,
          if (_config.acceptSimulcast) ...const [
            SdpRtpExtension.ridUri,
            SdpRtpExtension.repairedRidUri,
          ],
        },
      },
      acceptSimulcast: _config.acceptSimulcast,
      candidates: _hostCandidates(),
      streamId: _streamId,
    ).toSdp();
    return RTCSessionDescription(RTCSdpType.answer, answer);
  }

  /// One host candidate per advertised address (see [bind]), or `[]` if
  /// [bind] hasn't been called yet. Browsers can connect immediately to
  /// whatever ships in the SDP and don't need trickle to make ICE succeed.
  List<IceCandidate> _hostCandidates() {
    final t = _transport;
    if (t == null) return const [];
    if (_iceAgent != null) {
      return [
        for (final c in _agentCandidates)
          if (_parseIceCandidate(c) case final parsed?) parsed,
      ];
    }
    const componentId = 1;
    return [
      for (var i = 0; i < _hostAddresses.length; i++)
        IceCandidate(
          // The first keeps foundation 1; srflx candidates use 2, 3, ….
          foundation: i == 0 ? '1' : 'h$i',
          component: componentId,
          transport: 'udp',
          priority: _hostPriority(i),
          address: _hostAddresses[i].address,
          port: t.port,
          type: 'host',
        ),
    ];
  }

  /// RFC 8445 §5.1.2.1 host priority; earlier addresses are preferred.
  static int _hostPriority(int index) {
    const typePref = 126; // host
    const componentId = 1;
    final localPref = 65535 - index;
    return (typePref << 24) | (localPref << 8) | (256 - componentId);
  }

  /// Addresses advertised as host candidates, fixed by [bind].
  List<InternetAddress> _hostAddresses = const [];

  static bool _isWildcard(InternetAddress a) =>
      a.address == '0.0.0.0' || a.address == '::';

  /// Non-loopback interface addresses of [type]; loopback if there are none.
  static Future<List<InternetAddress>> _interfaceAddresses(
      InternetAddressType type) async {
    final out = <InternetAddress>[];
    try {
      for (final i in await NetworkInterface.list(
          type: type, includeLoopback: false, includeLinkLocal: false)) {
        out.addAll(i.addresses);
      }
    } on SocketException {
      // Interface enumeration unavailable: fall back to loopback below.
    }
    if (out.isNotEmpty) return out;
    return [
      type == InternetAddressType.IPv6
          ? InternetAddress.loopbackIPv6
          : InternetAddress.loopbackIPv4,
    ];
  }

  /// Apply a *local* description, advancing the signaling state machine
  /// per https://www.w3.org/TR/webrtc/#set-the-rtcsessiondescription.
  Future<void> setLocalDescription(RTCSessionDescription description) {
    return _serializeSdp(() => _setLocalDescriptionLocked(description));
  }

  Future<void> _setLocalDescriptionLocked(
      RTCSessionDescription description) async {
    _checkNotClosed();
    switch (description.type) {
      case RTCSdpType.offer:
        _expectSignalingIn({
          RTCSignalingState.stable,
          RTCSignalingState.haveLocalOffer,
        });
        _pendingLocalDescription = description;
        _setSignalingState(RTCSignalingState.haveLocalOffer);
        break;
      case RTCSdpType.answer:
        _expectSignalingIn({
          RTCSignalingState.haveRemoteOffer,
          RTCSignalingState.haveLocalPranswer,
        });
        _currentLocalDescription = description;
        _currentRemoteDescription = _remoteDescription;
        _pendingLocalDescription = null;
        _pendingRemoteDescription = null;
        _setSignalingState(RTCSignalingState.stable);
        _applyNegotiatedExtensions(description);
        break;
      case RTCSdpType.pranswer:
        _expectSignalingIn({
          RTCSignalingState.haveRemoteOffer,
          RTCSignalingState.haveLocalPranswer,
        });
        _pendingLocalDescription = description;
        _setSignalingState(RTCSignalingState.haveLocalPranswer);
        break;
      case RTCSdpType.rollback:
        _rollback(local: true);
        return;
    }
    _localDescription = description;
    _syncStunPassword();
    _reconfigureDemux();
    _bumpIceGatheringStarted();
  }

  /// Apply a *remote* description.
  Future<void> setRemoteDescription(RTCSessionDescription description) {
    return _serializeSdp(() => _setRemoteDescriptionLocked(description));
  }

  Future<void> _setRemoteDescriptionLocked(
      RTCSessionDescription description) async {
    _checkNotClosed();
    switch (description.type) {
      case RTCSdpType.offer:
        _expectSignalingIn({
          RTCSignalingState.stable,
          RTCSignalingState.haveRemoteOffer,
        });
        _pendingRemoteDescription = description;
        final parsed = parseSdp(description.sdp);
        _noteRemoteIceUfrag(parsed);
        // Synthesize matching transceivers for unknown remote sections so
        // ontrack fires correctly below.
        _alignTransceiversWithOffer(parsed);
        _setSignalingState(RTCSignalingState.haveRemoteOffer);
        break;
      case RTCSdpType.answer:
        _expectSignalingIn({
          RTCSignalingState.haveLocalOffer,
          RTCSignalingState.haveRemotePranswer,
        });
        _currentRemoteDescription = description;
        _currentLocalDescription = _localDescription;
        _pendingLocalDescription = null;
        _pendingRemoteDescription = null;
        _setSignalingState(RTCSignalingState.stable);
        _applyNegotiatedExtensions(description);
        // Only the first negotiation moves the connection forward; a
        // renegotiation of a live connection must not regress its state.
        if (_iceConnectionState == RTCIceConnectionState.newState) {
          _setIceConnectionState(RTCIceConnectionState.checking);
        }
        if (_connectionState == RTCPeerConnectionState.newState) {
          _setConnectionState(RTCPeerConnectionState.connecting);
        }
        break;
      case RTCSdpType.pranswer:
        _expectSignalingIn({
          RTCSignalingState.haveLocalOffer,
          RTCSignalingState.haveRemotePranswer,
        });
        _pendingRemoteDescription = description;
        _setSignalingState(RTCSignalingState.haveRemotePranswer);
        break;
      case RTCSdpType.rollback:
        _rollback(local: false);
        return;
    }
    _remoteDescription = description;
    _reconfigureDemux();
    _fireTrackEventsForRemote(description);
    if (_iceAgent != null) _startActiveIce(description);
  }

  /// Add a remote ICE candidate. Passing null marks "no more candidates".
  Future<void> addIceCandidate(RTCIceCandidate? candidate) async {
    _checkNotClosed();
    if (candidate == null) {
      // End-of-candidates marker. Real implementations would forward this
      // to the ICE agent.
      return;
    }
    if (_remoteDescription == null) {
      throw StateError('addIceCandidate requires a remote description.');
    }
    // With an active agent the candidate is paired and checked; the
    // passive transport needs nothing (the remote agent checks us).
    _iceAgent?.addRemoteCandidate(candidate.candidate);
  }

  // ---- Transport binding ---------------------------------------------

  /// Bind the local UDP socket on [address]:[port] and start the
  /// ICE/DTLS/SRTP transport. Emits `host` candidates via
  /// [onIceCandidate] and advances [connectionState] to `connected` when
  /// DTLS completes for the first peer.
  ///
  /// Host candidates advertise, in order of preference: [announceAddresses],
  /// else [announceAddress], else [address] itself — or, when [address] is
  /// a wildcard (`0.0.0.0` / `::`), every non-loopback interface address of
  /// that family.
  ///
  /// [stunPassword] is the ICE pwd used by the embedded STUN server to
  /// validate inbound binding requests. Defaults to the local [_pwd].
  Future<RtcUdpTransport> bind(
    InternetAddress address,
    int port, {
    String? stunPassword,
    InternetAddress? announceAddress,
    List<InternetAddress>? announceAddresses,
  }) async {
    _checkNotClosed();
    if (_transport != null) {
      throw StateError('RTCPeerConnection is already bound.');
    }
    final transport = await RtcUdpTransport.bind(
      address,
      port,
      certificate: certificate,
      stunPassword: stunPassword ?? _pwd,
    );
    _customStunPassword = stunPassword != null;
    return _attachTransport(transport,
        announceAddress: announceAddress,
        announceAddresses: announceAddresses);
  }

  /// Like [bind], but share [mux]'s socket (one media port for many
  /// connections); inbound traffic is routed here by this connection's ICE
  /// ufrag. Closing this connection leaves the mux open.
  Future<RtcUdpTransport> bindMux(
    RtcUdpMux mux, {
    InternetAddress? announceAddress,
    List<InternetAddress>? announceAddresses,
  }) async {
    _checkNotClosed();
    if (_transport != null) {
      throw StateError('RTCPeerConnection is already bound.');
    }
    final transport = mux.createTransport(
      localUfrag: _ufrag,
      certificate: certificate,
      stunPassword: _pwd,
    );
    _customStunPassword = false;
    return _attachTransport(transport,
        announceAddress: announceAddress,
        announceAddresses: announceAddresses);
  }

  Future<RtcUdpTransport> _attachTransport(
    RtcUdpTransport transport, {
    InternetAddress? announceAddress,
    List<InternetAddress>? announceAddresses,
    bool emitCandidates = true,
  }) async {
    // One RTCPeerConnection = one remote ICE agent, so a nominated new
    // path always belongs to the existing DTLS association.
    transport.migrateOnNomination = true;
    _transport = transport;
    _announceAddress = announceAddress;
    _hostAddresses = List.unmodifiable(announceAddresses != null &&
            announceAddresses.isNotEmpty
        ? announceAddresses
        : announceAddress != null
            ? [announceAddress]
            : _isWildcard(transport.address)
                ? await _interfaceAddresses(transport.address.type)
                : [transport.address]);

    transport
      ..onPeer = _onTransportPeer
      ..onSecure = _onTransportSecure
      ..onRtp = _onTransportRtp
      ..onRtcp = _onTransportRtcp;

    // An active ICE agent gathers (and announces) the candidates itself.
    if (!emitCandidates) return transport;

    final hostMid =
        _transceivers.isNotEmpty ? (_transceivers.first.mid ?? '0') : '0';
    final hostCands = [
      for (final c in _hostCandidates())
        RTCIceCandidate(
          candidate: 'candidate:${c.foundation} 1 udp ${c.priority} '
              '${c.address} ${transport.port} typ host',
          sdpMid: hostMid,
          sdpMLineIndex: 0,
          usernameFragment: _ufrag,
        ),
    ];
    _setIceGatheringState(RTCIceGatheringState.gathering);
    scheduleMicrotask(() {
      if (_closed) return;
      for (final c in hostCands) {
        onIceCandidate?.call(c);
      }
      // Continue gathering server-reflexive candidates from the configured
      // STUN servers; emit end-of-candidates once they all settle.
      unawaited(_gatherStunReflexive(transport, hostMid));
    });

    return transport;
  }

  /// Iterate every `stun:` URL in [_config.iceServers], send a Binding
  /// Request from the bound media socket, and emit a server-reflexive
  /// `RTCIceCandidate` for each successful response. Always emits the
  /// `null` end-of-candidates sentinel and advances [iceGatheringState] to
  /// `complete` when finished, even if every query fails.
  Future<void> _gatherStunReflexive(
    RtcUdpTransport transport,
    String mid,
  ) async {
    final servers = <_StunServerEndpoint>[];
    for (final s in _config.iceServers) {
      for (final url in s.urls) {
        final ep = _StunServerEndpoint.parse(url);
        if (ep != null) servers.add(ep);
      }
    }

    // RFC 5245 srflx priority for component 1.
    const typePref = 100; // srflx
    const localPref = 65535;
    const componentId = 1;
    final priority = (typePref << 24) | (localPref << 8) | (256 - componentId);

    var foundation = 2;
    final futures = <Future<void>>[];
    for (final ep in servers) {
      futures.add(() async {
        try {
          final addresses = await InternetAddress.lookup(ep.host);
          if (addresses.isEmpty) return;
          final mapped =
              await transport.queryStunBinding(addresses.first, ep.port);
          if (_closed) return;
          final relAddr = _hostAddresses.isEmpty
              ? (_announceAddress ?? transport.address).address
              : _hostAddresses.first.address;
          final cand = RTCIceCandidate(
            candidate: 'candidate:${foundation++} $componentId udp $priority '
                '${mapped.ip.address} ${mapped.port} typ srflx '
                'raddr $relAddr rport ${transport.port}',
            sdpMid: mid,
            sdpMLineIndex: 0,
            usernameFragment: _ufrag,
          );
          onIceCandidate?.call(cand);
        } catch (_) {
          // Swallow per-server errors; one bad STUN shouldn't block the
          // rest of gathering.
        }
      }());
    }

    await Future.wait(futures);
    if (_closed) return;
    onIceCandidate?.call(null);
    _setIceGatheringState(RTCIceGatheringState.complete);
  }

  /// Returns the currently bound transport, or null.
  RtcUdpTransport? get transport => _transport;

  // ---- Active ICE (client role) ---------------------------------------

  RTCIceAgent? _iceAgent;
  final List<String> _agentCandidates = [];
  bool _activeIceStarted = false;
  bool _dtlsClientStarted = false;

  /// Like [bind], but [agent] drives ICE as the *controlling* agent:
  /// it gathers the local candidates (host, srflx, relay — as configured
  /// on the agent), checks the remote ones from the remote description and
  /// [addIceCandidate], and selects the pair media flows on. When the
  /// remote side is the DTLS server (`a=setup:passive`, or an offer that
  /// leaves the role open — answers then say `a=setup:active`) this
  /// connection runs the DTLS client handshake on the selected pair.
  ///
  /// Use this to connect to another pure-Dart endpoint (which only answers
  /// checks) or to any ICE-Lite server. ICE restart is not supported in
  /// this mode. Binds [address] (default: any IPv4) on [port] (default:
  /// ephemeral); host candidates announce [announceAddresses] (default:
  /// every non-loopback interface).
  Future<RtcUdpTransport> bindWithIceAgent(
    RTCIceAgent agent, {
    InternetAddress? address,
    int port = 0,
    List<InternetAddress>? announceAddresses,
  }) async {
    _checkNotClosed();
    if (_transport != null) {
      throw StateError('RTCPeerConnection is already bound.');
    }
    final transport = await RtcUdpTransport.bind(
      address ?? InternetAddress.anyIPv4,
      port,
      certificate: certificate,
      stunPassword: _pwd,
    );
    _iceAgent = agent;
    transport.iceAgent = agent;
    await _attachTransport(transport,
        announceAddresses: announceAddresses, emitCandidates: false);
    // The agent selects one remote path; it never migrates a server peer.
    transport.migrateOnNomination = false;

    final mid =
        _transceivers.isNotEmpty ? (_transceivers.first.mid ?? '0') : '0';
    agent
      ..onLocalCandidate = (c) {
        if (_closed) return;
        if (c == null) {
          onIceCandidate?.call(null);
          _setIceGatheringState(RTCIceGatheringState.complete);
          return;
        }
        final line = c.startsWith('candidate:') ? c : 'candidate:$c';
        _agentCandidates.add(line);
        onIceCandidate?.call(RTCIceCandidate(
          candidate: line,
          sdpMid: mid,
          sdpMLineIndex: 0,
          usernameFragment: _ufrag,
        ));
      }
      ..onSelectedPair = _onAgentSelectedPair
      ..onRelayedPacket = (data, from, fromPort) {
        _transport?.handleRelayedDatagram(data, from, fromPort);
      }
      ..attach(
        socket: transport.socket,
        localUfrag: _ufrag,
        localPwd: _pwd,
        hostAddresses: _hostAddresses,
      );
    _setIceGatheringState(RTCIceGatheringState.gathering);
    agent.gather();
    return transport;
  }

  /// Hands the remote ICE parameters and candidates to the agent and
  /// decides the DTLS role, once per connection.
  void _startActiveIce(RTCSessionDescription remote) {
    final agent = _iceAgent!;
    final parsed = parseSdp(remote.sdp);
    final media = parsed.mediaList;
    String? attr(String key) {
      final v = parsed[key] ?? (media.isEmpty ? null : media.first[key]);
      return v?.toString();
    }

    final firstStart = !_activeIceStarted;
    if (!_activeIceStarted) {
      final ufrag = attr('iceUfrag');
      final pwd = attr('icePwd');
      if (ufrag == null || pwd == null) return;
      _activeIceStarted = true;
      agent.setRemoteParameters(
          ufrag: ufrag, pwd: pwd, iceLite: parsed['icelite'] != null);
    }
    final seen = <String>{};
    for (final m in media) {
      for (final c in (m['candidates'] as List? ?? const []).cast<Map>()) {
        final line = 'candidate:${c['foundation']} ${c['component']} '
            '${c['transport']} ${c['priority']} ${c['ip']} ${c['port']} '
            'typ ${c['type']}';
        if (seen.add('${c['ip']}:${c['port']}:${c['transport']}')) {
          agent.addRemoteCandidate(line);
        }
      }
    }
    // Renegotiation keeps the established transport and its state.
    if (!firstStart) return;
    _setIceConnectionState(RTCIceConnectionState.checking);
    _setConnectionState(RTCPeerConnectionState.connecting);
    // A pair may already have been selected (trickled candidates).
    final pending = _pendingSelectedPair;
    if (pending != null) _onAgentSelectedPair(pending.$1, pending.$2);
  }

  (InternetAddress, int)? _pendingSelectedPair;

  /// We are the DTLS client unless the remote claimed it (`active`).
  bool get _isDtlsClient {
    final remote = _remoteDescription;
    if (remote == null) return false;
    final parsed = parseSdp(remote.sdp);
    final media = parsed.mediaList;
    final setup =
        (parsed['setup'] ?? (media.isEmpty ? null : media.first['setup']))
            ?.toString();
    return setup != 'active';
  }

  void _onAgentSelectedPair(InternetAddress address, int port) {
    final transport = _transport;
    final agent = _iceAgent;
    if (_closed || transport == null || agent == null) return;
    if (_remoteDescription == null) {
      _pendingSelectedPair = (address, port);
      return;
    }
    // A DTLS server waits for the remote client's ClientHello on the pair.
    if (!_isDtlsClient || _dtlsClientStarted) return;
    _dtlsClientStarted = true;
    unawaited(transport
        .connectDtlsClient(address, port, send: (d) => agent.send(d))
        .then<void>((_) {}, onError: (Object e) {
      if (_closed) return;
      _setIceConnectionState(RTCIceConnectionState.failed);
      _setConnectionState(RTCPeerConnectionState.failed);
    }));
  }

  /// Parses an SDP `candidate:` line into the offer/answer builder's form.
  static IceCandidate? _parseIceCandidate(String line) {
    final v = line.startsWith('a=') ? line.substring(2) : line;
    final m = RegExp(r'^candidate:(\S+) (\d+) (\S+) (\d+) (\S+) (\d+) typ (\S+)')
        .firstMatch(v);
    if (m == null) return null;
    return IceCandidate(
      foundation: m[1]!,
      component: int.parse(m[2]!),
      transport: m[3]!.toLowerCase(),
      priority: int.parse(m[4]!),
      address: m[5]!,
      port: int.parse(m[6]!),
      type: m[7]!,
    );
  }

  /// First successfully-secured remote peer. Currently the only peer
  /// surfaced — multi-peer broadcast lives at the [RtcUdpTransport] layer.
  RtcPeerTransport? get activePeer => _activePeer;

  // ---- Data channels --------------------------------------------------

  /// Create a data channel. Returns immediately; the channel transitions
  /// to `open` once the underlying DTLS transport is connected.
  RTCDataChannel createDataChannel(String label, [RTCDataChannelInit? init]) {
    _checkNotClosed();
    final ch = RTCDataChannel(label, init);
    _dataChannels.add(ch);
    if (_connectionState == RTCPeerConnectionState.connected) {
      ch.markOpen();
    }
    _scheduleNegotiationNeeded();
    return ch;
  }

  /// Snapshot of the data channels created on this connection.
  List<RTCDataChannel> get dataChannels => List.unmodifiable(_dataChannels);

  // ---- Stats ----------------------------------------------------------

  /// Returns a stats report covering the active peer + sender/receiver
  /// byte counters. The shape mirrors the W3C `RTCStatsReport`.
  Future<RTCStatsReport> getStats() async {
    final stats = <String, RTCStats>{};
    final pc = RTCStats(
      type: 'peer-connection',
      id: 'pc',
      values: {
        'connectionState': _connectionState.name,
        'iceConnectionState': _iceConnectionState.name,
        'signalingState': _signalingState.name,
        'dataChannelsOpened': _dataChannels
            .where((c) => c.readyState == RTCDataChannelState.open)
            .length,
        'dataChannelsClosed': _dataChannels
            .where((c) => c.readyState == RTCDataChannelState.closed)
            .length,
      },
    );
    stats[pc.id] = pc;

    final peer = _activePeer;
    if (peer != null) {
      stats['outbound-rtp'] = RTCStats(
        type: 'outbound-rtp',
        id: 'outbound-rtp',
        values: {
          'packetsSent': peer.packetsSent,
          'bytesSent': peer.bytesSent,
        },
      );
      stats['inbound-rtp'] = RTCStats(
        type: 'inbound-rtp',
        id: 'inbound-rtp',
        values: {
          'packetsReceived': peer.packetsReceived,
          'bytesReceived': peer.bytesReceived,
        },
      );
      stats['transport'] = RTCStats(
        type: 'transport',
        id: 'transport',
        values: {
          'remoteAddress': peer.remoteAddress.address,
          'remotePort': peer.remotePort,
          'dtlsState': peer.isSecure ? 'connected' : 'connecting',
        },
      );
    }
    for (final s in _stats.snapshot()) {
      stats[s.id] = s;
    }
    return RTCStatsReport(stats);
  }

  /// Fully tear the connection down. After this, every method throws.
  void close() {
    if (_closed) return;
    _closed = true;
    for (final t in _transceivers) {
      t.stop();
    }
    for (final ch in _dataChannels) {
      ch.close();
    }
    unawaited(_transport?.close());
    _transport = null;
    _iceAgent?.close();
    _iceAgent = null;
    _activePeer = null;
    _setSignalingState(RTCSignalingState.closed);
    _setIceConnectionState(RTCIceConnectionState.closed);
    _setConnectionState(RTCPeerConnectionState.closed);
  }

  // ---- Internals -------------------------------------------------------

  List<SdpCodec> _defaultCodecsFor(MediaKind k) => k == MediaKind.video
      ? _config.defaultVideoCodecs
      : _config.defaultAudioCodecs;

  SdpDirection _toSdpDirection(RTCRtpTransceiverDirection d) {
    switch (d) {
      case RTCRtpTransceiverDirection.sendrecv:
        return SdpDirection.sendrecv;
      case RTCRtpTransceiverDirection.sendonly:
        return SdpDirection.sendonly;
      case RTCRtpTransceiverDirection.recvonly:
        return SdpDirection.recvonly;
      case RTCRtpTransceiverDirection.inactive:
      case RTCRtpTransceiverDirection.stopped:
        return SdpDirection.inactive;
    }
  }

  void _alignTransceiversWithOffer(Map<String, dynamic> offerMap) {
    final remoteMedia = offerMap.mediaList;
    for (var i = 0; i < remoteMedia.length; i++) {
      final m = remoteMedia[i];
      final type = (m['type'] as String?) ?? '';
      final mid = m['mid']?.toString() ?? '$i';
      final kind = type == 'video' ? MediaKind.video : MediaKind.audio;

      RTCRtpTransceiver? match;
      for (final t in _transceivers) {
        if (t.mid == mid) {
          match = t;
          break;
        }
      }
      match ??= _firstUnmatchedFor(kind);

      if (match == null) {
        // No local transceiver — synthesize a recvonly one so the answer
        // can mirror the section.
        final defaults = _defaultCodecsFor(kind);
        match = RTCRtpTransceiver(
          kind: kind,
          codecs: List.unmodifiable(
              defaults.isEmpty ? [_fallbackCodec(kind)] : defaults),
          direction: RTCRtpTransceiverDirection.recvonly,
        );
        _transceivers.add(match);
        _installHooks(match);
      }
      match.mid ??= mid;
    }
  }

  RTCRtpTransceiver? _firstUnmatchedFor(MediaKind kind) {
    for (final t in _transceivers) {
      if (t.kind == kind && t.mid == null) return t;
    }
    return null;
  }

  SdpCodec _fallbackCodec(MediaKind kind) =>
      kind == MediaKind.video ? Vp8Codec() : PcmuCodec();

  /// Transceivers whose remote side currently sends; `onTrack` fires when
  /// one joins this set.
  final Set<RTCRtpTransceiver> _remoteSending = {};

  void _fireTrackEventsForRemote(RTCSessionDescription description) {
    if (description.type == RTCSdpType.rollback) return;
    final sections = <String, Map<String, dynamic>>{};
    for (final m in parseSdp(description.sdp).mediaList) {
      final mid = m['mid']?.toString();
      if (mid != null) sections[mid] = m;
    }
    for (final t in _transceivers) {
      final m = t.mid == null ? null : sections[t.mid];
      final remoteDir = '${m?['direction'] ?? 'sendrecv'}';
      final receiving = m != null &&
          '${m['port']}' != '0' &&
          (remoteDir == 'sendrecv' || remoteDir == 'sendonly') &&
          (t.direction == RTCRtpTransceiverDirection.sendrecv ||
              t.direction == RTCRtpTransceiverDirection.recvonly);
      if (!receiving) {
        _remoteSending.remove(t);
        continue;
      }
      if (!_remoteSending.add(t)) continue;

      // `a=msid:<stream> <track>`; "-" means no stream.
      final msid = '${m['msid'] ?? ''}'.trim().split(' ');
      final streamId =
          msid.first.isNotEmpty && msid.first != '-' ? msid.first : _streamId;
      t.receiver.track ??= MediaStreamTrack(
          kind: t.kind, id: msid.length > 1 ? msid[1] : null);
      final rids = _config.acceptSimulcast
          ? [
              for (final r in (m['rids'] as List? ?? const []).cast<Map>())
                if (r['direction'] == 'send') '${r['id']}',
            ]
          : const <String>[];
      t.receiver.rids = List.unmodifiable(rids);
      final stream = MediaStream(id: streamId);
      if (rids.isEmpty) {
        onTrack?.call(RTCTrackEvent(
          track: t.receiver.track!,
          receiver: t.receiver,
          transceiver: t,
          streams: [stream],
        ));
        continue;
      }
      for (final rid in rids) {
        onTrack?.call(RTCTrackEvent(
          track: MediaStreamTrack(
              kind: t.kind, id: '${t.receiver.track!.id}:$rid'),
          receiver: t.receiver,
          transceiver: t,
          streams: [stream],
          rid: rid,
        ));
      }
    }
  }

  void _rollback({required bool local}) {
    if (local) {
      _pendingLocalDescription = null;
    } else {
      _pendingRemoteDescription = null;
    }
    _setSignalingState(RTCSignalingState.stable);
  }

  void _expectSignalingIn(Set<RTCSignalingState> allowed) {
    if (!allowed.contains(_signalingState)) {
      throw StateError('Invalid signaling state $_signalingState; '
          'expected one of $allowed');
    }
  }

  void _setSignalingState(RTCSignalingState s) {
    if (_signalingState == s) return;
    _signalingState = s;
    onSignalingStateChange?.call(s);
  }

  void _setIceConnectionState(RTCIceConnectionState s) {
    if (_iceConnectionState == s) return;
    _iceConnectionState = s;
    onIceConnectionStateChange?.call(s);
  }

  void _setConnectionState(RTCPeerConnectionState s) {
    if (_connectionState == s) return;
    _connectionState = s;
    onConnectionStateChange?.call(s);
  }

  void _setIceGatheringState(RTCIceGatheringState s) {
    if (_iceGatheringState == s) return;
    _iceGatheringState = s;
    onIceGatheringStateChange?.call(s);
  }

  void _bumpIceGatheringStarted() {
    // If a transport is bound, [bind] handles candidate emission.
    if (_transport != null) return;
    if (_iceGatheringState == RTCIceGatheringState.newState) {
      _setIceGatheringState(RTCIceGatheringState.gathering);
      // Fire the end-of-candidates sentinel asynchronously so call sites
      // see at least one onIceCandidate(null) callback even before real
      // gathering is wired up.
      scheduleMicrotask(() {
        if (_closed) return;
        onIceCandidate?.call(null);
        _setIceGatheringState(RTCIceGatheringState.complete);
      });
    }
  }

  // ---- Transport callbacks -------------------------------------------

  void _onTransportPeer(RtcPeerTransport peer) {
    _setIceConnectionState(RTCIceConnectionState.checking);
    _setConnectionState(RTCPeerConnectionState.connecting);
  }

  void _onTransportSecure(RtcPeerTransport peer) {
    _activePeer ??= peer;
    // Install the per-sender hooks so RTCRtpSender.send actually flows.
    for (final t in _transceivers) {
      _installHooks(t);
    }
    _setIceConnectionState(RTCIceConnectionState.connected);
    _setConnectionState(RTCPeerConnectionState.connected);
    for (final ch in _dataChannels) {
      ch.markOpen();
    }
  }

  void _onTransportRtp(RtcPeerTransport peer, Uint8List rtp) {
    if (_config.rtpDemux == RTCRtpDemuxPolicy.broadcast) {
      for (final t in _transceivers) {
        t.receiver.deliverRtp(rtp);
      }
      return;
    }
    final target = _demux.routeRtp(rtp);
    if (target != null) {
      _stats.onRtpReceived(rtp,
          kind: target.kind.name,
          clockRate: _clockRate(target),
          mid: target.mid,
          rid: _demux.lastRid);
      target.receiver.deliverRtp(rtp);
      final rid = _demux.lastRid;
      if (rid != null && target.receiver.rids.contains(rid)) {
        target.receiver.deliverRtpForRid(rid, rtp);
      }
      return;
    }
    final unhandled = onUnhandledRtp;
    if (unhandled != null) {
      unhandled(rtp);
      return;
    }
    // Before negotiation (or with every section rejected) there is nothing
    // to route against: keep the legacy delivery.
    final fallback =
        _demux.receiving.isNotEmpty ? _demux.receiving : _transceivers;
    for (final t in fallback) {
      t.receiver.deliverRtp(rtp);
    }
  }

  void _onTransportRtcp(RtcPeerTransport peer, Uint8List rtcp) {
    _stats.onRtcpReceived(rtcp);
    if (_config.rtpDemux == RTCRtpDemuxPolicy.broadcast) {
      for (final t in _transceivers) {
        t.receiver.deliverRtcp(rtcp);
      }
      return;
    }
    final routes = _demux.routeRtcp(rtcp);
    var routedParts = 0;
    for (final parts in routes.toReceiver.values) {
      routedParts += parts.length;
    }
    for (final parts in routes.toSender.values) {
      routedParts += parts.length;
    }

    for (final e in routes.toSender.entries) {
      e.key.sender.deliverRtcp(_concat(e.value));
    }
    // Receivers also see feedback for their own transceiver's sender, as
    // they did before routing existed.
    final targets = {...routes.toReceiver.keys, ...routes.toSender.keys};
    for (final t in targets) {
      final parts = [...?routes.toReceiver[t], ...?routes.toSender[t]];
      final everything = routes.unrouted.isEmpty && parts.length == routedParts;
      t.receiver.deliverRtcp(everything ? rtcp : _concat(parts));
    }
    if (routes.unrouted.isNotEmpty) {
      final rest = _concat(routes.unrouted);
      for (final t in _transceivers) {
        t.receiver.deliverRtcp(rest);
      }
    }
  }

  bool _restartIcePending = false;
  bool _remoteIceRestart = false;
  String? _lastRemoteUfrag;
  bool _customStunPassword = false;

  /// Request an ICE restart: fires negotiation-needed, and the next
  /// [createOffer] carries fresh ICE credentials.
  void restartIce() {
    _checkNotClosed();
    _restartIcePending = true;
    _scheduleNegotiationNeeded();
  }

  void _regenerateIceCredentials() {
    _iceUfrag = _randomToken(4);
    _icePwd = _randomToken(22);
  }

  /// A remote offer whose ice-ufrag differs from the previous one is an
  /// ICE restart.
  void _noteRemoteIceUfrag(Map<String, dynamic> sdp) {
    final media = sdp.mediaList;
    final ufrag =
        sdp['iceUfrag'] ?? (media.isEmpty ? null : media.first['iceUfrag']);
    if (ufrag == null) return;
    final u = '$ufrag';
    if (_lastRemoteUfrag != null && _lastRemoteUfrag != u) {
      _remoteIceRestart = true;
    }
    _lastRemoteUfrag = u;
  }

  /// Keep the transport's STUN password (and, for a mux, its routing ufrag)
  /// equal to the applied local ICE credentials, unless [bind] pinned a
  /// password.
  void _syncStunPassword() {
    final t = _transport;
    if (t == null) return;
    if (!_customStunPassword) t.stunPassword = _pwd;
    if (t.localUfrag != null) t.localUfrag = _ufrag;
  }

  /// Wire [t]'s RTP/RTCP hooks to the secured peer. Called when DTLS
  /// completes and for every transceiver added afterwards, so tracks added
  /// by renegotiation can send too.
  void _installHooks(RTCRtpTransceiver t) {
    final p = _activePeer;
    if (p == null) return;
    t.sender.sendHook = (Uint8List rtp) async {
      final tr = _transport;
      if (tr == null) return false;
      _demux.noteSentRtp(t, rtp);
      final sent = await tr.sendRtp(p, rtp);
      if (sent) {
        _stats.onRtpSent(rtp,
            kind: t.kind.name, clockRate: _clockRate(t), mid: t.mid);
      }
      return sent;
    };
    Future<bool> rtcp(Uint8List b) async {
      final tr = _transport;
      if (tr == null) return false;
      final sent = await tr.sendRtcp(p, b);
      if (sent) _stats.onRtcpSent(b);
      return sent;
    }

    t.sender.rtcpHook = rtcp;
    t.receiver.rtcpHook = rtcp;
  }

  void _reconfigureDemux() {
    final local = _localDescription;
    final remote = _remoteDescription;
    _demux.configure(
      transceivers: _transceivers,
      local: local == null ? null : parseSdp(local.sdp),
      remote: remote == null ? null : parseSdp(remote.sdp),
    );
  }

  static Uint8List _concat(List<Uint8List> parts) {
    if (parts.length == 1) return parts.single;
    final b = BytesBuilder(copy: false);
    for (final p in parts) {
      b.add(p);
    }
    return b.toBytes();
  }

  bool _negotiationScheduled = false;
  void _scheduleNegotiationNeeded() {
    if (_negotiationScheduled || onNegotiationNeeded == null) return;
    _negotiationScheduled = true;
    scheduleMicrotask(() {
      _negotiationScheduled = false;
      if (_closed) return;
      onNegotiationNeeded?.call();
    });
  }

  void _checkNotClosed() {
    if (_closed) throw StateError('RTCPeerConnection is closed.');
  }

  static String _randomToken(int length) {
    // ICE ufrag/pwd alphabet from RFC 5245 §15.4.
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    final uuid = UuidV4().generate().replaceAll('-', '');
    final bytes = uuid.codeUnits;
    final buf = StringBuffer();
    for (var i = 0; i < length; i++) {
      buf.writeCharCode(alphabet.codeUnitAt(bytes[i % bytes.length] % 64));
    }
    return buf.toString();
  }
}

/// Parsed `stun:` / `stuns:` URL used for srflx candidate gathering.
///
/// Accepted forms (per RFC 7064):
///   `stun:host`          — defaults to port 3478
///   `stun:host:port`
///   `stuns:host[:port]`  — also recognised; transport is still UDP here
///                          since [RtcUdpTransport] is UDP-only.
///
/// `turn:` / `turns:` URLs are ignored — TURN allocation is not wired up
/// in this build.
class _StunServerEndpoint {
  final String host;
  final int port;
  const _StunServerEndpoint(this.host, this.port);

  static _StunServerEndpoint? parse(String url) {
    final colon = url.indexOf(':');
    if (colon <= 0) return null;
    final scheme = url.substring(0, colon).toLowerCase();
    if (scheme != 'stun' && scheme != 'stuns') return null;
    var rest = url.substring(colon + 1);
    // Strip any `?transport=...` query suffix.
    final q = rest.indexOf('?');
    if (q >= 0) rest = rest.substring(0, q);
    if (rest.isEmpty) return null;
    String host;
    int port;
    if (rest.startsWith('[')) {
      // IPv6 literal: [::1]:3478
      final close = rest.indexOf(']');
      if (close < 0) return null;
      host = rest.substring(1, close);
      final tail = rest.substring(close + 1);
      port = tail.startsWith(':')
          ? (int.tryParse(tail.substring(1)) ?? 3478)
          : 3478;
    } else {
      final hp = rest.split(':');
      host = hp[0];
      port = hp.length > 1 ? (int.tryParse(hp[1]) ?? 3478) : 3478;
    }
    if (host.isEmpty) return null;
    return _StunServerEndpoint(host, port);
  }
}
