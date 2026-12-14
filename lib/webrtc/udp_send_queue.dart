// Sends datagrams on a RawDatagramSocket, retrying the ones it refuses.
//
// RawDatagramSocket.send returns 0 and sends nothing when the socket can't
// take the datagram right now: Windows refuses most back-to-back sends, and
// Linux does when the send buffer is full under load. Ignoring the result
// loses the tail of every burst - a DTLS flight, a frame's RTP packets.

import 'dart:async';
import 'dart:io';

class UdpSendQueue {
  final RawDatagramSocket socket;

  /// Datagrams waiting at most; past it a datagram is dropped, as a full
  /// socket buffer would drop it.
  final int maxQueued;
  final _queue = <(List<int>, InternetAddress, int)>[];
  Timer? _timer;
  bool _closed = false;

  /// Datagrams dropped because the queue was full.
  int dropped = 0;

  /// Sends that threw (an unreachable network, say); the datagram is lost.
  int failed = 0;

  UdpSendQueue(this.socket, {this.maxQueued = 4096});

  int get queued => _queue.length;
  bool get isClosed => _closed;

  /// Send [data] to [address]:[port], now or as soon as the socket takes it.
  /// Order is kept.
  void send(List<int> data, InternetAddress address, int port) {
    if (_closed) return;
    if (_queue.isEmpty) {
      try {
        if (socket.send(data, address, port) > 0) return;
      } catch (_) {
        failed++;
        return;
      }
    }
    if (_queue.length >= maxQueued) {
      dropped++;
      return;
    }
    _queue.add((data, address, port));
    _timer ??= Timer(const Duration(milliseconds: 1), _flush);
  }

  void _flush() {
    _timer = null;
    while (_queue.isNotEmpty && !_closed) {
      final (d, a, p) = _queue.first;
      try {
        if (socket.send(d, a, p) == 0) {
          _timer = Timer(const Duration(milliseconds: 1), _flush);
          return;
        }
      } catch (_) {
        failed++;
      }
      _queue.removeAt(0);
    }
  }

  /// Drop what waits; nothing more is sent. The socket is left open.
  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    _queue.clear();
  }
}
