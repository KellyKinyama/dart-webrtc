// Inbound RTP / RTCP demultiplexing for a BUNDLEd RTCPeerConnection.
//
// One UDP 5-tuple carries every m-section, so each packet has to be mapped
// back to its transceiver (RFC 8843 §9.2):
//   1. the `sdes:mid` header extension, when negotiated and present;
//   2. an SSRC already bound by an earlier packet;
//   3. an SSRC announced in the remote description (`a=ssrc`,
//      `a=ssrc-group`);
//   4. a payload type that only one receiving m-section uses.
// Rejected sections (port 0) and transceivers that don't receive are never
// targets.
//
// RTCP is split into its sub-packets; reports about remote SSRCs go to the
// matching receiver, feedback about our own SSRCs goes to the matching
// sender. SSRCs of our senders are learnt from the RTP we send.

import 'dart:convert';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/signal/sdp_v2.dart';

import 'rtc_rtp_transceiver.dart';

/// Result of [RtpDemuxer.routeRtcp]: sub-packets grouped by destination.
class RtcpRoutes {
  /// Reports about a remote SSRC (SR, SDES, BYE), per receiving transceiver.
  final Map<RTCRtpTransceiver, List<Uint8List>> toReceiver = {};

  /// Feedback about one of our SSRCs (RR/SR report blocks, NACK, PLI, FIR,
  /// REMB, TWCC), per sending transceiver.
  final Map<RTCRtpTransceiver, List<Uint8List>> toSender = {};

  /// Sub-packets that could not be attributed (or the whole buffer if it is
  /// not a well-formed compound packet).
  final List<Uint8List> unrouted = [];
}

/// Maps inbound packets to transceivers. See the file comment for the rules.
class RtpDemuxer {
  final Map<String, RTCRtpTransceiver> _byMid = {};
  final Map<int, RTCRtpTransceiver> _remoteSsrcs = {};
  final Map<int, RTCRtpTransceiver> _localSsrcs = {};
  final Map<int, List<RTCRtpTransceiver>> _byPt = {};
  List<RTCRtpTransceiver> _receiving = const [];
  int? _midExtId;
  int? _ridExtId;
  int? _repairedRidExtId;
  final Map<int, String> _ridBySsrc = {};

  /// Transceivers that may receive RTP under the current descriptions.
  List<RTCRtpTransceiver> get receiving => _receiving;

  /// Rebuild the routing tables from the current local / remote
  /// descriptions (parsed with `parseSdp`). Learnt SSRC bindings for
  /// transceivers that can still receive are kept.
  void configure({
    required List<RTCRtpTransceiver> transceivers,
    Map<String, dynamic>? local,
    Map<String, dynamic>? remote,
  }) {
    _byMid.clear();
    _byPt.clear();
    _midExtId = null;
    _ridExtId = null;
    _repairedRidExtId = null;

    final localByMid = _sectionsByMid(local);
    final remoteByMid = _sectionsByMid(remote);
    final receiving = <RTCRtpTransceiver>[];

    for (final t in transceivers) {
      // Our own SSRCs are known up front (W4); feedback about them can be
      // routed before the first packet is sent.
      if (!t.stopped) _localSsrcs[t.sender.ssrc] = t;
      final mid = t.mid;
      if (mid == null || t.stopped) continue;
      if (t.direction != RTCRtpTransceiverDirection.sendrecv &&
          t.direction != RTCRtpTransceiverDirection.recvonly) {
        continue;
      }
      final rm = remoteByMid[mid];
      final lm = localByMid[mid];
      if (rm == null || _rejected(rm) || (lm != null && _rejected(lm))) {
        continue;
      }
      receiving.add(t);
      _byMid[mid] = t;

      // An answer's payload types are a subset of the offer's, so the
      // intersection is exactly the set in use.
      final remotePts = rm.payloadTypeList.toSet();
      final pts = lm == null
          ? remotePts
          : lm.payloadTypeList.where(remotePts.contains);
      for (final pt in pts) {
        (_byPt[pt] ??= []).add(t);
      }
      for (final ssrc in _announcedSsrcs(rm)) {
        _remoteSsrcs[ssrc] = t;
      }
      _midExtId ??= _extId(rm, SdpRtpExtension.midUri);
      _ridExtId ??= _extId(rm, SdpRtpExtension.ridUri);
      _repairedRidExtId ??= _extId(rm, SdpRtpExtension.repairedRidUri);
    }

    _remoteSsrcs.removeWhere((_, t) => !receiving.contains(t));
    _ridBySsrc.removeWhere((ssrc, _) => !_remoteSsrcs.containsKey(ssrc));
    _receiving = List.unmodifiable(receiving);
  }

  /// The transceiver [rtp] belongs to, or null if it can't be attributed.
  /// Also sets [lastRid].
  RTCRtpTransceiver? routeRtp(Uint8List rtp) {
    lastRid = null;
    final h = _RtpView.parse(rtp, _midExtId, _ridExtId, _repairedRidExtId);
    if (h == null) return null;
    final t = _route(h);
    if (t == null) return null;
    final rid = h.rid ?? h.repairedRid;
    if (rid != null) _ridBySsrc[h.ssrc] = rid;
    lastRid = rid ?? _ridBySsrc[h.ssrc];
    return t;
  }

  /// Simulcast RID (from `rtp-stream-id`, `repaired-rtp-stream-id` or an
  /// SSRC bound by an earlier packet) of the packet last passed to
  /// [routeRtp]; null if unknown or not simulcast.
  String? lastRid;

  RTCRtpTransceiver? _route(_RtpView h) {
    final mid = h.mid;
    if (mid != null) {
      final t = _byMid[mid];
      if (t != null) _remoteSsrcs[h.ssrc] = t;
      return t;
    }
    final known = _remoteSsrcs[h.ssrc];
    if (known != null) return known;

    final byPt = _byPt[h.payloadType];
    if (byPt != null && byPt.length == 1) {
      _remoteSsrcs[h.ssrc] = byPt.single;
      return byPt.single;
    }
    return null;
  }

  /// Record that [t]'s sender emitted [rtp], binding its SSRC so feedback
  /// about it can be routed back.
  void noteSentRtp(RTCRtpTransceiver t, Uint8List rtp) {
    if (rtp.length < 12) return;
    _localSsrcs[_u32(rtp, 8)] = t;
  }

  /// Split [compound] and route each RTCP sub-packet.
  RtcpRoutes routeRtcp(Uint8List compound) {
    final routes = RtcpRoutes();
    final parts = _splitCompound(compound);
    if (parts == null) {
      routes.unrouted.add(compound);
      return routes;
    }
    for (final p in parts) {
      var routed = false;
      void toReceiver(int ssrc) {
        final t = _remoteSsrcs[ssrc];
        if (t == null) return;
        (routes.toReceiver[t] ??= []).add(p);
        routed = true;
      }

      void toSender(int ssrc) {
        final t = _localSsrcs[ssrc];
        if (t == null) return;
        final list = routes.toSender[t] ??= [];
        if (list.isEmpty || !identical(list.last, p)) list.add(p);
        routed = true;
      }

      final count = p[0] & 0x1f;
      switch (p[1]) {
        case 200: // SR: sender info is 20 bytes after the SSRC.
          toReceiver(_u32(p, 4));
          _reportBlocks(p, 28, count, toSender);
        case 201: // RR
          _reportBlocks(p, 8, count, toSender);
        case 202: // SDES: first chunk's SSRC
        case 203: // BYE
          if (count > 0 && p.length >= 8) toReceiver(_u32(p, 4));
        case 205: // RTPFB (NACK, TWCC, …)
          if (p.length >= 12) toSender(_u32(p, 8));
        case 206: // PSFB
          if (p.length < 12) break;
          if (count == 4) {
            // FIR: FCI entries of 8 bytes, target SSRC first.
            for (var o = 12; o + 8 <= p.length; o += 8) {
              toSender(_u32(p, o));
            }
          } else if (count == 15 && _isRemb(p)) {
            final n = p[16];
            for (var i = 0; i < n && 20 + 4 * i + 4 <= p.length; i++) {
              toSender(_u32(p, 20 + 4 * i));
            }
          } else {
            toSender(_u32(p, 8));
          }
      }
      if (!routed) routes.unrouted.add(p);
    }
    return routes;
  }

  // ---- helpers ---------------------------------------------------------

  static Map<String, Map<String, dynamic>> _sectionsByMid(
      Map<String, dynamic>? sdp) {
    final out = <String, Map<String, dynamic>>{};
    if (sdp == null) return out;
    final media = sdp.mediaList;
    for (var i = 0; i < media.length; i++) {
      out[media[i]['mid']?.toString() ?? '$i'] = media[i];
    }
    return out;
  }

  static bool _rejected(Map<String, dynamic> m) => '${m['port']}' == '0';

  static Iterable<int> _announcedSsrcs(Map<String, dynamic> m) sync* {
    for (final s in (m['ssrcs'] as List? ?? const []).cast<Map>()) {
      final id = int.tryParse('${s['id']}');
      if (id != null) yield id;
    }
    for (final g in (m['ssrcGroups'] as List? ?? const []).cast<Map>()) {
      for (final s in '${g['ssrcs']}'.split(' ')) {
        final id = int.tryParse(s);
        if (id != null) yield id;
      }
    }
  }

  static int? _extId(Map<String, dynamic> m, String uri) {
    for (final e in (m['ext'] as List? ?? const []).cast<Map>()) {
      if (e['uri'] == uri) {
        final v = e['value'];
        return v is int ? v : int.tryParse('$v');
      }
    }
    return null;
  }

  static void _reportBlocks(
      Uint8List p, int start, int count, void Function(int) toSender) {
    for (var i = 0; i < count; i++) {
      final o = start + 24 * i;
      if (o + 24 > p.length) return;
      toSender(_u32(p, o));
    }
  }

  static bool _isRemb(Uint8List p) =>
      p.length >= 20 &&
      p[12] == 0x52 && // R
      p[13] == 0x45 && // E
      p[14] == 0x4D && // M
      p[15] == 0x42; // B

  /// Split a compound RTCP packet; null if it is not well formed.
  static List<Uint8List>? _splitCompound(Uint8List b) {
    final out = <Uint8List>[];
    var o = 0;
    while (o < b.length) {
      if (b.length - o < 4 || (b[o] >> 6) != 2) return null;
      final len = (((b[o + 2] << 8) | b[o + 3]) + 1) * 4;
      if (o + len > b.length) return null;
      out.add(Uint8List.sublistView(b, o, o + len));
      o += len;
    }
    return out.isEmpty ? null : out;
  }
}

int _u32(Uint8List b, int o) =>
    ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) &
    0xffffffff;

/// Minimal RTP header view: just what routing needs, no allocation for
/// packets without the string extensions it looks for.
class _RtpView {
  final int ssrc;
  final int payloadType;
  final String? mid;
  final String? rid;
  final String? repairedRid;

  _RtpView(this.ssrc, this.payloadType,
      [this.mid, this.rid, this.repairedRid]);

  static _RtpView? parse(
      Uint8List b, int? midExtId, int? ridExtId, int? repairedRidExtId) {
    if (b.length < 12 || (b[0] >> 6) != 2) return null;
    final ssrc = _u32(b, 8);
    final pt = b[1] & 0x7f;
    final hasExt = (b[0] & 0x10) != 0;
    if (!hasExt) return _RtpView(ssrc, pt);

    final extStart = 12 + 4 * (b[0] & 0x0f);
    if (extStart + 4 > b.length) return null;
    final profile = (b[extStart] << 8) | b[extStart + 1];
    final extLen = ((b[extStart + 2] << 8) | b[extStart + 3]) * 4;
    final dataStart = extStart + 4;
    final end = dataStart + extLen;
    if (end > b.length) return null;
    if (midExtId == null && ridExtId == null && repairedRidExtId == null) {
      return _RtpView(ssrc, pt);
    }

    String? mid, rid, repairedRid;
    void take(int id, int from, int to) {
      if (id != midExtId && id != ridExtId && id != repairedRidExtId) return;
      final v = ascii.decode(b.sublist(from, to), allowInvalid: true);
      if (id == midExtId) mid = v;
      if (id == ridExtId) rid = v;
      if (id == repairedRidExtId) repairedRid = v;
    }

    if (profile == 0xBEDE) {
      // RFC 8285 one-byte header.
      var o = dataStart;
      while (o < end) {
        final id = b[o] >> 4;
        if (id == 0) {
          o++; // padding
          continue;
        }
        if (id == 15) break;
        final len = (b[o] & 0x0f) + 1;
        if (o + 1 + len > end) return null;
        take(id, o + 1, o + 1 + len);
        o += 1 + len;
      }
    } else if ((profile & 0xfff0) == 0x1000) {
      // RFC 8285 two-byte header.
      var o = dataStart;
      while (o + 1 < end) {
        final id = b[o];
        if (id == 0) {
          o++;
          continue;
        }
        final len = b[o + 1];
        if (o + 2 + len > end) return null;
        take(id, o + 2, o + 2 + len);
        o += 2 + len;
      }
    }
    return _RtpView(ssrc, pt, mid, rid, repairedRid);
  }
}