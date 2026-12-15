// Pluggable *active* ICE agent for an [RTCPeerConnection].
//
// By default a pure-Dart RTCPeerConnection is passive: it answers the remote
// agent's connectivity checks and runs the DTLS server side, which is what a
// browser expects from a server. Two pure-Dart endpoints (e.g. a Dart client
// and a Dart SFU) therefore never connect on their own. Binding with an
// [RTCIceAgent] (see `RTCPeerConnection.bindWithIceAgent`) makes the
// connection the controlling ICE agent and, when the remote side is the DTLS
// server, the DTLS client.
//
// The agent shares the connection's media socket: the transport hands it
// every inbound STUN datagram and sends DTLS/SRTP through [send] so the
// agent can route media over whatever pair it selected (host, srflx, or a
// TURN relay). This package ships no implementation; an adapter around a
// full RFC 8445 agent (such as `turn_server`'s IceAgent) lives with the
// application.

import 'dart:io';
import 'dart:typed_data';

abstract interface class RTCIceAgent {
  /// Called once by `RTCPeerConnection.bindWithIceAgent` with the bound media
  /// [socket] (owned by the connection — do not close it), the local ICE
  /// credentials, and the addresses to announce as host candidates.
  void attach({
    required RawDatagramSocket socket,
    required String localUfrag,
    required String localPwd,
    required List<InternetAddress> hostAddresses,
  });

  /// Local candidates as SDP `candidate:` strings (no `a=`); null marks the
  /// end of gathering.
  set onLocalCandidate(void Function(String? candidate)? callback);

  /// A candidate pair was selected; [address]:[port] is its remote side.
  set onSelectedPair(
      void Function(InternetAddress address, int port)? callback);

  /// A non-STUN datagram that arrived through a path the media socket
  /// doesn't see (a TURN relay), from the remote [address]:[port].
  set onRelayedPacket(
      void Function(Uint8List data, InternetAddress address, int port)?
          callback);

  /// Start gathering local candidates.
  void gather();

  /// The remote side's ICE credentials.
  void setRemoteParameters(
      {required String ufrag, required String pwd, bool iceLite = false});

  /// A remote `candidate:` string; null marks end-of-candidates.
  void addRemoteCandidate(String? candidate);

  /// A STUN datagram received on the shared media socket.
  void handleStun(Uint8List data, InternetAddress address, int port);

  /// Sends [data] (DTLS / SRTP) over the selected pair. False when there is
  /// no usable pair yet.
  bool send(Uint8List data);

  /// Stops checks and releases agent-owned resources (TURN allocations, …).
  void close();
}
