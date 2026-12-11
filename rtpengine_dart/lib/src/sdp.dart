import 'dart:io';

/// Just enough SDP (RFC 8866) for anchoring: the lines that carry
/// addresses and ports are understood and rewritten, every other line is
/// kept as it came.
final class Sdp {
  Sdp._(this.session, this.media);

  /// Parses [text]; throws [FormatException] when it isn't SDP.
  factory Sdp.parse(String text) {
    final lines = [
      for (final l in text.split(RegExp(r'\r?\n')))
        if (l.trim().isNotEmpty) l.trimRight(),
    ];
    if (lines.isEmpty || !lines.first.startsWith('v=')) {
      throw const FormatException('not an SDP body (no v= line)');
    }
    final session = <String>[];
    final media = <SdpMedia>[];
    for (final line in lines) {
      if (line.length < 2 || line[1] != '=') {
        throw FormatException('bad SDP line: $line');
      }
      if (line.startsWith('m=')) {
        media.add(SdpMedia.parse(line));
      } else if (media.isEmpty) {
        session.add(line);
      } else {
        media.last.lines.add(line);
      }
    }
    return Sdp._(session, media);
  }

  /// Session-level lines (`v=` to the first `m=`).
  final List<String> session;
  final List<SdpMedia> media;

  /// The session-level `c=` address, if any.
  String? get connectionAddress => connectionOf(session);

  /// The address in the first `c=` line of [lines].
  static String? connectionOf(List<String> lines) {
    for (final l in lines) {
      if (l.startsWith('c=')) {
        final parts = l.substring(2).split(' ');
        // Multicast TTL / count suffixes (`/127`) are not part of it.
        return parts.length >= 3 ? parts[2].split('/').first : null;
      }
    }
    return null;
  }

  /// Whether the session has `a=[name]`.
  bool sessionHas(String name) => _hasAttr(session, name);

  @override
  String toString() {
    final out = StringBuffer();
    for (final l in session) {
      out.write('$l\r\n');
    }
    for (final m in media) {
      out.write('${m.mLine}\r\n');
      for (final l in m.lines) {
        out.write('$l\r\n');
      }
    }
    return out.toString();
  }
}

/// One media section: its `m=` line and the lines after it.
final class SdpMedia {
  SdpMedia._(this.type, this.port, this._portCount, this.proto, this.formats);

  factory SdpMedia.parse(String mLine) {
    final parts = mLine.substring(2).split(' ');
    if (parts.length < 3) throw FormatException('bad m= line: $mLine');
    final portField = parts[1].split('/');
    final port = int.tryParse(portField.first);
    if (port == null || port < 0 || port > 65535) {
      throw FormatException('bad m= port: $mLine');
    }
    return SdpMedia._(
      parts[0],
      port,
      portField.length > 1 ? portField[1] : null,
      parts[2],
      parts.sublist(3),
    );
  }

  final String type;
  int port;
  final String? _portCount;
  String proto;
  final List<String> formats;
  final List<String> lines = [];

  String get mLine =>
      'm=$type $port${_portCount == null ? '' : '/$_portCount'} '
      '$proto${formats.isEmpty ? '' : ' ${formats.join(' ')}'}';

  /// The media-level `c=` address, if any.
  String? get connectionAddress => Sdp.connectionOf(lines);

  bool has(String name) => _hasAttr(lines, name);

  /// Values of every `a=[name]:value` line.
  List<String> attributes(String name) => [
        for (final l in lines)
          if (l.startsWith('a=$name:')) l.substring(name.length + 3),
      ];

  void removeAttributes(String name) => lines.removeWhere(
        (l) => l == 'a=$name' || l.startsWith('a=$name:'),
      );

  /// The `a=rtcp:` port and address (RFC 3605), if given.
  ({int port, String? address})? get rtcp {
    final v = attributes('rtcp').firstOrNull;
    if (v == null) return null;
    final parts = v.split(' ');
    final port = int.tryParse(parts.first);
    if (port == null) return null;
    return (port: port, address: parts.length >= 4 ? parts[3] : null);
  }

  /// Payload types of `telephone-event` (RFC 4733), with clock rates.
  Map<int, int> get telephoneEvents => {
        for (final v in attributes('rtpmap'))
          if (RegExp(r'^(\d+) telephone-event/(\d+)', caseSensitive: false)
                  .firstMatch(v)
              case final m?)
            int.parse(m[1]!): int.parse(m[2]!),
      };

  /// Sets the media-level `c=` line (after any `i=`), replacing one.
  void setConnection(String line) {
    final at = lines.indexWhere((l) => l.startsWith('c='));
    if (at >= 0) {
      lines[at] = line;
      return;
    }
    var i = 0;
    while (i < lines.length && lines[i].startsWith('i=')) {
      i++;
    }
    lines.insert(i, line);
  }
}

bool _hasAttr(List<String> lines, String name) =>
    lines.any((l) => l == 'a=$name' || l.startsWith('a=$name:'));

/// `0.0.0.0` or `::` (in SDP: on hold, or no address yet).
bool isWildcard(InternetAddress a) => a.rawAddress.every((b) => b == 0);

/// `IN IP4 <address>` or `IN IP6 <address>`.
String connectionField(InternetAddress address) =>
    'IN ${address.type == InternetAddressType.IPv6 ? 'IP6' : 'IP4'} '
    '${address.address}';
