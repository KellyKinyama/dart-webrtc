// RTP payload formats ported from rtp-packet: G.711/G.722, RFC 4733 DTMF,
// RFC 2198 RED, RFC 3640 AAC-hbr and RFC 7798 H.265.

import 'dart:typed_data';

import 'package:pure_dart_webrtc/rtp.dart';
import 'package:pure_dart_webrtc/rtp_codecs.dart';
import 'package:test/test.dart';

Uint8List _bytes(int n, [int seed = 0]) =>
    Uint8List.fromList(List.generate(n, (i) => (i * 7 + seed) & 0xff));

/// Through the wire and back, as a receiver sees it.
Packet _wire(Packet p) => Packet.unmarshal(Uint8List.fromList(p.rawData));

/// A received packet with a hand-made payload.
Packet buildRtpPacket({
  required int payloadType,
  required int ssrc,
  required int timestamp,
  required int sequenceNumber,
  required bool marker,
  required Uint8List payload,
}) {
  final raw = Uint8List(12 + payload.length)
    ..[0] = 0x80
    ..[1] = (marker ? 0x80 : 0) | payloadType
    ..setRange(12, 12 + payload.length, payload);
  ByteData.sublistView(raw)
    ..setUint16(2, sequenceNumber)
    ..setUint32(4, timestamp)
    ..setUint32(8, ssrc);
  return Packet.unmarshal(raw);
}

void main() {
  group('G.711 / G.722', () {
    test('a 20 ms block is one packet', () {
      final ps = packetizeG711(
          data: _bytes(160),
          ssrc: 0x01020304,
          timestamp: 1000,
          sequenceNumber: 7,
          aLaw: true,
          marker: true);
      expect(ps, hasLength(1));
      final p = _wire(ps.single);
      expect(p.header.payloadType, pcmaPayloadType);
      expect(p.header.marker, isTrue);
      expect(p.header.timestamp, 1000);
      expect(p.header.ssrc, 0x01020304);
      expect(p.payload, _bytes(160));
      expect(
          packetizeG711(
                  data: _bytes(160), ssrc: 1, timestamp: 0, sequenceNumber: 0)
              .single
              .header
              .payloadType,
          pcmuPayloadType);
    });

    test('a block over the limit is split, timestamps by octets', () {
      final ps = packetizeG722(
          data: _bytes(500),
          ssrc: 1,
          timestamp: 0xfffffff0,
          sequenceNumber: 0xffff,
          marker: true,
          maxPayloadSize: 200);
      expect(ps.map((p) => p.payload.length), [200, 200, 100]);
      expect(ps.map((p) => p.header.timestamp), [
        0xfffffff0,
        (0xfffffff0 + 200) & 0xffffffff,
        (0xfffffff0 + 400) & 0xffffffff
      ]);
      expect(ps.map((p) => p.header.sequenceNumber), [0xffff, 0, 1]);
      expect(ps.map((p) => p.header.marker), [true, false, false]);
      expect(ps.every((p) => p.header.payloadType == g722PayloadType), isTrue);
    });
  });

  group('DTMF (RFC 4733)', () {
    test('payload layout and parsing', () {
      const ev =
          TelephoneEvent(event: 11, end: true, volume: 10, duration: 800);
      expect(ev.toBytes(), [11, 0x8a, 0x03, 0x20]);
      final back = TelephoneEvent.parse(ev.toBytes())!;
      expect(back.tone, '#');
      expect(back.end, isTrue);
      expect(back.volume, 10);
      expect(back.duration, 800);
      expect(TelephoneEvent.parse(Uint8List(3)), isNull);
      expect(TelephoneEvent.codeForTone('d'), 15);
      expect(TelephoneEvent.codeForTone('x'), isNull);
    });

    test('event: fixed timestamp, marker first, three end packets', () {
      var seq = 100;
      final tx = DtmfPacketizer(
          ssrc: 9, payloadType: 101, nextSequenceNumber: () => seq++);
      tx.startEvent('5', 4000);
      final ps = [
        tx.update(const Duration(milliseconds: 50)),
        tx.update(const Duration(milliseconds: 50)),
        ...tx.endEvent(const Duration(milliseconds: 50)),
      ];
      expect(tx.active, isFalse);
      expect(ps.map((p) => p.header.sequenceNumber), [100, 101, 102, 103, 104]);
      expect(ps.every((p) => p.header.timestamp == 4000), isTrue);
      expect(
          ps.map((p) => p.header.marker), [true, false, false, false, false]);
      final evs = ps.map((p) => TelephoneEvent.parse(p.payload)!).toList();
      expect(evs.map((e) => e.duration), [400, 800, 1200, 1200, 1200]);
      expect(evs.map((e) => e.end), [false, false, true, true, true]);

      final rx = DtmfDepacketizer();
      final tones =
          ps.map((p) => rx.push(_wire(p))).whereType<DtmfTone>().toList();
      expect(tones, hasLength(1));
      expect(tones.single.tone, '5');
      expect(tones.single.duration, 1200);
      expect(tones.single.timestamp, 4000);
    });

    test('a tone longer than 16 bits of duration goes on in segments', () {
      final tx = DtmfPacketizer(ssrc: 9, payloadType: 101, clockRate: 48000);
      final rx = DtmfDepacketizer();
      tx.startEvent('1', 0);
      final ps = <Packet>[];
      for (var i = 0; i < 60; i++) {
        ps.add(tx.update(const Duration(milliseconds: 50))); // 3 s
      }
      ps.addAll(tx.endEvent());
      final tss = ps.map((p) => p.header.timestamp).toSet();
      expect(tss, {0, 0xffff, 0x1fffe}, reason: 'three segments');
      final tones =
          ps.map((p) => rx.push(_wire(p))).whereType<DtmfTone>().toList();
      expect(tones.single.duration, 144000, reason: '3 s at 48 kHz');
      expect(tones.single.timestamp, 0);
    });

    test('back-to-back tones are both reported', () {
      final tx = DtmfPacketizer(ssrc: 9, payloadType: 101);
      final rx = DtmfDepacketizer();
      final got = <String>[];
      for (final (tone, ts) in [('1', 0), ('2', 2000)]) {
        tx.startEvent(tone, ts);
        for (final p in [
          tx.update(const Duration(milliseconds: 40)),
          ...tx.endEvent(const Duration(milliseconds: 40)),
        ]) {
          final t = rx.push(_wire(p));
          if (t != null) got.add(t.tone);
        }
      }
      expect(got, ['1', '2']);
    });

    test('rejects bad input', () {
      final tx = DtmfPacketizer(ssrc: 1, payloadType: 101);
      expect(() => tx.update(Duration.zero), throwsStateError);
      expect(() => tx.startEvent('Z', 0), throwsArgumentError);
      tx.startEvent('A', 0);
      expect(() => tx.update(const Duration(milliseconds: -1)),
          throwsArgumentError);
    });
  });

  group('RED (RFC 2198)', () {
    test('wire format: redundant header, primary header, blocks', () {
      final tx = RedPacketizer(ssrc: 1, payloadType: 63, innerPayloadType: 111);
      final a = tx.packetize(_bytes(3, 1), 960);
      expect(a.payload, [111, ..._bytes(3, 1)]);
      expect(a.header.marker, isTrue);
      final b = tx.packetize(_bytes(2, 2), 1920);
      expect(b.header.marker, isFalse);
      expect(b.payload, [
        0x80 | 111, 960 >> 6, ((960 & 0x3f) << 2) | 0, 3, // redundant
        111, // primary
        ..._bytes(3, 1), ..._bytes(2, 2),
      ]);
      final blocks = parseRed(b.payload)!;
      expect(blocks.map((x) => x.timestampOffset), [960, 0]);
      expect(blocks.map((x) => x.primary), [false, true]);
    });

    test('a lost packet is recovered from the next one, once', () {
      final tx = RedPacketizer(
          ssrc: 1, payloadType: 63, innerPayloadType: 111, redundancy: 2);
      final buf = Uint8List(4);
      final ps = <Packet>[];
      for (var i = 0; i < 5; i++) {
        buf.fillRange(0, 4, i); // the caller reuses its buffer
        ps.add(_wire(tx.packetize(buf, i * 960)));
      }
      final rx = RedDepacketizer();
      final frames = [
        for (final i in [0, 3, 4]) ...rx.push(ps[i]), // 1 and 2 lost
      ];
      expect(frames.map((f) => f.timestamp), [0, 960, 1920, 2880, 3840]);
      expect(frames.map((f) => f.recovered), [false, true, true, false, false]);
      expect(frames.map((f) => f.data.first), [0, 1, 2, 3, 4]);
      expect(frames.every((f) => f.payloadType == 111), isTrue);
    });

    test('a redundant copy with offset 0 does not duplicate the primary', () {
      final payload = Uint8List.fromList([
        0x80 | 111, 0, 0, 2, 111, 0xaa, 0xbb, 0xcc, //
      ]);
      final p = buildRtpPacket(
          payloadType: 63,
          ssrc: 1,
          timestamp: 500,
          sequenceNumber: 1,
          marker: false,
          payload: payload);
      final frames = RedDepacketizer().push(p);
      expect(frames, hasLength(1));
      expect(frames.single.recovered, isFalse);
      expect(frames.single.data, [0xcc]);
    });

    test('malformed payloads', () {
      expect(parseRed(Uint8List.fromList([0x80, 0, 0])), isNull);
      expect(
          parseRed(Uint8List.fromList([0x80 | 111, 0, 0, 9, 111, 1])), isNull);
      expect(parseRed(Uint8List(0)), isNull);
    });
  });

  group('AAC (RFC 3640, AAC-hbr)', () {
    test('one AU per packet: AU-headers-length 16, AU-size', () {
      final ps = packetizeAacFrame(
          frame: _bytes(300), ssrc: 1, timestamp: 1024, sequenceNumber: 5);
      expect(ps, hasLength(1));
      expect(ps.single.payload.sublist(0, 4),
          [0x00, 0x10, 300 >> 5, (300 << 3) & 0xff]);
      expect(ps.single.header.marker, isTrue);
      final rx = AacDepacketizer();
      final au = rx.push(_wire(ps.single)).single;
      expect(au.data, _bytes(300));
      expect(au.timestamp, 1024);
    });

    test('fragmented AU is reassembled; a lost fragment drops it', () {
      final ps = packetizeAacFrame(
          frame: _bytes(2000),
          ssrc: 1,
          timestamp: 0,
          sequenceNumber: 0xfffe,
          maxPayloadSize: 504);
      expect(ps, hasLength(4));
      expect(ps.map((p) => p.header.marker), [false, false, false, true]);
      final rx = AacDepacketizer();
      expect(
          [for (final p in ps) ...rx.push(_wire(p))].single.data, _bytes(2000));
      expect([
        for (final i in [0, 2, 3]) ...AacDepacketizer().push(_wire(ps[i])),
      ], isEmpty);
    });

    test('several AUs in one packet', () {
      final payload = Uint8List.fromList([
        0x00, 0x20, // 2 headers
        0x00, 3 << 3, 0x00, 2 << 3, //
        1, 2, 3, 4, 5,
      ]);
      final p = buildRtpPacket(
          payloadType: 97,
          ssrc: 1,
          timestamp: 2048,
          sequenceNumber: 0,
          marker: true,
          payload: payload);
      final aus = AacDepacketizer().push(p);
      expect(aus.map((a) => a.data), [
        [1, 2, 3],
        [4, 5],
      ]);
      expect(aus.map((a) => a.timestamp), [2048, 3072]);
    });

    test('limits', () {
      expect(
          packetizeAacFrame(
              frame: Uint8List(8192), ssrc: 1, timestamp: 0, sequenceNumber: 0),
          isEmpty);
      final p = buildRtpPacket(
          payloadType: 97,
          ssrc: 1,
          timestamp: 0,
          sequenceNumber: 0,
          marker: true,
          payload: Uint8List.fromList([0x00, 0x0d, 0, 0]));
      expect(() => AacDepacketizer().push(p), throwsFormatException);
    });
  });

  group('H.265 (RFC 7798)', () {
    // NAL header: type << 1 (F=0, LayerId=0), then TID+1 = 1.
    Uint8List nal(int type, int len, [int seed = 0]) =>
        Uint8List.fromList([type << 1, 1, ..._bytes(len - 2, seed)]);

    test('small NAL units: single packets, marker on the last', () {
      final nalus = [nal(32, 20), nal(33, 30), nal(34, 10), nal(19, 400)];
      final ps = packetizeH265AccessUnit(
          nalus: nalus, ssrc: 1, timestamp: 9000, startSeq: 1);
      expect(ps, hasLength(4));
      expect(ps.map((p) => p.header.marker), [false, false, false, true]);
      expect(h265IsKeyframe(ps.last.payload), isTrue);
      expect(h265IsKeyframe(ps.first.payload), isFalse);
      final rx = H265Depacketizer();
      final au =
          ps.map((p) => rx.push(_wire(p))).whereType<H265AccessUnit>().single;
      expect(au.nalus, nalus);
      expect(au.keyframe, isTrue);
      expect(au.timestamp, 9000);
      expect(au.annexB.sublist(0, 6), [0, 0, 0, 1, 32 << 1, 1]);
    });

    test('FU: header bytes, reassembly, loss', () {
      final big = nal(1, 3000, 3);
      final ps = packetizeH265AccessUnit(
          nalus: [big],
          ssrc: 1,
          timestamp: 0,
          startSeq: 0xffff,
          maxPayloadSize: 1000);
      expect(ps, hasLength(4));
      expect(ps.first.payload.sublist(0, 3), [49 << 1, 1, 0x80 | 1]);
      expect(ps[1].payload[2], 1);
      expect(ps.last.payload[2], 0x40 | 1);
      final rx = H265Depacketizer();
      final au =
          ps.map((p) => rx.push(_wire(p))).whereType<H265AccessUnit>().single;
      expect(au.nalus.single, big);
      expect(au.keyframe, isFalse);
      final lossy = H265Depacketizer();
      expect(
          [
            for (final i in [0, 2, 3]) lossy.push(_wire(ps[i]))
          ].whereType<H265AccessUnit>(),
          isEmpty);
    });

    test('APs pack VPS/SPS/PPS with the IDR', () {
      final nalus = [nal(32, 20), nal(33, 30), nal(34, 10), nal(19, 100)];
      final ps = packetizeH265AccessUnit(
          nalus: nalus, ssrc: 1, timestamp: 0, startSeq: 0, aggregate: true);
      expect(ps, hasLength(1));
      expect(ps.single.payload[0] >> 1, 48);
      expect(h265IsKeyframe(ps.single.payload), isTrue);
      final au = H265Depacketizer().push(_wire(ps.single))!;
      expect(au.nalus, nalus);
      expect(au.keyframe, isTrue);
    });

    test('an unfinished AU is dropped at a new timestamp', () {
      final a = packetizeH265AccessUnit(
          nalus: [nal(1, 50), nal(1, 50)], ssrc: 1, timestamp: 0, startSeq: 0);
      final b = packetizeH265AccessUnit(
          nalus: [nal(1, 40)], ssrc: 1, timestamp: 3000, startSeq: 2);
      final rx = H265Depacketizer();
      expect(rx.push(_wire(a.first)), isNull); // a.last lost
      final au = rx.push(_wire(b.single))!;
      expect(au.nalus, hasLength(1));
      expect(au.timestamp, 3000);
    });

    test('Annex-B input through splitAnnexB', () {
      final stream = Uint8List.fromList([
        0, 0, 0, 1, ...nal(32, 8), 0, 0, 1, ...nal(19, 12), //
      ]);
      final ps = packetizeH265AccessUnit(
          nalus: splitAnnexB(stream), ssrc: 1, timestamp: 0, startSeq: 0);
      expect(ps.map((p) => p.payload[0] >> 1), [32, 19]);
    });
  });
}
