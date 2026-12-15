// RTCIceAgent backed by turn_server's IceAgent: full RFC 8445 ICE
// (controlling), host / srflx (STUN) / relay (TURN) candidates, consent
// freshness — sharing the RTCPeerConnection's media socket.

import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:turn_server/turn_server.dart' as ts;

/// Makes a pure-Dart [RTCPeerConnection] the active (controlling) ICE
/// agent. Use with `RTCPeerConnection.bindWithIceAgent`:
///
/// ```dart
/// final pc = RTCPeerConnection(config);
/// await pc.bindWithIceAgent(TurnIceAgent(iceServers: [
///   ts.IceServer(urls: ['stun:stun.l.google.com:19302']),
///   ts.IceServer(urls: ['turn:turn.example:3478'],
///       username: 'u', credential: 'p'),
/// ]));
/// ```
class TurnIceAgent implements RTCIceAgent {
  TurnIceAgent({this.iceServers = const [], this.onError});

  /// STUN / TURN servers for srflx and relay candidates.
  final List<ts.IceServer> iceServers;

  /// Socket / TURN errors reported by the agent (they don't stop it).
  final void Function(Object error)? onError;

  ts.IceAgent? _agent;
  void Function(String? candidate)? _onLocalCandidate;
  void Function(InternetAddress address, int port)? _onSelectedPair;
  void Function(Uint8List data, InternetAddress address, int port)?
      _onRelayedPacket;

  /// The underlying agent (state, selected pair, stats), once attached.
  ts.IceAgent? get agent => _agent;

  @override
  set onLocalCandidate(void Function(String? candidate)? callback) =>
      _onLocalCandidate = callback;

  @override
  set onSelectedPair(
          void Function(InternetAddress address, int port)? callback) =>
      _onSelectedPair = callback;

  @override
  set onRelayedPacket(
          void Function(Uint8List data, InternetAddress address, int port)?
              callback) =>
      _onRelayedPacket = callback;

  @override
  void attach({
    required RawDatagramSocket socket,
    required String localUfrag,
    required String localPwd,
    required List<InternetAddress> hostAddresses,
  }) {
    if (_agent != null) throw StateError('TurnIceAgent already attached');
    final ipv4Hosts = [
      for (final a in hostAddresses)
        if (a.type == InternetAddressType.IPv4) a,
    ];
    final agent = ts.IceAgent(ts.IceAgentOptions(
      mode: 'full',
      controlling: true,
      trickle: true,
      ipv6: false,
      ufrag: localUfrag,
      pwd: localPwd,
      iceServers: iceServers,
      // The connection reads the socket and feeds us its STUN (handleStun).
      socket: ts.UdpIceSocket(socket),
      announcedAddresses: [
        for (final a in ipv4Hosts) ts.IceAnnouncedAddress(a.address),
      ],
    ));
    agent
      ..on('candidate', (ts.IceAgentCandidate? c) {
        if (c == null) {
          _onLocalCandidate?.call(null);
          return;
        }
        final line = ts.buildCandidateAttr(c);
        if (line.isNotEmpty) _onLocalCandidate?.call(line);
      })
      ..on('selectedpair', (ts.IcePair pair, ts.IcePair? previous) {
        final ip = InternetAddress.tryParse(pair.remote.ip);
        if (ip != null) _onSelectedPair?.call(ip, pair.remote.port);
      })
      // With a shared socket only relayed (TURN) data surfaces here: direct
      // DTLS / SRTP is read from the socket by the connection itself.
      ..on('packet', (Uint8List buf, ts.IceRemoteInfo rinfo, Object kind) {
        final ip = InternetAddress.tryParse(rinfo.address);
        if (ip != null) _onRelayedPacket?.call(buf, ip, rinfo.port);
      })
      ..on('error', (Object e) => onError?.call(e));
    _agent = agent;
  }

  @override
  void gather() => _agent?.gather();

  @override
  void setRemoteParameters(
          {required String ufrag, required String pwd, bool iceLite = false}) =>
      _agent?.setRemoteParameters(ufrag: ufrag, pwd: pwd, iceLite: iceLite);

  @override
  void addRemoteCandidate(String? candidate) =>
      _agent?.addRemoteCandidate(candidate);

  @override
  void handleStun(Uint8List data, InternetAddress address, int port) =>
      _agent?.handlePacket(
          data,
          ts.IceRemoteInfo(address.address, port,
              family: 'IPv4', size: data.length));

  @override
  bool send(Uint8List data) => _agent?.send(data) ?? false;

  @override
  void close() => _agent?.close();
}
