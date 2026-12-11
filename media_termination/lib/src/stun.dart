import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// The STUN (RFC 8489) an ICE-lite agent (RFC 8445 §2.5) needs: parse a
/// Binding request, check its short-term credentials, and answer it.
abstract final class Stun {
  static const magicCookie = 0x2112A442;
  static const bindingRequest = 0x0001;
  static const bindingSuccess = 0x0101;
  static const bindingError = 0x0111;

  static const username = 0x0006;
  static const messageIntegrity = 0x0008;
  static const errorCode = 0x0009;
  static const xorMappedAddress = 0x0020;
  static const priority = 0x0024;
  static const useCandidate = 0x0025;
  static const fingerprint = 0x8028;
  static const iceControlled = 0x8029;
  static const iceControlling = 0x802A;

  /// Whether [d] is a STUN message (RFC 7983: first byte 0-3 and the
  /// magic cookie), not RTP, RTCP or DTLS.
  static bool isStun(Uint8List d) =>
      d.length >= 20 &&
      d[0] < 4 &&
      ByteData.sublistView(d).getUint32(4) == magicCookie;

  /// Random ICE credentials: a ufrag of 8 and a password of 24 ice-chars.
  static ({String ufrag, String pwd}) newCredentials([Random? random]) {
    final r = random ?? Random.secure();
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    String pick(int n) => String.fromCharCodes(
        [for (var i = 0; i < n; i++) chars.codeUnitAt(r.nextInt(64))]);
    return (ufrag: pick(8), pwd: pick(24));
  }

  static final _crcTable = List<int>.generate(256, (n) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    }
    return c;
  });

  static int _crc32(Uint8List data) {
    var c = 0xFFFFFFFF;
    for (final b in data) {
      c = _crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static Uint8List _hmac(String key, Uint8List data) =>
      Uint8List.fromList(Hmac(sha1, utf8.encode(key)).convert(data).bytes);

  /// Builds a message of [type] with [attributes] (type, value), then
  /// MESSAGE-INTEGRITY with [key] when given, then FINGERPRINT.
  static Uint8List build(
    int type,
    Uint8List transactionId,
    List<(int, Uint8List)> attributes, {
    String? key,
  }) {
    final body = BytesBuilder();
    void add(int t, Uint8List v) {
      final h = ByteData(4)
        ..setUint16(0, t)
        ..setUint16(2, v.length);
      body
        ..add(h.buffer.asUint8List())
        ..add(v)
        ..add(Uint8List((4 - v.length % 4) % 4));
    }

    Uint8List framed(int extra) {
      final bytes = body.toBytes();
      final h = ByteData(20)
        ..setUint16(0, type)
        ..setUint16(2, bytes.length + extra)
        ..setUint32(4, magicCookie);
      final out = Uint8List(20 + bytes.length)
        ..setRange(0, 20, h.buffer.asUint8List())
        ..setRange(8, 20, transactionId)
        ..setRange(20, 20 + bytes.length, bytes);
      return out;
    }

    for (final (t, v) in attributes) {
      add(t, v);
    }
    if (key != null) add(messageIntegrity, _hmac(key, framed(24)));
    final crc = _crc32(framed(8)) ^ 0x5354554E;
    add(fingerprint, (ByteData(4)..setUint32(0, crc)).buffer.asUint8List());
    return framed(0);
  }

  /// XOR-MAPPED-ADDRESS of [address]:[port].
  static Uint8List xorAddress(
    InternetAddress address,
    int port,
    Uint8List transactionId,
  ) {
    final raw = address.rawAddress;
    final v6 = raw.length == 16;
    final out = ByteData(4 + raw.length)
      ..setUint8(1, v6 ? 2 : 1)
      ..setUint16(2, port ^ (magicCookie >>> 16));
    final mask = Uint8List(16)
      ..setRange(
          0, 4, (ByteData(4)..setUint32(0, magicCookie)).buffer.asUint8List())
      ..setRange(4, 16, transactionId);
    for (var i = 0; i < raw.length; i++) {
      out.setUint8(4 + i, raw[i] ^ mask[i]);
    }
    return out.buffer.asUint8List();
  }
}

/// A parsed STUN message, with the offsets the integrity checks need.
final class StunMessage {
  StunMessage._(this.bytes, this.type, this.transactionId, this.attributes);

  /// Parses [d]; `null` when it is malformed.
  static StunMessage? parse(Uint8List d) {
    if (!Stun.isStun(d)) return null;
    final v = ByteData.sublistView(d);
    final length = v.getUint16(2);
    if (length % 4 != 0 || 20 + length > d.length) return null;
    final attrs = <int, ({int offset, Uint8List value})>{};
    var i = 20;
    while (i + 4 <= 20 + length) {
      final t = v.getUint16(i);
      final l = v.getUint16(i + 2);
      if (i + 4 + l > 20 + length) return null;
      attrs.putIfAbsent(
        t,
        () => (offset: i, value: Uint8List.sublistView(d, i + 4, i + 4 + l)),
      );
      i += 4 + l + (4 - l % 4) % 4;
    }
    return StunMessage._(
      Uint8List.sublistView(d, 0, 20 + length),
      v.getUint16(0),
      Uint8List.fromList(d.sublist(8, 20)),
      attrs,
    );
  }

  final Uint8List bytes;
  final int type;
  final Uint8List transactionId;
  final Map<int, ({int offset, Uint8List value})> attributes;

  bool has(int attribute) => attributes.containsKey(attribute);

  String? get username {
    final u = attributes[Stun.username];
    if (u == null) return null;
    try {
      return utf8.decode(u.value);
    } on FormatException {
      return null;
    }
  }

  /// MESSAGE-INTEGRITY is present and right for [key] (and FINGERPRINT,
  /// when present, is right too).
  bool verify(String key) {
    final mi = attributes[Stun.messageIntegrity];
    if (mi == null || mi.value.length != 20) return false;
    final signed = Uint8List.fromList(bytes.sublist(0, mi.offset));
    ByteData.sublistView(signed).setUint16(2, mi.offset - 20 + 24);
    final expected = Stun._hmac(key, signed);
    var diff = 0;
    for (var i = 0; i < 20; i++) {
      diff |= expected[i] ^ mi.value[i];
    }
    if (diff != 0) return false;
    final fp = attributes[Stun.fingerprint];
    if (fp == null) return true;
    final covered = Uint8List.fromList(bytes.sublist(0, fp.offset));
    ByteData.sublistView(covered).setUint16(2, fp.offset - 20 + 8);
    return fp.value.length == 4 &&
        ByteData.sublistView(fp.value).getUint32(0) ==
            (Stun._crc32(covered) ^ 0x5354554E);
  }
}
