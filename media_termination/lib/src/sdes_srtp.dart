/// SRTP and SRTCP (RFC 3711) with the SDES crypto suites of RFC 4568:
/// `AES_CM_128_HMAC_SHA1_80` and `AES_CM_128_HMAC_SHA1_32`.
///
/// Pure Dart: AES from pointycastle, HMAC-SHA1 from `package:crypto`.
/// A copy of dart_pabx's pabx_rtp/lib/src/srtp.dart (also in flutter_sip_ua,
/// lib/sip/srtp/srtp.dart); keep the three in step.
/// Key derivation rate 0, no MKI.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/api.dart' show KeyParameter;
import 'package:pointycastle/block/aes.dart';

/// SDES crypto suites (RFC 4568 Â§6.2).
enum SrtpSuite {
  aesCm128HmacSha1_80('AES_CM_128_HMAC_SHA1_80', 10),
  aesCm128HmacSha1_32('AES_CM_128_HMAC_SHA1_32', 4);

  const SrtpSuite(this.sdpName, this.rtpTagLength);

  /// Name in `a=crypto` lines.
  final String sdpName;

  /// SRTP authentication tag length in bytes.
  final int rtpTagLength;

  /// SRTCP always uses an 80-bit tag, for both suites (RFC 4568 Â§6.2.2).
  static const int rtcpTagLength = 10;

  static SrtpSuite? fromSdpName(String name) {
    for (final s in values) {
      if (s.sdpName == name) return s;
    }
    return null;
  }
}

/// A 128-bit master key and 112-bit master salt.
final class SrtpKeyMaterial {
  SrtpKeyMaterial(this.masterKey, this.masterSalt) {
    if (masterKey.length != 16 || masterSalt.length != 14) {
      throw ArgumentError('SRTP needs a 16-byte key and a 14-byte salt');
    }
  }

  factory SrtpKeyMaterial.random([Random? rng]) {
    final r = rng ?? Random.secure();
    Uint8List bytes(int n) =>
        Uint8List.fromList(List<int>.generate(n, (_) => r.nextInt(256)));
    return SrtpKeyMaterial(bytes(16), bytes(14));
  }

  /// Parses the base64 `key||salt` of an `inline:` key parameter.
  static SrtpKeyMaterial? fromInline(String base64Text) {
    final Uint8List raw;
    try {
      raw = base64.decode(base64Text);
    } on FormatException {
      return null;
    }
    if (raw.length != 30) return null;
    return SrtpKeyMaterial(raw.sublist(0, 16), raw.sublist(16));
  }

  final Uint8List masterKey;
  final Uint8List masterSalt;

  /// Base64 `key||salt` for an `inline:` key parameter.
  String get inline => base64.encode([...masterKey, ...masterSalt]);

  @override
  bool operator ==(Object other) =>
      other is SrtpKeyMaterial && other.inline == inline;

  @override
  int get hashCode => inline.hashCode;
}

/// Both directions of one SRTP media stream: [outbound] protects what we
/// send with our key, [inbound] verifies and decrypts with the peer's.
final class SrtpSession {
  SrtpSession({
    required this.suite,
    required SrtpKeyMaterial local,
    required SrtpKeyMaterial remote,
  })  : outbound = SrtpContext(suite, local),
        inbound = SrtpContext(suite, remote);

  SrtpSession._(this.suite, this.outbound, this.inbound);

  final SrtpSuite suite;
  final SrtpContext outbound;
  final SrtpContext inbound;

  /// Same outbound context (key, ROC and SRTCP index continue, so no
  /// keystream is reused) with a new peer key.
  SrtpSession withRemote(SrtpKeyMaterial remote) =>
      SrtpSession._(suite, outbound, SrtpContext(suite, remote));
}

/// Session keys and per-SSRC state for one direction of SRTP + SRTCP.
final class SrtpContext {
  SrtpContext(this.suite, SrtpKeyMaterial keys) {
    final master = _AesCm(keys.masterKey);
    Uint8List derive(int label, int length) {
      final iv = Uint8List(16)..setRange(0, 14, keys.masterSalt);
      iv[7] ^= label;
      final out = Uint8List(length);
      master.xorKeystream(iv, out, 0, length);
      return out;
    }

    _rtpCipher = _AesCm(derive(0, 16));
    _rtpAuth = Hmac(sha1, derive(1, 20));
    _rtpSalt = derive(2, 14);
    _rtcpCipher = _AesCm(derive(3, 16));
    _rtcpAuth = Hmac(sha1, derive(4, 20));
    _rtcpSalt = derive(5, 14);
  }

  final SrtpSuite suite;
  late final _AesCm _rtpCipher;
  late final Hmac _rtpAuth;
  late final Uint8List _rtpSalt;
  late final _AesCm _rtcpCipher;
  late final Hmac _rtcpAuth;
  late final Uint8List _rtcpSalt;

  final Map<int, _SendState> _send = {};
  final Map<int, _ReceiveState> _receive = {};
  final Map<int, _ReplayWindow> _rtcpReplay = {};
  int _srtcpIndex = 0;

  /// Encrypts and authenticates an RTP packet.
  Uint8List protectRtp(Uint8List packet) {
    final headerLength = _rtpHeaderLength(packet);
    if (headerLength == null) throw ArgumentError('not an RTP packet');
    final ssrc = _u32(packet, 8);
    final seq = _u16(packet, 2);
    final state = _send.putIfAbsent(ssrc, _SendState.new);
    final last = state.lastSeq;
    if (last != null && seq < last && last - seq > 0x8000) {
      state.roc = (state.roc + 1) & 0xFFFFFFFF;
    }
    state.lastSeq = seq;

    final tagLength = suite.rtpTagLength;
    final out = Uint8List(packet.length + tagLength)
      ..setRange(0, packet.length, packet);
    _rtpCipher.xorKeystream(
      _iv(_rtpSalt, ssrc, (state.roc << 16) | seq),
      out,
      headerLength,
      packet.length - headerLength,
    );
    final tag = _rtpTag(
      Uint8List.sublistView(out, 0, packet.length),
      state.roc,
    );
    out.setRange(packet.length, out.length, tag);
    return out;
  }

  /// Verifies and decrypts an SRTP packet. `null` when it is malformed,
  /// fails authentication, or is a replay.
  Uint8List? unprotectRtp(Uint8List packet) {
    final tagLength = suite.rtpTagLength;
    if (packet.length < 12 + tagLength) return null;
    final body = Uint8List.sublistView(packet, 0, packet.length - tagLength);
    final headerLength = _rtpHeaderLength(body);
    if (headerLength == null) return null;
    final ssrc = _u32(body, 8);
    final seq = _u16(body, 2);
    final state = _receive[ssrc];
    final roc = state == null ? 0 : state.estimateRoc(seq);
    final index = (roc << 16) | seq;
    if (state != null && !state.replay.accepts(index)) return null;

    final tag = _rtpTag(body, roc);
    if (!_equal(tag, Uint8List.sublistView(packet, body.length))) return null;

    final out = Uint8List.fromList(body);
    _rtpCipher.xorKeystream(
      _iv(_rtpSalt, ssrc, index),
      out,
      headerLength,
      out.length - headerLength,
    );
    (state ?? (_receive[ssrc] = _ReceiveState(seq))).update(seq, roc, index);
    return out;
  }

  /// Encrypts and authenticates a (compound) RTCP packet.
  Uint8List protectRtcp(Uint8List packet) {
    if (packet.length < 8) throw ArgumentError('not an RTCP packet');
    final ssrc = _u32(packet, 4);
    final index = _srtcpIndex;
    _srtcpIndex = (_srtcpIndex + 1) & 0x7FFFFFFF;
    final out = Uint8List(packet.length + 4 + SrtpSuite.rtcpTagLength)
      ..setRange(0, packet.length, packet);
    _rtcpCipher.xorKeystream(
      _iv(_rtcpSalt, ssrc, index),
      out,
      8,
      packet.length - 8,
    );
    ByteData.sublistView(out).setUint32(packet.length, 0x80000000 | index);
    final authed = Uint8List.sublistView(out, 0, packet.length + 4);
    out.setRange(authed.length, out.length, _rtcpTag(authed));
    return out;
  }

  /// Verifies and decrypts an SRTCP packet. `null` when it is malformed,
  /// fails authentication, or is a replay.
  Uint8List? unprotectRtcp(Uint8List packet) {
    const tagLength = SrtpSuite.rtcpTagLength;
    if (packet.length < 8 + 4 + tagLength) return null;
    final authed = Uint8List.sublistView(packet, 0, packet.length - tagLength);
    if (!_equal(
      _rtcpTag(authed),
      Uint8List.sublistView(packet, authed.length),
    )) {
      return null;
    }
    final eIndex = _u32(authed, authed.length - 4);
    final index = eIndex & 0x7FFFFFFF;
    final ssrc = _u32(packet, 4);
    final replay = _rtcpReplay.putIfAbsent(ssrc, _ReplayWindow.new);
    if (!replay.accepts(index)) return null;
    replay.mark(index);

    final out = Uint8List.fromList(
      Uint8List.sublistView(authed, 0, authed.length - 4),
    );
    if (eIndex & 0x80000000 != 0) {
      _rtcpCipher.xorKeystream(
        _iv(_rtcpSalt, ssrc, index),
        out,
        8,
        out.length - 8,
      );
    }
    return out;
  }

  Uint8List _rtpTag(Uint8List authed, int roc) {
    final input = Uint8List(authed.length + 4)
      ..setRange(0, authed.length, authed);
    ByteData.sublistView(input).setUint32(authed.length, roc);
    return Uint8List.fromList(
      _rtpAuth.convert(input).bytes.sublist(0, suite.rtpTagLength),
    );
  }

  Uint8List _rtcpTag(Uint8List authed) => Uint8List.fromList(
        _rtcpAuth.convert(authed).bytes.sublist(0, SrtpSuite.rtcpTagLength),
      );

  /// RFC 3711 Â§4.1.1: IV = (saltÂ·2^16) XOR (SSRCÂ·2^64) XOR (indexÂ·2^16).
  static Uint8List _iv(Uint8List salt, int ssrc, int index) {
    final iv = Uint8List(16)..setRange(0, 14, salt);
    iv[4] ^= ssrc >> 24 & 0xFF;
    iv[5] ^= ssrc >> 16 & 0xFF;
    iv[6] ^= ssrc >> 8 & 0xFF;
    iv[7] ^= ssrc & 0xFF;
    for (var i = 0; i < 6; i++) {
      iv[13 - i] ^= (index >> (8 * i)) & 0xFF;
    }
    return iv;
  }

  static int? _rtpHeaderLength(Uint8List p) {
    if (p.length < 12 || p[0] >> 6 != 2) return null;
    var length = 12 + 4 * (p[0] & 0x0F);
    if (p[0] & 0x10 != 0) {
      if (p.length < length + 4) return null;
      length += 4 + 4 * _u16(p, length + 2);
    }
    return length <= p.length ? length : null;
  }

  static int _u16(Uint8List p, int o) => p[o] << 8 | p[o + 1];

  static int _u32(Uint8List p, int o) =>
      p[o] << 24 | p[o + 1] << 16 | p[o + 2] << 8 | p[o + 3];

  static bool _equal(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

/// AES in counter mode, one 16-byte block at a time.
final class _AesCm {
  _AesCm(Uint8List key) : _aes = AESEngine()..init(true, KeyParameter(key));

  final AESEngine _aes;

  /// XORs [length] bytes of [data] from [offset] with the keystream that
  /// starts at counter block [iv].
  void xorKeystream(Uint8List iv, Uint8List data, int offset, int length) {
    final counter = Uint8List.fromList(iv);
    final block = Uint8List(16);
    for (var done = 0; done < length; done += 16) {
      _aes.processBlock(counter, 0, block, 0);
      final n = min(16, length - done);
      for (var i = 0; i < n; i++) {
        data[offset + done + i] ^= block[i];
      }
      for (var j = 15; j >= 0; j--) {
        counter[j] = (counter[j] + 1) & 0xFF;
        if (counter[j] != 0) break;
      }
    }
  }
}

final class _SendState {
  int? lastSeq;
  int roc = 0;
}

/// RFC 3711 Â§3.3.1 / Appendix A receiver state.
final class _ReceiveState {
  _ReceiveState(this.highestSeq);

  int highestSeq;
  int roc = 0;
  final _ReplayWindow replay = _ReplayWindow();

  int estimateRoc(int seq) {
    if (highestSeq < 0x8000) {
      return seq - highestSeq > 0x8000 ? (roc - 1) & 0xFFFFFFFF : roc;
    }
    return highestSeq - 0x8000 > seq ? (roc + 1) & 0xFFFFFFFF : roc;
  }

  void update(int seq, int estimatedRoc, int index) {
    if (estimatedRoc == ((roc + 1) & 0xFFFFFFFF)) {
      roc = estimatedRoc;
      highestSeq = seq;
    } else if (estimatedRoc == roc && seq > highestSeq) {
      highestSeq = seq;
    }
    replay.mark(index);
  }
}

/// 64-packet sliding replay window (RFC 3711 Â§3.3.2).
final class _ReplayWindow {
  int? _highest;
  int _bits = 0;

  bool accepts(int index) {
    final highest = _highest;
    if (highest == null || index > highest) return true;
    final delta = highest - index;
    if (delta >= 64) return false;
    return _bits & (1 << delta) == 0;
  }

  void mark(int index) {
    final highest = _highest;
    if (highest == null) {
      _highest = index;
      _bits = 1;
    } else if (index > highest) {
      final shift = index - highest;
      _bits = shift >= 64 ? 1 : (_bits << shift) | 1;
      _highest = index;
    } else {
      _bits |= 1 << (highest - index);
    }
  }
}
