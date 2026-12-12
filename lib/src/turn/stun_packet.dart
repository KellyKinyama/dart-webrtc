// Minimal STUN / TURN message codec (RFC 8489 / RFC 8656) with raw
// method / attribute numbers, long-term-credential MESSAGE-INTEGRITY and
// FINGERPRINT. Independent of `src/stun` so TURN-only attributes and
// methods decode without touching the ICE path.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int _magicCookie = 0x2112A442;

/// STUN message classes.
abstract final class StunClass {
  static const request = 0;
  static const indication = 1;
  static const successResponse = 2;
  static const errorResponse = 3;
}

/// STUN methods used outside TURN.
abstract final class StunMethodNumber {
  static const binding = 0x001;
}

/// TURN methods (RFC 8656 §18).
abstract final class TurnMethod {
  static const allocate = 0x003;
  static const refresh = 0x004;
  static const send = 0x006;
  static const data = 0x007;
  static const createPermission = 0x008;
  static const channelBind = 0x009;
}

/// One attribute: a type number and its value. XOR addresses are encoded
/// lazily because IPv6 needs the transaction id.
class StunAttr {
  static const username = 0x0006;
  static const messageIntegrity = 0x0008;
  static const errorCode = 0x0009;
  static const channelNumber_ = 0x000C;
  static const lifetime = 0x000D;
  static const xorPeerAddress = 0x0012;
  static const data = 0x0013;
  static const realm = 0x0014;
  static const nonce = 0x0015;
  static const xorRelayedAddress = 0x0016;
  static const requestedTransport_ = 0x0019;
  static const xorMappedAddress = 0x0020;
  static const software = 0x8022;
  static const fingerprint = 0x8028;

  final int type;
  final Uint8List value;
  final (InternetAddress, int)? _xorAddress;

  StunAttr(this.type, this.value) : _xorAddress = null;
  StunAttr._xor(this.type, InternetAddress a, int port)
      : value = Uint8List(0),
        _xorAddress = (a, port);

  factory StunAttr.string(int type, String s) =>
      StunAttr(type, Uint8List.fromList(utf8.encode(s)));

  factory StunAttr.uint32(int type, int v) => StunAttr(
      type, Uint8List(4)..buffer.asByteData().setUint32(0, v & 0xffffffff));

  /// REQUESTED-TRANSPORT (17 = UDP).
  factory StunAttr.requestedTransport(int protocol) =>
      StunAttr(requestedTransport_, Uint8List.fromList([protocol, 0, 0, 0]));

  /// CHANNEL-NUMBER.
  factory StunAttr.channelNumber(int channel) => StunAttr(
      channelNumber_, Uint8List.fromList([channel >> 8, channel & 0xff, 0, 0]));

  /// An XOR-*-ADDRESS attribute.
  factory StunAttr.xorAddress(int type, InternetAddress a, int port) =>
      StunAttr._xor(type, a, port);

  /// ERROR-CODE with a reason phrase.
  factory StunAttr.error(int code, String reason) => StunAttr(
      errorCode,
      Uint8List.fromList(
          [0, 0, code ~/ 100, code % 100, ...utf8.encode(reason)]));

  Uint8List _valueFor(Uint8List txid) {
    final x = _xorAddress;
    return x == null ? value : _encodeXorAddress(x.$1, x.$2, txid);
  }
}

/// A decoded or to-be-encoded STUN message.
class StunPacket {
  final int method;
  final int cls;
  final Uint8List transactionId;
  final List<StunAttr> attributes;

  /// The raw bytes this packet was decoded from (for integrity checks).
  final Uint8List? raw;

  StunPacket(this.method, this.cls, this.transactionId, this.attributes,
      [this.raw]);

  static final Random _rnd = Random.secure();
  static Uint8List _txid() =>
      Uint8List.fromList(List.generate(12, (_) => _rnd.nextInt(256)));

  factory StunPacket.request(int method, List<StunAttr> attrs) =>
      StunPacket(method, StunClass.request, _txid(), attrs);

  factory StunPacket.indication(int method, List<StunAttr> attrs) =>
      StunPacket(method, StunClass.indication, _txid(), attrs);

  /// A response to [request] with the same transaction id.
  factory StunPacket.response(StunPacket request, List<StunAttr> attrs,
          {bool error = false}) =>
      StunPacket(
          request.method,
          error ? StunClass.errorResponse : StunClass.successResponse,
          request.transactionId,
          attrs);

  /// True if [b] looks like a STUN message (first two bits 0, cookie).
  static bool isStun(Uint8List b) =>
      b.length >= 20 &&
      (b[0] & 0xc0) == 0 &&
      ByteData.sublistView(b).getUint32(4) == _magicCookie;

  /// Decode [b]; null if it is not a well-formed STUN message.
  static StunPacket? decode(Uint8List b) {
    if (!isStun(b)) return null;
    final d = ByteData.sublistView(b);
    final type = d.getUint16(0);
    final len = d.getUint16(2);
    if (len % 4 != 0 || 20 + len > b.length) return null;
    final method =
        (type & 0x000f) | ((type & 0x00e0) >> 1) | ((type & 0x3e00) >> 2);
    final cls = ((type & 0x0100) >> 7) | ((type & 0x0010) >> 4);
    final attrs = <StunAttr>[];
    var o = 20;
    while (o + 4 <= 20 + len) {
      final t = d.getUint16(o);
      final l = d.getUint16(o + 2);
      if (o + 4 + l > 20 + len) return null;
      attrs.add(StunAttr(t, Uint8List.fromList(b.sublist(o + 4, o + 4 + l))));
      o += 4 + ((l + 3) & ~3);
    }
    return StunPacket(method, cls, Uint8List.fromList(b.sublist(8, 20)), attrs,
        Uint8List.fromList(b.sublist(0, 20 + len)));
  }

  /// Encode; with [integrityKey], MESSAGE-INTEGRITY is added, then
  /// FINGERPRINT.
  Uint8List encode({Uint8List? integrityKey, bool fingerprint = true}) {
    final body = BytesBuilder();
    for (final a in attributes) {
      _writeAttr(body, a.type, a._valueFor(transactionId));
    }
    var msg = _withHeader(body.toBytes(), 0);
    if (integrityKey != null) {
      final forMac = _withHeader(body.toBytes(), 24);
      final mac = Hmac(sha1, integrityKey).convert(forMac).bytes;
      _writeAttr(body, StunAttr.messageIntegrity, Uint8List.fromList(mac));
      msg = _withHeader(body.toBytes(), 0);
    }
    if (fingerprint) {
      final forCrc = _withHeader(body.toBytes(), 8);
      _writeAttr(
          body,
          StunAttr.fingerprint,
          Uint8List(4)
            ..buffer.asByteData().setUint32(0, _crc32(forCrc) ^ 0x5354554e));
      msg = _withHeader(body.toBytes(), 0);
    }
    return msg;
  }

  Uint8List _withHeader(Uint8List body, int extraLength) {
    final type = (method & 0x000f) |
        ((method & 0x0070) << 1) |
        ((method & 0x0f80) << 2) |
        ((cls & 0x1) << 4) |
        ((cls & 0x2) << 7);
    final out = Uint8List(20 + body.length);
    out.buffer.asByteData()
      ..setUint16(0, type)
      ..setUint16(2, body.length + extraLength)
      ..setUint32(4, _magicCookie);
    out.setRange(8, 20, transactionId);
    out.setRange(20, out.length, body);
    return out;
  }

  StunAttr? attr(int type) {
    for (final a in attributes) {
      if (a.type == type) return a;
    }
    return null;
  }

  String? string(int type) {
    final a = attr(type);
    return a == null ? null : utf8.decode(a.value, allowMalformed: true);
  }

  Uint8List? bytes(int type) => attr(type)?.value;

  int? uint32(int type) {
    final a = attr(type);
    if (a == null || a.value.length < 4) return null;
    return ByteData.sublistView(a.value).getUint32(0);
  }

  /// ERROR-CODE as a number (e.g. 401), or null.
  int? get errorCode {
    final a = attr(StunAttr.errorCode);
    if (a == null || a.value.length < 4) return null;
    return (a.value[2] & 0x07) * 100 + a.value[3];
  }

  /// Decode an XOR-*-ADDRESS attribute.
  (InternetAddress, int)? address(int type) {
    final a = attr(type);
    if (a == null) return null;
    return _decodeXorAddress(a.value, transactionId);
  }

  /// Check MESSAGE-INTEGRITY of a decoded message against [key].
  bool verifyIntegrity(Uint8List key) {
    final r = raw;
    if (r == null) return false;
    var o = 20;
    final d = ByteData.sublistView(r);
    while (o + 4 <= r.length) {
      final t = d.getUint16(o);
      final l = d.getUint16(o + 2);
      if (t == StunAttr.messageIntegrity) {
        if (l != 20 || o + 24 > r.length) return false;
        final forMac = Uint8List.fromList(r.sublist(0, o));
        forMac.buffer.asByteData().setUint16(2, o - 20 + 24);
        final mac = Hmac(sha1, key).convert(forMac).bytes;
        final got = r.sublist(o + 4, o + 24);
        var diff = 0;
        for (var i = 0; i < 20; i++) {
          diff |= mac[i] ^ got[i];
        }
        return diff == 0;
      }
      o += 4 + ((l + 3) & ~3);
    }
    return false;
  }
}

/// Long-term credential key: MD5(username ":" realm ":" password).
Uint8List turnLongTermKey(String username, String realm, String password) =>
    Uint8List.fromList(
        md5.convert(utf8.encode('$username:$realm:$password')).bytes);

/// Encode a ChannelData message (RFC 8656 §12.4).
Uint8List encodeChannelData(int channel, List<int> data) {
  final out = Uint8List(4 + data.length);
  out.buffer.asByteData()
    ..setUint16(0, channel)
    ..setUint16(2, data.length);
  out.setRange(4, out.length, data);
  return out;
}

/// Decode a ChannelData message; null if [b] isn't one.
(int, Uint8List)? decodeChannelData(Uint8List b) {
  if (b.length < 4) return null;
  final d = ByteData.sublistView(b);
  final channel = d.getUint16(0);
  if (channel < 0x4000 || channel > 0x4fff) return null;
  final len = d.getUint16(2);
  if (4 + len > b.length) return null;
  return (channel, Uint8List.fromList(b.sublist(4, 4 + len)));
}

void _writeAttr(BytesBuilder b, int type, List<int> value) {
  b
    ..add([type >> 8, type & 0xff, value.length >> 8, value.length & 0xff])
    ..add(value)
    ..add(List.filled((4 - value.length % 4) % 4, 0));
}

Uint8List _encodeXorAddress(InternetAddress a, int port, Uint8List txid) {
  final raw = a.rawAddress;
  final v4 = raw.length == 4;
  final out = Uint8List(4 + raw.length);
  out[1] = v4 ? 0x01 : 0x02;
  final xport = port ^ (_magicCookie >> 16);
  out[2] = xport >> 8;
  out[3] = xport & 0xff;
  final mask = [0x21, 0x12, 0xA4, 0x42, ...txid];
  for (var i = 0; i < raw.length; i++) {
    out[4 + i] = raw[i] ^ mask[i];
  }
  return out;
}

(InternetAddress, int)? _decodeXorAddress(Uint8List v, Uint8List txid) {
  if (v.length < 8) return null;
  final family = v[1];
  final len = family == 0x01 ? 4 : (family == 0x02 ? 16 : 0);
  if (len == 0 || v.length < 4 + len) return null;
  final port = ((v[2] << 8) | v[3]) ^ (_magicCookie >> 16);
  final mask = [0x21, 0x12, 0xA4, 0x42, ...txid];
  final raw = Uint8List(len);
  for (var i = 0; i < len; i++) {
    raw[i] = v[4 + i] ^ mask[i];
  }
  return (InternetAddress.fromRawAddress(raw), port);
}

final List<int> _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});

int _crc32(List<int> data) {
  var c = 0xffffffff;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xff] ^ (c >> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}
