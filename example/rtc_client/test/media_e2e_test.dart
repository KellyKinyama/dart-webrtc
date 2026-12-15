@Tags(['hardware'])
library;

import 'dart:async';
import 'dart:io';

import 'package:pure_dart_webrtc/webrtc/webrtc.dart';
import 'package:pure_dart_webrtc_rtc_client/rtc_client.dart';
import 'package:test/test.dart';

/// Real webcam + microphone → VP8 / Opus → active (client) connection →
/// passive (server) connection → reassembled, decoded and played back.
/// Needs dart-usermedia's native library, a camera and a microphone; skips
/// itself otherwise.
void main() {
  test('camera VP8 and mic Opus flow end to end', () async {
    InternetAddress? host;
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final a in [for (final i in ifs) ...i.addresses]) {
      try {
        (await RawDatagramSocket.bind(a, 0)).close();
        host = a;
        break;
      } on SocketException {
        continue;
      }
    }
    if (host == null) return markTestSkipped('no IPv4 interface');

    final CameraCapture cam;
    final MicrophoneCapture mic;
    try {
      cam = await CameraCapture.start(preview: false);
      mic = await MicrophoneCapture.start();
    } catch (e) {
      return markTestSkipped('no camera / microphone: $e');
    }
    addTearDown(cam.stop);
    addTearDown(mic.stop);

    RTCPeerConnection newPc() => RTCPeerConnection(RTCConfiguration(
        defaultVideoCodecs: [Vp8Codec()], defaultAudioCodecs: [OpusCodec()]));
    final client = newPc();
    final server = newPc();
    addTearDown(client.close);
    addTearDown(server.close);

    final videoTx = client.addTransceiver(
        trackOrKind: MediaKind.video,
        direction: RTCRtpTransceiverDirection.sendonly);
    final audioTx = client.addTransceiver(
        trackOrKind: MediaKind.audio,
        direction: RTCRtpTransceiverDirection.sendonly);
    await client.bindWithIceAgent(TurnIceAgent(), announceAddresses: [host]);
    await server.bind(host, 0);

    final connected = Completer<void>();
    client.onConnectionStateChange = (s) {
      if (s == RTCPeerConnectionState.connected && !connected.isCompleted) {
        connected.complete();
      }
    };
    final offer = await client.createOffer();
    await client.setLocalDescription(offer);
    await server.setRemoteDescription(offer);
    final answer = await server.createAnswer();
    await server.setLocalDescription(answer);
    await client.setRemoteDescription(answer);
    await connected.future.timeout(const Duration(seconds: 10));

    final video = RtpSendStream(videoTx.sender,
        payloadType: videoTx.codecs.first.payloadType);
    final audio = RtpSendStream(audioTx.sender,
        payloadType: audioTx.codecs.first.payloadType);
    cam.frames.listen(video.sendVp8);
    mic.packets.listen(audio.sendOpus);
    cam.requestKeyframe();

    final rx = server.getTransceivers();
    final videoRx = rx.firstWhere((t) => t.kind == MediaKind.video);
    final audioRx = rx.firstWhere((t) => t.kind == MediaKind.audio);

    final decoder = await Vp8DecodeWorker.start();
    addTearDown(decoder.close);
    final assembler = Vp8FrameAssembler();
    videoRx.receiver.onRtp.listen((p) {
      final f = assembler.add(p);
      if (f != null) decoder.decode(f);
    });
    final playback = OpusPlayback();
    addTearDown(playback.close);
    var audioPackets = 0;
    audioRx.receiver.onRtp.listen((p) {
      audioPackets++;
      playback.add(p);
    });

    var decoded = 0;
    DecodedVideoFrame? last;
    decoder.frames.listen((f) {
      decoded++;
      last = f;
    });

    await Future<void>.delayed(const Duration(seconds: 4));

    // ~30 fps video and 50 packets/s audio over 4 s (allowing for warm-up).
    expect(decoded, greaterThan(30), reason: 'decoded video frames');
    expect(last!.width, cam.width);
    expect(last!.height, cam.height);
    expect(audioPackets, greaterThan(120), reason: 'received Opus packets');
    printOnFailure('video=$decoded frames, audio=$audioPackets packets');
    // ignore: avoid_print
    print('e2e: ${cam.deviceLabel} ${cam.width}x${cam.height}, '
        '$decoded frames decoded, $audioPackets Opus packets in 4 s');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
