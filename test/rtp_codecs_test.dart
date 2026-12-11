// W13 — pure-Dart RTP packetizers / depacketizers (VP8, VP9, AV1, Opus).

import 'dart:typed_data';

import 'package:pure_dart_webrtc/rtp.dart';
import 'package:pure_dart_webrtc/rtp_codecs.dart';
import 'package:test/test.dart';

Uint8List _b(List<int> v) => Uint8List.fromList(v);

Uint8List _frame(int n, [int seed = 0]) =>
    Uint8List.fromList(List.generate(n, (i) => (i * 7 + seed) & 0xff));

/// Feed [packets] to [push] (skipping indices in [drop]); collect frames.
List<Uint8List> _feed(List<Packet> packets, Uint8List? Function(Packet) push,
        {Set<int> drop = const {}}) =>
    [
      for (var i = 0; i < packets.length; i++)
        if (!drop.contains(i)) push(packets[i]),
    ].whereType<Uint8List>().toList();

void main() {
  group('VP8 (RFC 7741)', () {
    test('minimal descriptor', () {
      final d = Vp8Descriptor.parse(_b([0x10, 0xAA]));
      expect(d.startOfPartition, isTrue);
      expect(d.partitionId, 0);
      expect(d.pictureId, isNull);
      expect(d.size, 1);
    });

    test('extended descriptor: 15-bit picture id', () {
      final d = Vp8Descriptor.parse(_b([0x90, 0x80, 0x81, 0x23, 0xAA]));
      expect(d.pictureId, 0x0123);
      expect(d.size, 4);
    });

    test('extended descriptor: 7-bit picture id, TL0PICIDX, TID/Y/KEYIDX',
        () {
      final d = Vp8Descriptor.parse(_b([0x90, 0xF0, 0x05, 0x07, 0x65, 0xAA]));
      expect(d.pictureId, 0x05);
      expect(d.tl0PicIdx, 0x07);
      expect(d.tid, 1);
      expect(d.layerSync, isTrue);
      expect(d.keyIdx, 5);
      expect(d.size, 5);
    });

    test('truncated descriptors are format errors', () {
      for (final bad in [
        <int>[],
        [0x90],
        [0x90, 0x80, 0x81],
        [0x90, 0x40],
      ]) {
        expect(() => Vp8Descriptor.parse(_b(bad)), throwsFormatException,
            reason: '$bad');
      }
    });

    test('keyframe detection reads the inverted P bit', () {
      expect(vp8IsKeyframe(_b([0x10, 0x00])), isTrue);
      expect(vp8IsKeyframe(_b([0x10, 0x01])), isFalse);
      expect(vp8IsKeyframe(_b([0x00, 0x00])), isFalse, reason: 'not a start');
      expect(vp8IsKeyframe(_b([0x90, 0x80, 0x81, 0x23, 0x00])), isTrue);
    });

    test('packetize -> depacketize round-trips a fragmented frame', () {
      final frame = _frame(3000);
      final packets = packetizeVp8Frame(
          frame: frame, ssrc: 1, timestamp: 90, startSeq: 65534, pictureId: 300);
      expect(packets, hasLength(3));
      expect(packets.map((p) => p.header.marker), [false, false, true]);
      expect(packets.map((p) => p.header.sequenceNumber), [65534, 65535, 0]);
      expect(Vp8Descriptor.parse(packets.first.payload).pictureId, 300);
      final d = Vp8Depacketizer();
      expect(_feed(packets, d.push), [frame]);
    });

    test('a lost fragment drops the frame; the next frame recovers', () {
      final f1 = _frame(3000, 1);
      final f2 = _frame(500, 2);
      final p1 = packetizeVp8Frame(
          frame: f1, ssrc: 1, timestamp: 90, startSeq: 10);
      final p2 = packetizeVp8Frame(
          frame: f2, ssrc: 1, timestamp: 180, startSeq: 13);
      final d = Vp8Depacketizer();
      expect(_feed([...p1, ...p2], d.push, drop: {1}), [f2]);
    });
  });

  group('VP9', () {
    test('non-flexible descriptor with layer indices and TL0PICIDX', () {
      // I=1 L=1 B=1 E=1; PID 15-bit 0x1234; TID=2 U=1 SID=1 D=0; TL0 0x33
      final d = Vp9Descriptor.parse(
          _b([0xAC, 0x92, 0x34, 0x52, 0x33, 0xAA]));
      expect(d.pictureId, 0x1234);
      expect(d.tid, 2);
      expect(d.switchingUp, isTrue);
      expect(d.sid, 1);
      expect(d.interLayerDependency, isFalse);
      expect(d.tl0PicIdx, 0x33);
      expect(d.beginningOfFrame, isTrue);
      expect(d.endOfFrame, isTrue);
      expect(d.size, 5);
    });

    test('flexible descriptor with P_DIFFs', () {
      // I=1 P=1 F=1 B=1; PID 7-bit 5; P_DIFF 1 (N=1), P_DIFF 2 (N=0)
      final d = Vp9Descriptor.parse(_b([0xD8, 0x05, 0x03, 0x04, 0xAA]));
      expect(d.interPicturePredicted, isTrue);
      expect(d.flexible, isTrue);
      expect(d.pDiffs, [1, 2]);
      expect(d.size, 4);
    });

    test('flexible mode with layer indices has no TL0PICIDX', () {
      // I P L F B; PID 5; TID=1 SID=0; P_DIFFs 1, 2
      final d =
          Vp9Descriptor.parse(_b([0xF8, 0x05, 0x20, 0x03, 0x04, 0xAA]));
      expect(d.tid, 1);
      expect(d.tl0PicIdx, isNull);
      expect(d.pDiffs, [1, 2]);
      expect(d.size, 5);
    });

    test('scalability structure with resolutions and picture group', () {
      // B=1 V=1; SS: N_S=1 (2 layers) Y=1 G=1;
      // 640x360, 1280x720; N_G=1: TID=0 U=0 R=1, P_DIFF=1
      final d = Vp9Descriptor.parse(_b([
        0x0A, 0x38, //
        0x02, 0x80, 0x01, 0x68, 0x05, 0x00, 0x02, 0xD0,
        0x01, 0x04, 0x01, 0xAA,
      ]));
      expect(d.ss!.spatialLayers, 2);
      expect(d.ss!.resolutions, [(640, 360), (1280, 720)]);
      expect(d.ss!.pictureGroup.single.pDiffs, [1]);
      expect(d.size, 13);
    });

    test('keyframe: not inter-predicted, start of frame, base spatial layer',
        () {
      expect(vp9IsKeyframe(_b([0x08, 0x00])), isTrue); // B
      expect(vp9IsKeyframe(_b([0x48, 0x00])), isFalse); // P B
      expect(vp9IsKeyframe(_b([0x00, 0x00])), isFalse); // not B
      // L=1 with SID=1: not the base layer.
      expect(vp9IsKeyframe(_b([0x28, 0x02, 0x00, 0x00])), isFalse);
    });

    test('packetize -> depacketize round-trips with B/E boundaries', () {
      final frame = _frame(2500);
      final packets = packetizeVp9Frame(
          frame: frame, ssrc: 2, timestamp: 0, startSeq: 1, pictureId: 77);
      final descs = packets.map((p) => Vp9Descriptor.parse(p.payload)).toList();
      expect(descs.map((d) => d.beginningOfFrame), [true, false, false]);
      expect(descs.map((d) => d.endOfFrame), [false, false, true]);
      expect(descs.map((d) => d.pictureId).toSet(), {77});
      expect(_feed(packets, Vp9Depacketizer().push), [frame]);
    });
  });

  group('AV1', () {
    test('LEB128 round-trips', () {
      for (final v in [0, 1, 127, 128, 300, 16383, 16384, 1 << 28]) {
        final bytes = writeLeb128(v);
        final (value, len) = readLeb128(bytes, 0);
        expect((value, len), (v, bytes.length));
      }
      expect(writeLeb128(300), [0xAC, 0x02]);
    });

    test('aggregation header bits', () {
      final h = Av1AggregationHeader.parse(0xD8); // Z Y W=1 N
      expect(h.continuesFromPrevious, isTrue);
      expect(h.continuesInNext, isTrue);
      expect(h.obuCount, 1);
      expect(h.newCodedVideoSequence, isTrue);
    });

    // Low-overhead temporal unit: temporal delimiter, sequence header,
    // frame. OBU header byte: type << 3 | has_size_field (0x02).
    Uint8List tu(Uint8List framePayload) => Uint8List.fromList([
          0x12, 0x00, // temporal delimiter (type 2), size 0
          0x0A, 0x03, 1, 2, 3, // sequence header (type 1), size 3
          0x32, ...writeLeb128(framePayload.length), ...framePayload, // frame
        ]);

    test('packetize drops the temporal delimiter and marks a new sequence',
        () {
      final packets = packetizeAv1TemporalUnit(
          temporalUnit: tu(_frame(3000)), ssrc: 3, timestamp: 0, startSeq: 0);
      expect(packets.length, greaterThan(2));
      expect(av1IsKeyframe(packets.first.payload), isTrue);
      // First element: LEB128 length (1 byte), then the sequence header OBU
      // header with obu_has_size_field cleared, as RTP requires.
      final firstObuHeader = packets.first.payload[2];
      expect((firstObuHeader >> 3) & 0x0f, 1);
      expect(firstObuHeader & 0x02, 0);
      expect(packets.map((p) => p.header.marker).last, isTrue);
      final headers = packets
          .map((p) => Av1AggregationHeader.parse(p.payload[0]))
          .toList();
      expect(headers.first.continuesFromPrevious, isFalse);
      expect(headers.last.continuesInNext, isFalse);
      for (var i = 0; i + 1 < headers.length; i++) {
        expect(headers[i].continuesInNext, headers[i + 1].continuesFromPrevious);
      }
    });

    test('packetize -> depacketize restores the OBUs (minus the TD)', () {
      final frame = _frame(3000, 9);
      final packets = packetizeAv1TemporalUnit(
          temporalUnit: tu(frame), ssrc: 3, timestamp: 0, startSeq: 0);
      final out = _feed(packets, Av1Depacketizer().push);
      expect(out, [tu(frame).sublist(2)]);
    });

    test('a delta temporal unit is not a keyframe', () {
      final delta = Uint8List.fromList([0x32, 0x02, 7, 7]); // frame only
      final packets = packetizeAv1TemporalUnit(
          temporalUnit: delta, ssrc: 3, timestamp: 0, startSeq: 0);
      expect(av1IsKeyframe(packets.single.payload), isFalse);
      expect(_feed(packets, Av1Depacketizer().push), [delta]);
    });

    test('a lost fragment drops the temporal unit', () {
      final packets = packetizeAv1TemporalUnit(
          temporalUnit: tu(_frame(3000)), ssrc: 3, timestamp: 0, startSeq: 0);
      expect(_feed(packets, Av1Depacketizer().push, drop: {1}), isEmpty);
    });
  });

  group('Opus', () {
    test('one frame per packet, marker clear, payload untouched', () {
      final frame = _frame(120);
      final p = packetizeOpusFrame(
          frame: frame, ssrc: 4, timestamp: 960, sequenceNumber: 7);
      expect(p.payload, frame);
      expect(p.header.payloadType, 111);
      expect(p.header.marker, isFalse);
      expect(p.header.timestamp, 960);
    });
  });

  test('H.264 helpers are re-exported', () {
    final packets = packetizeH264AccessUnit(
        nalus: [_b([0x65, 1, 2, 3])], ssrc: 5, timestamp: 0, startSeq: 0);
    expect(H264RtpDepacketizer().push(packets.single.payload), isNotEmpty);
  });
}
