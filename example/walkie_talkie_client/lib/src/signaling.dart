// WebSocket signaling client — mirrors the JSON protocol in
// `example/ion_style_sfu/lib/src/sfu_server.dart`.

import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/status.dart' as ws_status;

typedef SignalingMessageHandler = void Function(Map<String, dynamic> msg);

class SignalingChannel {
  final Uri wsUri;
  WebSocketChannel? _ch;
  StreamSubscription? _sub;
  SignalingMessageHandler? onMessage;
  void Function(Object error)? onError;
  void Function()? onClosed;

  SignalingChannel(this.wsUri);

  bool get isOpen => _ch != null;

  Future<void> connect() async {
    final ch = WebSocketChannel.connect(wsUri);
    await ch.ready;
    _ch = ch;
    _sub = ch.stream.listen(
      (frame) {
        if (frame is String) {
          try {
            final v = jsonDecode(frame);
            if (v is Map<String, dynamic>) onMessage?.call(v);
          } catch (e) {
            onError?.call(e);
          }
        }
      },
      onError: (e) => onError?.call(e),
      onDone: () {
        _ch = null;
        onClosed?.call();
      },
      cancelOnError: false,
    );
  }

  void send(Map<String, dynamic> msg) {
    final ch = _ch;
    if (ch == null) return;
    ch.sink.add(jsonEncode(msg));
  }

  Future<void> close() async {
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
    final ch = _ch;
    _ch = null;
    if (ch != null) {
      try {
        await ch.sink.close(ws_status.normalClosure);
      } catch (_) {}
    }
  }
}
