import 'dart:typed_data';

/// Reassembles VP8 frames out of an RTP stream. Feed every RTP packet
/// in arrival order; returns a complete compressed frame when the
/// marker bit fires (end of frame). Out-of-order timestamps reset the
/// in-progress buffer.
///
/// Implements just enough of RFC 7741 §4.2 (VP8 payload descriptor) to
/// strip the descriptor bytes; the codec-level bitstream is what we
/// hand to the IVF writer.
class Vp8Reassembler {
  int? _ts;
  final BytesBuilder _buf = BytesBuilder(copy: false);

  /// Feed one RTP packet. Returns the concatenated VP8 frame if the
  /// marker bit was set on this packet, otherwise null.
  Uint8List? feed(Uint8List rtp) {
    if (rtp.length < 12) return null;
    final bd = ByteData.sublistView(rtp);
    final marker = (rtp[1] & 0x80) != 0;
    final ts = bd.getUint32(4, Endian.big);
    final cc = rtp[0] & 0x0F;
    final hasExt = (rtp[0] & 0x10) != 0;

    var off = 12 + cc * 4;
    if (hasExt) {
      if (off + 4 > rtp.length) return null;
      final extLen = bd.getUint16(off + 2, Endian.big) * 4;
      off += 4 + extLen;
    }
    if (off >= rtp.length) return null;

    final desc = rtp[off++];
    final hasX = (desc & 0x80) != 0;
    if (hasX) {
      if (off >= rtp.length) return null;
      final x = rtp[off++];
      if ((x & 0x80) != 0) {
        if (off >= rtp.length) return null;
        if ((rtp[off] & 0x80) != 0) {
          off += 2;
        } else {
          off += 1;
        }
      }
      if ((x & 0x40) != 0) off += 1;
      if ((x & 0x30) != 0) off += 1;
      if (off > rtp.length) return null;
    }

    if (_ts != null && _ts != ts) {
      _buf.clear();
    }
    _ts = ts;
    _buf.add(rtp.sublist(off));

    if (!marker) return null;
    final frame = _buf.toBytes();
    _buf.clear();
    _ts = null;
    return frame;
  }
}

/// Parsed VP8 keyframe header (width/height in pixels). Returns null
/// when the supplied bytes are not a VP8 keyframe.
class Vp8KeyframeHeader {
  Vp8KeyframeHeader(this.width, this.height);
  final int width;
  final int height;

  static Vp8KeyframeHeader? tryParse(Uint8List frame) {
    if (frame.length < 10) return null;
    final tag0 = frame[0];
    // First bit (LSB) of the 3-byte frame tag (read LE) is the
    // key_frame inverse flag: 0 ⇒ keyframe.
    final isKey = (tag0 & 0x01) == 0;
    if (!isKey) return null;
    // Start code: 9d 01 2a
    if (frame[3] != 0x9d || frame[4] != 0x01 || frame[5] != 0x2a) {
      return null;
    }
    final wRaw = frame[6] | (frame[7] << 8);
    final hRaw = frame[8] | (frame[9] << 8);
    final width = wRaw & 0x3FFF;
    final height = hRaw & 0x3FFF;
    if (width == 0 || height == 0) return null;
    return Vp8KeyframeHeader(width, height);
  }
}
