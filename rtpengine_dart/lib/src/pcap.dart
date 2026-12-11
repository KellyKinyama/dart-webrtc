import 'dart:io';
import 'dart:typed_data';

/// Writes the packets of a call to a pcap file (raw IPv4, UDP), so
/// Wireshark can decode and play the RTP. Each packet is recorded once,
/// as it arrived at the anchor: from its sender to the anchor's port.
final class PcapRecorder {
  PcapRecorder._(this.path, this._file);

  static Future<PcapRecorder> open(String path) async {
    final file = await File(path).open(mode: FileMode.write);
    final header = ByteData(24)
      ..setUint32(0, 0xa1b2c3d4, Endian.little)
      ..setUint16(4, 2, Endian.little)
      ..setUint16(6, 4, Endian.little)
      ..setUint32(16, 65535, Endian.little)
      // LINKTYPE_RAW: packets start with the IP header.
      ..setUint32(20, 101, Endian.little);
    file.writeFromSync(header.buffer.asUint8List());
    return PcapRecorder._(path, file);
  }

  final String path;
  final RandomAccessFile _file;
  var _closed = false;
  var packets = 0;

  /// Records [payload] sent from [from]:[fromPort] to [to]:[toPort].
  /// IPv6 packets are skipped (the file is IPv4).
  void record(
    InternetAddress from,
    int fromPort,
    InternetAddress to,
    int toPort,
    Uint8List payload, [
    DateTime? at,
  ]) {
    if (_closed ||
        from.type != InternetAddressType.IPv4 ||
        to.type != InternetAddressType.IPv4) {
      return;
    }
    final t = (at ?? DateTime.now()).microsecondsSinceEpoch;
    final length = 28 + payload.length;
    final ip = ByteData(28)
      ..setUint8(0, 0x45)
      ..setUint16(2, length)
      ..setUint8(8, 64)
      ..setUint8(9, 17);
    for (var i = 0; i < 4; i++) {
      ip.setUint8(12 + i, from.rawAddress[i]);
      ip.setUint8(16 + i, to.rawAddress[i]);
    }
    ip.setUint16(10, _checksum(ip.buffer.asUint8List(0, 20)));
    ip
      ..setUint16(20, fromPort)
      ..setUint16(22, toPort)
      ..setUint16(24, 8 + payload.length);
    final record = ByteData(16)
      ..setUint32(0, t ~/ 1000000, Endian.little)
      ..setUint32(4, t % 1000000, Endian.little)
      ..setUint32(8, length, Endian.little)
      ..setUint32(12, length, Endian.little);
    _file
      ..writeFromSync(record.buffer.asUint8List())
      ..writeFromSync(ip.buffer.asUint8List())
      ..writeFromSync(payload);
    packets++;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _file.close();
  }

  static int _checksum(Uint8List header) {
    var sum = 0;
    for (var i = 0; i < header.length; i += 2) {
      sum += (header[i] << 8) | header[i + 1];
    }
    while (sum > 0xffff) {
      sum = (sum & 0xffff) + (sum >> 16);
    }
    return ~sum & 0xffff;
  }
}
