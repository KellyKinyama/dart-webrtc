// W1 — public RTCP library (parse + marshal).
//
// Byte vectors marked "pion" are taken from github.com/pion/rtcp tests
// (MIT, (c) The Pion community); the others are derived from the RFCs.

import 'dart:math';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/rtcp.dart';
import 'package:test/test.dart';

Uint8List _b(List<int> bytes) => Uint8List.fromList(bytes);

T _single<T extends RtcpPacket>(List<int> bytes) {
  final packets = parseRtcp(_b(bytes));
  expect(packets, hasLength(1));
  return packets.single as T;
}

// pion sender_report_test.go "valid", with the length field corrected from
// 7 to 12: pion parses a single packet against the whole buffer and never
// checks it, but the 52-byte packet is 13 words long.
const _srBytes = [
  0x81, 0xc8, 0x0, 0xc, 0x90, 0x2f, 0x9e, 0x2e, //
  0xda, 0x8b, 0xd1, 0xfc, 0xdd, 0xdd, 0xa0, 0x5a,
  0xaa, 0xf4, 0xed, 0xd5, 0x00, 0x00, 0x00, 0x01,
  0x00, 0x00, 0x00, 0x02, 0xbc, 0x5e, 0x9a, 0x40,
  0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x46, 0xe1,
  0x0, 0x0, 0x1, 0x11, 0x9, 0xf3, 0x64, 0x32,
  0x0, 0x2, 0x4a, 0x79,
];

// pion sender_report_test.go "with extension". pion reads the trailing 28
// bytes as a profile extension, but the SR's length field ends it after 28
// bytes and the rest is a complete SDES packet.
const _srThenSdes = [
  0x80, 0xc8, 0x0, 0x6, 0x2b, 0x7e, 0xc0, 0xc5, //
  0xe0, 0x20, 0xa2, 0xa9, 0x52, 0xa5, 0x3f, 0xc0,
  0x2e, 0x48, 0xa5, 0x52, 0x0, 0x0, 0x0, 0x46,
  0x0, 0x0, 0x12, 0x1d,
  // profile-specific extension (28 bytes)
  0x81, 0xca, 0x0, 0x6, 0x2b, 0x7e, 0xc0, 0xc5,
  0x1, 0x10, 0x4c, 0x63, 0x49, 0x66, 0x7a, 0x58,
  0x6f, 0x6e, 0x44, 0x6f, 0x72, 0x64, 0x53, 0x65,
  0x57, 0x36, 0x0, 0x0,
];

// pion receiver_estimated_maximum_bitrate_test.go (real Chrome data)
const _rembBytes = [
  143, 206, 0, 5, 0, 0, 0, 1, 0, 0, 0, 0, 82, 69, 77, 66, //
  1, 26, 32, 223, 72, 116, 237, 22,
];

void main() {
  group('SenderReport', () {
    test('parses the pion vector', () {
      final sr = _single<SenderReport>(_srBytes);
      expect(sr.ssrc, 0x902f9e2e);
      expect(sr.ntpTime, 0xda8bd1fcdddda05a);
      expect(sr.rtpTime, 0xaaf4edd5);
      expect(sr.packetCount, 1);
      expect(sr.octetCount, 2);
      expect(sr.reports, hasLength(1));
      final r = sr.reports.single;
      expect(r.ssrc, 0xbc5e9a40);
      expect(r.fractionLost, 0);
      expect(r.totalLost, 0);
      expect(r.lastSequenceNumber, 0x46e1);
      expect(r.jitter, 273);
      expect(r.lastSenderReport, 0x9f36432);
      expect(r.delay, 150137);
      expect(sr.profileExtensions, isEmpty);
    });

    test('marshals back to the pion vector', () {
      expect(_single<SenderReport>(_srBytes).marshal(), _srBytes);
    });

    test('parses pion\'s "with extension" vector as SR + SDES', () {
      final packets = parseRtcp(_b(_srThenSdes));
      expect(packets.map((p) => p.runtimeType),
          [SenderReport, SourceDescription]);
      final sr = packets[0] as SenderReport;
      expect(sr.packetCount, 70);
      expect(sr.octetCount, 4637);
      expect(sr.profileExtensions, isEmpty);
      final sdes = packets[1] as SourceDescription;
      expect(sdes.chunks.single.source, 0x2b7ec0c5);
      expect(sdes.chunks.single.items.single.text, 'LcIfzXonDordSeW6');
      expect(marshalRtcp(packets), _srThenSdes);
    });

    test('keeps profile-specific extensions inside the length', () {
      final bytes = [..._srThenSdes.sublist(0, 28), 1, 2, 3, 4]..[3] = 7;
      final sr = _single<SenderReport>(bytes);
      expect(sr.profileExtensions, [1, 2, 3, 4]);
      expect(sr.marshal(), bytes);
    });

    test('rejects a report count larger than the packet', () {
      final bad = [..._srBytes]..[0] = 0x82; // claims 2 reports
      expect(() => parseRtcp(_b(bad)), throwsA(isA<RtcpFormatException>()));
    });

    test('round-trips values at the edges of their fields', () {
      final sr = SenderReport(
        ssrc: 0xffffffff,
        ntpTime: 0xffffffffffffffff,
        rtpTime: 0xffffffff,
        packetCount: 0xffffffff,
        octetCount: 0xffffffff,
        reports: [
          ReceptionReport(
            ssrc: 1,
            fractionLost: 255,
            totalLost: 0xffffff,
            lastSequenceNumber: 0xffffffff,
            jitter: 0xffffffff,
            lastSenderReport: 0xffffffff,
            delay: 0xffffffff,
          ),
        ],
      );
      final back = _single<SenderReport>(sr.marshal());
      expect(back.ntpTime, 0xffffffffffffffff);
      expect(back.reports.single.totalLost, 0xffffff);
      expect(back.reports.single.fractionLost, 255);
    });

    test('destination SSRCs include the reports and the sender', () {
      expect(_single<SenderReport>(_srBytes).destinationSsrcs,
          containsAll([0xbc5e9a40, 0x902f9e2e]));
    });
  });

  group('ReceiverReport', () {
    test('round-trips reports and a profile extension', () {
      final rr = ReceiverReport(
        ssrc: 0x902f9e2e,
        reports: [
          ReceptionReport(
            ssrc: 0xbc5e9a40,
            fractionLost: 3,
            totalLost: 1000,
            lastSequenceNumber: 0x46e1,
            jitter: 273,
            lastSenderReport: 0x9f36432,
            delay: 150137,
          ),
        ],
        profileExtensions: _b([1, 2, 3, 4]),
      );
      final bytes = rr.marshal();
      expect(bytes.sublist(0, 4), [0x81, 0xc9, 0x0, 0x8]);
      final back = _single<ReceiverReport>(bytes);
      expect(back.ssrc, 0x902f9e2e);
      expect(back.reports.single.totalLost, 1000);
      expect(back.reports.single.fractionLost, 3);
      expect(back.profileExtensions, [1, 2, 3, 4]);
      expect(back.destinationSsrcs, [0xbc5e9a40]);
    });

    test('refuses more than 31 reports', () {
      final rr = ReceiverReport(
          ssrc: 1,
          reports: List.generate(32, (i) => ReceptionReport(ssrc: i)));
      expect(rr.marshal, throwsArgumentError);
    });
  });

  group('SourceDescription', () {
    // RFC 3550 §6.5: SSRC + CNAME item, null-terminated, padded to 32 bits.
    const bytes = [
      0x81, 0xca, 0x0, 0x4, 0x10, 0x00, 0x00, 0x00, //
      0x01, 0x07, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
      0x67, 0x00, 0x00, 0x00,
    ];

    test('parses a CNAME chunk', () {
      final sdes = _single<SourceDescription>(bytes);
      expect(sdes.chunks.single.source, 0x10000000);
      expect(sdes.chunks.single.items.single.type, SdesItemType.cname);
      expect(sdes.chunks.single.items.single.text, 'abcdefg');
      expect(sdes.destinationSsrcs, [0x10000000]);
    });

    test('marshals to the RFC layout', () {
      expect(SourceDescription.cname(0x10000000, 'abcdefg').marshal(), bytes);
    });

    test('a chunk ending exactly on a word boundary gets a null word', () {
      // 4 (ssrc) + 2 + 2 ("ab") = 8: the terminator needs a whole word.
      final bytes = SourceDescription.cname(1, 'ab').marshal();
      expect(bytes.length, 4 + 12);
      expect(bytes.sublist(12), [0, 0, 0, 0]);
      expect(_single<SourceDescription>(bytes).chunks.single.items.single.text,
          'ab');
    });

    test('round-trips several chunks and items', () {
      final sdes = SourceDescription([
        SdesChunk(1, [
          SdesItem(SdesItemType.cname, 'one'),
          SdesItem(SdesItemType.name, 'Ünïcode'),
        ]),
        SdesChunk(2, [SdesItem(SdesItemType.tool, 'pure_dart_webrtc')]),
      ]);
      final back = _single<SourceDescription>(sdes.marshal());
      expect(back.chunks.map((c) => c.source), [1, 2]);
      expect(back.chunks[0].items[1].text, 'Ünïcode');
      expect(back.chunks[1].items.single.type, SdesItemType.tool);
    });
  });

  group('Goodbye', () {
    test('round-trips sources and a reason', () {
      final bye = Goodbye(sources: [1, 2], reason: 'FOO');
      final bytes = bye.marshal();
      expect(bytes.sublist(0, 4), [0x82, 0xcb, 0x0, 0x3]);
      final back = _single<Goodbye>(bytes);
      expect(back.sources, [1, 2]);
      expect(back.reason, 'FOO');
    });

    test('a reason is optional', () {
      final back = _single<Goodbye>(Goodbye(sources: [7]).marshal());
      expect(back.reason, isNull);
      expect(back.destinationSsrcs, [7]);
    });

    test('an odd-length reason is padded to 32 bits', () {
      final bytes = Goodbye(sources: [7], reason: 'hello').marshal();
      // 4 header + 4 source + (1 + 5 -> 8) reason
      expect(bytes.length, 16);
      expect(bytes.sublist(0, 4), [0x81, 0xcb, 0x0, 0x3]);
      expect(_single<Goodbye>(bytes).reason, 'hello');
    });
  });

  group('TransportLayerNack', () {
    // PID 0x00aa, BLP 0x8001: lost 0xaa, 0xab (bit 0) and 0xba (bit 15).
    const bytes = [
      0x81, 0xcd, 0x0, 0x3, 0x0, 0x0, 0x0, 0x1, //
      0x0, 0x0, 0x0, 0x2, 0x0, 0xaa, 0x80, 0x01,
    ];

    test('parses and expands the lost packet list', () {
      final nack = _single<TransportLayerNack>(bytes);
      expect(nack.senderSsrc, 1);
      expect(nack.mediaSsrc, 2);
      expect(nack.pairs.single.packetId, 0xaa);
      expect(nack.pairs.single.lostPackets, 0x8001);
      expect(nack.lostSequenceNumbers, [0xaa, 0xab, 0xba]);
      expect(nack.marshal(), bytes);
    });

    test('a loss exactly 16 after the packet id shares its pair', () {
      final pairs = NackPair.fromSequenceNumbers([100, 116, 117]);
      expect(pairs.map((p) => (p.packetId, p.lostPackets)),
          [(100, 0x8000), (117, 0)]);
    });

    test('builds pairs from sequence numbers, across the 16-bit wrap', () {
      final pairs = NackPair.fromSequenceNumbers([0xfffe, 0xffff, 0, 20, 40]);
      expect(pairs.map((p) => p.packetId), [0xfffe, 20, 40]);
      expect(pairs.first.lostPackets, 0x3); // +1 and +2 (wrapped to 0)
      final nack =
          TransportLayerNack(senderSsrc: 1, mediaSsrc: 2, pairs: pairs);
      expect(_single<TransportLayerNack>(nack.marshal()).lostSequenceNumbers,
          [0xfffe, 0xffff, 0, 20, 40]);
    });
  });

  group('PictureLossIndication', () {
    test('round-trips', () {
      const bytes = [
        0x81, 0xce, 0x0, 0x2, 0x90, 0x2f, 0x9e, 0x2e, //
        0x90, 0x2f, 0x9e, 0x2f,
      ];
      final pli = _single<PictureLossIndication>(bytes);
      expect(pli.senderSsrc, 0x902f9e2e);
      expect(pli.mediaSsrc, 0x902f9e2f);
      expect(pli.destinationSsrcs, [0x902f9e2f]);
      expect(pli.marshal(), bytes);
    });
  });

  group('FullIntraRequest', () {
    test('round-trips entries (RFC 5104 §4.3.1)', () {
      const bytes = [
        0x84, 0xce, 0x0, 0x6, 0x0, 0x0, 0x0, 0x1, //
        0x0, 0x0, 0x0, 0x0, //
        0x0, 0x0, 0x0, 0x2, 0x2a, 0x0, 0x0, 0x0,
        0x0, 0x0, 0x0, 0x3, 0xff, 0x0, 0x0, 0x0,
      ];
      final fir = _single<FullIntraRequest>(bytes);
      expect(fir.senderSsrc, 1);
      expect(fir.entries.map((e) => e.ssrc), [2, 3]);
      expect(fir.entries.map((e) => e.sequenceNumber), [0x2a, 0xff]);
      expect(fir.destinationSsrcs, [2, 3]);
      expect(fir.marshal(), bytes);
    });
  });

  group('ReceiverEstimatedMaximumBitrate', () {
    test('parses real Chrome data (pion)', () {
      final remb = _single<ReceiverEstimatedMaximumBitrate>(_rembBytes);
      expect(remb.senderSsrc, 1);
      expect(remb.bitrate, 8927168);
      expect(remb.ssrcs, [1215622422]);
    });

    test('marshals to the pion vector', () {
      expect(
          ReceiverEstimatedMaximumBitrate(
                  senderSsrc: 1, bitrate: 8927168, ssrcs: [1215622422])
              .marshal(),
          _rembBytes);
    });

    test('rounds the mantissa down (pion)', () {
      final bytes = ReceiverEstimatedMaximumBitrate(
              senderSsrc: 1, bitrate: 8927167, ssrcs: [1215622422])
          .marshal();
      expect(_single<ReceiverEstimatedMaximumBitrate>(bytes).bitrate, 8927104);
    });

    test('clamps to the largest representable value (pion)', () {
      final bytes =
          ReceiverEstimatedMaximumBitrate(senderSsrc: 0, bitrate: double.maxFinite)
              .marshal();
      expect(bytes, [
        143, 206, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 82, 69, 77, 66, //
        0, 255, 255, 255,
      ]);
      expect(_single<ReceiverEstimatedMaximumBitrate>(bytes).bitrate,
          0x3ffff * pow(2.0, 63));
    });

    test('negative bitrates are rejected', () {
      expect(
          ReceiverEstimatedMaximumBitrate(senderSsrc: 0, bitrate: -1).marshal,
          throwsArgumentError);
    });
  });

  group('TransportLayerCC', () {
    // pion transport_layer_cc_test.go "example2": two 2-bit status vectors.
    const example2 = [
      0xaf, 0xcd, 0x0, 0x6, 0xfa, 0x17, 0xfa, 0x17, //
      0x19, 0x3d, 0xd8, 0xbb, 0x1, 0x74, 0x0, 0xe,
      0x45, 0xb1, 0x5a, 0x40, 0xd8, 0x0, 0xf0, 0xff,
      0xd0, 0x0, 0x0, 0x3,
    ];
    // pion "example3": two run-length chunks, large deltas, no padding room.
    const example3 = [
      0xaf, 0xcd, 0x0, 0x7, 0xfa, 0x17, 0xfa, 0x17, //
      0x19, 0x3d, 0xd8, 0xbb, 0x1, 0x74, 0x0, 0x6,
      0x45, 0xb1, 0x5a, 0x40, 0x40, 0x2, 0x20, 0x04,
      0x1f, 0xfe, 0x1f, 0x9a, 0xd0, 0x0, 0xd0, 0x0,
    ];
    // pion "example4": one run-length chunk of 7 small deltas.
    const example4 = [
      0xaf, 0xcd, 0x0, 0x7, 0xfa, 0x17, 0xfa, 0x17, //
      0x19, 0x3d, 0xd8, 0xbb, 0x0, 0x4, 0x0, 0x7,
      0x10, 0x63, 0x6e, 0x1, 0x20, 0x7, 0x4c, 0x24,
      0x24, 0x10, 0xc, 0xc, 0x10, 0x0, 0x0, 0x3,
    ];
    // pion "example5": a 1-bit status vector.
    const example5 = [
      0xaf, 0xcd, 0x0, 0x6, 0xfa, 0x17, 0xfa, 0x17, //
      0x19, 0x3d, 0xd8, 0xbb, 0x0, 0x1, 0x0, 0xe,
      0x10, 0x63, 0x6d, 0x0, 0xba, 0x0, 0x10, 0xc,
      0xc, 0x10, 0x0, 0x3,
    ];
    // pion "example6": status vector + run-length; chunks describe more
    // symbols than packet_status_count.
    const example6 = [
      0xaf, 0xcd, 0x0, 0x7, 0x9b, 0x74, 0xf6, 0x1f, //
      0x93, 0x71, 0xdc, 0xbc, 0x85, 0x3c, 0x0, 0x9,
      0x63, 0xf9, 0x16, 0xb3, 0xd5, 0x52, 0x0, 0x30,
      0x9b, 0xaa, 0x6a, 0xaa, 0x7b, 0x1, 0x9, 0x1,
    ];

    test('example2: 2-bit status vectors', () {
      final cc = _single<TransportLayerCC>(example2);
      expect(cc.senderSsrc, 4195875351);
      expect(cc.mediaSsrc, 423483579);
      expect(cc.baseSequenceNumber, 372);
      expect(cc.packetStatusCount, 14);
      expect(cc.referenceTime, 4567386);
      expect(cc.fbPktCount, 64);
      final v1 = cc.chunks[0] as TccStatusVectorChunk;
      final v2 = cc.chunks[1] as TccStatusVectorChunk;
      expect(v1.isTwoBit, isTrue);
      expect(v1.symbols, [
        TccSymbol.smallDelta,
        TccSymbol.largeDelta,
        ...List.filled(5, TccSymbol.notReceived),
      ]);
      expect(v2.symbols, [
        TccSymbol.receivedWithoutDelta,
        TccSymbol.notReceived,
        TccSymbol.notReceived,
        ...List.filled(4, TccSymbol.receivedWithoutDelta),
      ]);
      expect(cc.recvDeltas.map((d) => (d.symbol, d.deltaMicros)), [
        (TccSymbol.smallDelta, 52000),
        (TccSymbol.largeDelta, 0),
      ]);
    });

    test('example3: run-length chunks with large deltas', () {
      final cc = _single<TransportLayerCC>(example3);
      final r1 = cc.chunks[0] as TccRunLengthChunk;
      final r2 = cc.chunks[1] as TccRunLengthChunk;
      expect((r1.symbol, r1.runLength), (TccSymbol.largeDelta, 2));
      expect((r2.symbol, r2.runLength), (TccSymbol.smallDelta, 4));
      expect(cc.recvDeltas.map((d) => d.deltaMicros),
          [2047500, 2022500, 52000, 0, 52000, 0]);
    });

    test('example4: run-length small deltas', () {
      final cc = _single<TransportLayerCC>(example4);
      expect(cc.baseSequenceNumber, 4);
      expect(cc.referenceTime, 1074030);
      expect(cc.fbPktCount, 1);
      expect(cc.recvDeltas.map((d) => d.deltaMicros),
          [19000, 9000, 9000, 4000, 3000, 3000, 4000]);
    });

    test('example5: 1-bit status vector', () {
      final cc = _single<TransportLayerCC>(example5);
      final v = cc.chunks.single as TccStatusVectorChunk;
      expect(v.isTwoBit, isFalse);
      expect(v.symbols, [
        TccSymbol.smallDelta,
        TccSymbol.smallDelta,
        TccSymbol.smallDelta,
        TccSymbol.notReceived,
        TccSymbol.smallDelta,
        ...List.filled(9, TccSymbol.notReceived),
      ]);
      expect(cc.recvDeltas.map((d) => d.deltaMicros), [4000, 3000, 3000, 4000]);
    });

    test('example6: deltas only for the first packet_status_count symbols',
        () {
      final cc = _single<TransportLayerCC>(example6);
      expect(cc.packetStatusCount, 9);
      expect(cc.baseSequenceNumber, 34108);
      expect(cc.recvDeltas.map((d) => d.symbol), [
        ...List.filled(5, TccSymbol.smallDelta),
        TccSymbol.largeDelta,
      ]);
      expect(cc.recvDeltas.last.deltaMicros, 0x0109 * 250);
    });

    test('marshal reproduces the correctly padded pion vectors', () {
      expect(_single<TransportLayerCC>(example4).marshal(), example4);
      expect(_single<TransportLayerCC>(example6).marshal(), example6);
    });

    test('marshal pads to 32 bits and sets the padding bit', () {
      // example2 content is 27 bytes: one padding byte with count 1.
      final out = _single<TransportLayerCC>(example2).marshal();
      expect(out.length, 28);
      expect(out[0] & 0x20, 0x20);
      expect(out.last, 1);
      expect(_single<TransportLayerCC>(out).recvDeltas,
          hasLength(2));
    });

    test('chunk encodings match the transport-wide-cc draft examples (pion)',
        () {
      expect(TccRunLengthChunk(TccSymbol.notReceived, 221).toBits(), 0x00DD);
      expect(TccRunLengthChunk(TccSymbol.receivedWithoutDelta, 24).toBits(),
          0x6018);
      expect(
          TccStatusVectorChunk.oneBit([
            TccSymbol.notReceived,
            ...List.filled(5, TccSymbol.smallDelta),
            ...List.filled(3, TccSymbol.notReceived),
            ...List.filled(3, TccSymbol.smallDelta),
            TccSymbol.notReceived,
            TccSymbol.notReceived,
          ]).toBits(),
          0x9F1C);
      expect(
          TccStatusVectorChunk.twoBit([
            TccSymbol.notReceived,
            TccSymbol.receivedWithoutDelta,
            TccSymbol.smallDelta,
            TccSymbol.smallDelta,
            TccSymbol.smallDelta,
            TccSymbol.notReceived,
            TccSymbol.notReceived,
          ]).toBits(),
          0xCD50);
    });

    test('deltas stop at packet_status_count even if symbols carry deltas',
        () {
      // A 2-bit vector of 7 small-delta symbols, but only 3 packets reported.
      final cc = TransportLayerCC(
        senderSsrc: 1,
        mediaSsrc: 2,
        baseSequenceNumber: 10,
        packetStatusCount: 3,
        referenceTime: 0,
        fbPktCount: 0,
        chunks: [
          TccStatusVectorChunk.twoBit(List.filled(7, TccSymbol.smallDelta)),
        ],
        recvDeltas: List.filled(3, TccRecvDelta(TccSymbol.smallDelta, 1000)),
      );
      final back = _single<TransportLayerCC>(cc.marshal());
      expect(back.recvDeltas, hasLength(3));
    });

    test('large deltas are signed', () {
      final cc = TransportLayerCC(
        senderSsrc: 1,
        mediaSsrc: 2,
        baseSequenceNumber: 0,
        packetStatusCount: 2,
        referenceTime: 0xabcdef,
        fbPktCount: 255,
        chunks: [TccRunLengthChunk(TccSymbol.largeDelta, 2)],
        recvDeltas: [
          TccRecvDelta(TccSymbol.largeDelta, -8192000),
          TccRecvDelta(TccSymbol.largeDelta, -250),
        ],
      );
      final back = _single<TransportLayerCC>(cc.marshal());
      expect(back.recvDeltas.map((d) => d.deltaMicros), [-8192000, -250]);
      expect(back.referenceTime, 0xabcdef);
      expect(back.fbPktCount, 255);
    });

    test('out-of-range deltas are rejected on marshal (pion)', () {
      TransportLayerCC withDelta(int symbol, int micros) => TransportLayerCC(
            senderSsrc: 1,
            mediaSsrc: 2,
            baseSequenceNumber: 0,
            packetStatusCount: 1,
            referenceTime: 0,
            fbPktCount: 0,
            chunks: [TccRunLengthChunk(symbol, 1)],
            recvDeltas: [TccRecvDelta(symbol, micros)],
          );
      expect(withDelta(TccSymbol.smallDelta, -250).marshal, throwsArgumentError);
      expect(withDelta(TccSymbol.smallDelta, 256 * 250).marshal,
          throwsArgumentError);
      expect(withDelta(TccSymbol.largeDelta, -32769 * 250).marshal,
          throwsArgumentError);
      expect(withDelta(TccSymbol.largeDelta, 32768 * 250).marshal,
          throwsArgumentError);
      expect(withDelta(TccSymbol.largeDelta, -32768 * 250).marshal(),
          isNotEmpty);
    });

    test('truncated delta list is a format error', () {
      // Keep 24 of example4's 32 bytes and fix the length field: the chunk
      // still announces 7 small deltas but only 2 bytes remain.
      final cut = [...example4.sublist(0, 24)];
      cut[0] = 0x8f; // clear the padding bit
      cut[3] = 0x5;
      expect(() => parseRtcp(_b(cut)), throwsA(isA<RtcpFormatException>()));
    });
  });

  group('compound packets', () {
    test('parse and marshal an SR + SDES + REMB compound', () {
      final compound = marshalRtcp([
        SenderReport(ssrc: 5, ntpTime: 1, rtpTime: 2),
        SourceDescription.cname(5, 'cname'),
        ReceiverEstimatedMaximumBitrate(
            senderSsrc: 5, bitrate: 1000000, ssrcs: [9]),
      ]);
      final packets = parseRtcp(compound);
      expect(packets.map((p) => p.runtimeType),
          [SenderReport, SourceDescription, ReceiverEstimatedMaximumBitrate]);
      expect(marshalRtcp(packets), compound);
    });

    test('unknown types and formats are preserved as raw packets', () {
      final app = [0x80, 0xcc, 0x0, 0x2, 0, 0, 0, 1, 0x41, 0x42, 0x43, 0x44];
      final xr = [0x80, 0xcf, 0x0, 0x1, 0, 0, 0, 1];
      final afb = [0x8f, 0xce, 0x0, 0x3, 0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4];
      final packets = parseRtcp(_b([...app, ...xr, ...afb]));
      expect(packets.every((p) => p is RawRtcpPacket), isTrue);
      expect(packets.map((p) => p.marshal()), [app, xr, afb]);
    });

    test('padding is stripped when parsing generic packets', () {
      // BYE with one source, padded with 4 bytes (P bit, count 4).
      final padded = [0xa1, 0xcb, 0x0, 0x2, 0, 0, 0, 7, 0, 0, 0, 4];
      final bye = _single<Goodbye>(padded);
      expect(bye.sources, [7]);
      expect(bye.reason, isNull);
    });

    test('malformed input only ever raises RtcpFormatException', () {
      void expectFormatError(List<int> bytes) => expect(
          () => parseRtcp(_b(bytes)), throwsA(isA<RtcpFormatException>()),
          reason: '$bytes');
      expectFormatError([]);
      expectFormatError([0x80, 0xc8]); // short header
      expectFormatError([0x40, 0xc8, 0, 0]); // version 1
      // An otherwise valid SR with version 3.
      expectFormatError([0xc1, ..._srBytes.sublist(1)]);
      expectFormatError([0x80, 0xc8, 0, 9, 0, 0, 0, 0]); // length > buffer
      expectFormatError([0xa1, 0xcb, 0x0, 0x1, 0, 0, 0, 0]); // padding 0
      expectFormatError([0xa1, 0xcb, 0x0, 0x1, 0, 0, 0, 9]); // padding > len
    });

    test('fuzz: random and mutated input never throws anything else', () {
      final rnd = Random(42);
      final seeds = [
        _srBytes,
        _srThenSdes,
        _rembBytes,
        marshalRtcp([
          SourceDescription.cname(1, 'x'),
          Goodbye(sources: [1], reason: 'bye'),
          TransportLayerNack(
              senderSsrc: 1,
              mediaSsrc: 2,
              pairs: NackPair.fromSequenceNumbers([1, 5, 9])),
          FullIntraRequest(
              senderSsrc: 1, mediaSsrc: 0, entries: [FirEntry(2, 3)]),
        ]),
      ];
      for (var i = 0; i < 5000; i++) {
        final List<int> input;
        if (i.isEven) {
          input = List.generate(rnd.nextInt(64), (_) => rnd.nextInt(256));
        } else {
          input = [...seeds[rnd.nextInt(seeds.length)]];
          for (var k = 0; k < 1 + rnd.nextInt(4); k++) {
            if (input.isEmpty) break;
            input[rnd.nextInt(input.length)] = rnd.nextInt(256);
          }
        }
        try {
          parseRtcp(_b(input));
        } on RtcpFormatException {
          // expected for malformed input
        } catch (e) {
          fail('input $input threw ${e.runtimeType}: $e');
        }
      }
    });
  });
}
