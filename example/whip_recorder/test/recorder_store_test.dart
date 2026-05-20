import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc_whip_recorder_example/whip_recorder.dart';
import 'package:test/test.dart';

void main() {
  group('sanitizeCameraName', () {
    test('keeps safe chars', () {
      expect(sanitizeCameraName('lobby-cam.01'), 'lobby-cam.01');
    });
    test('replaces unsafe chars with underscore', () {
      expect(sanitizeCameraName('lobby cam/east'), 'lobby_cam_east');
    });
    test('clips to 64 chars', () {
      final long = 'x' * 200;
      expect(sanitizeCameraName(long).length, 64);
    });
    test('falls back to "camera" for empty', () {
      expect(sanitizeCameraName(''), 'camera');
      expect(sanitizeCameraName('   '), 'camera');
    });
  });

  group('recordingFilename', () {
    test('formats with UTC timestamp', () {
      final f = recordingFilename('cam', DateTime.utc(2026, 1, 2, 3, 4, 5));
      expect(f, 'cam_20260102T030405Z.ivf');
    });
  });

  group('isSafeRecordingName', () {
    test('accepts valid', () {
      expect(isSafeRecordingName('cam_20260102T030405Z.ivf'), isTrue);
    });
    test('rejects path traversal', () {
      expect(isSafeRecordingName('../etc/passwd'), isFalse);
      expect(isSafeRecordingName('foo/bar.ivf'), isFalse);
      expect(isSafeRecordingName(r'foo\bar.ivf'), isFalse);
      expect(isSafeRecordingName('..ivf'), isFalse);
    });
    test('rejects empty and non-ivf', () {
      expect(isSafeRecordingName(''), isFalse);
      expect(isSafeRecordingName('foo.mp4'), isFalse);
    });
  });

  group('listRecordings', () {
    late Directory tmp;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('whip_rec_');
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('parses convention filenames and sorts newest first', () {
      File('${tmp.path}/cam_20990102T030405Z.ivf').writeAsBytesSync([1, 2]);
      File('${tmp.path}/cam_20990103T030405Z.ivf').writeAsBytesSync([1, 2, 3]);
      File('${tmp.path}/not_video.txt').writeAsBytesSync([0]);

      final r = listRecordings(tmp);
      expect(r.length, 2);
      expect(r[0].file, 'cam_20990103T030405Z.ivf');
      expect(r[0].cameraName, 'cam');
      expect(r[0].sizeBytes, 3);
      expect(r[1].file, 'cam_20990102T030405Z.ivf');
    });

    test('falls back to mtime + cameraName=? for non-convention names', () {
      File('${tmp.path}/garbage.ivf').writeAsBytesSync([0]);
      final r = listRecordings(tmp);
      expect(r.length, 1);
      expect(r.first.cameraName, '?');
    });

    test('returns empty for missing dir', () {
      final missing = Directory('${tmp.path}/nope');
      expect(listRecordings(missing), isEmpty);
    });
  });

  group('Vp8KeyframeHeader', () {
    test('parses width/height from keyframe', () {
      final f = Uint8List.fromList([
        0x00, 0x00, 0x00, // tag (key_frame = 0 means keyframe)
        0x9d, 0x01, 0x2a, // start code
        0x40, 0x01, // width=320
        0xf0, 0x00, // height=240
      ]);
      final kf = Vp8KeyframeHeader.tryParse(f);
      expect(kf, isNotNull);
      expect(kf!.width, 320);
      expect(kf.height, 240);
    });

    test('rejects non-keyframe', () {
      final f = Uint8List.fromList([
        0x01, 0x00, 0x00, // tag with key_frame_inverse bit set
        0x9d, 0x01, 0x2a, 0x40, 0x01, 0xf0, 0x00,
      ]);
      expect(Vp8KeyframeHeader.tryParse(f), isNull);
    });

    test('rejects missing start code', () {
      final f = Uint8List.fromList([
        0x00,
        0x00,
        0x00,
        0xab,
        0xcd,
        0xef,
        0x40,
        0x01,
        0xf0,
        0x00,
      ]);
      expect(Vp8KeyframeHeader.tryParse(f), isNull);
    });
  });

  group('Vp8Reassembler', () {
    test('emits frame on marker bit', () {
      final r = Vp8Reassembler();
      // Build a minimal RTP packet: V=2, no extensions, no CSRC.
      Uint8List rtp(
              {required int seq, required int ts, required bool marker}) =>
          Uint8List.fromList([
            0x80,
            marker ? 0x80 : 0x00,
            (seq >> 8) & 0xFF, seq & 0xFF, //
            (ts >> 24) & 0xFF, (ts >> 16) & 0xFF, //
            (ts >> 8) & 0xFF, ts & 0xFF, //
            0, 0, 0, 1, // ssrc
            0x00, // VP8 descriptor: X=0, S=1 first packet of frame
            0xab, 0xcd,
          ]);
      expect(r.feed(rtp(seq: 1, ts: 100, marker: false)), isNull);
      final frame = r.feed(rtp(seq: 2, ts: 100, marker: true));
      expect(frame, isNotNull);
      expect(frame, [0xab, 0xcd, 0xab, 0xcd]);
    });

    test('resets on timestamp change', () {
      final r = Vp8Reassembler();
      Uint8List rtp(int ts, bool marker, int payload) => Uint8List.fromList([
            0x80, marker ? 0x80 : 0x00, 0, 0, //
            (ts >> 24) & 0xFF, (ts >> 16) & 0xFF, //
            (ts >> 8) & 0xFF, ts & 0xFF, //
            0, 0, 0, 1, //
            0x00,
            payload,
          ]);
      expect(r.feed(rtp(100, false, 1)), isNull);
      expect(r.feed(rtp(200, false, 2)), isNull); // reset, no marker
      final f = r.feed(rtp(200, true, 3));
      expect(f, [2, 3]);
    });
  });
}
