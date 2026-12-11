import 'dart:async';
import 'dart:collection';
import 'dart:io';

/// Sends datagrams in order without losing the ones the socket can't take
/// yet.
///
/// [RawDatagramSocket.send] returns 0 when the socket can't accept a
/// datagram right now, and the datagram is not sent; on Windows that
/// happens for most back-to-back sends. Such datagrams wait here and go
/// out when the socket reports [RawSocketEvent.write]: route that event
/// to [flush]. Media goes stale, so at most [maxQueued] wait; the oldest
/// are dropped beyond that.
final class UdpSendQueue {
  UdpSendQueue(this.socket, {this.maxQueued = 64});

  final RawDatagramSocket socket;
  final int maxQueued;
  final Queue<(List<int>, InternetAddress, int)> _queue = Queue();

  /// Windows doesn't always report [RawSocketEvent.write] for a socket
  /// that is writable again, so a short timer retries as well; without
  /// it the last datagrams of a burst (a DTLS flight) could wait forever.
  Timer? _retry;

  void _waitForSocket() {
    socket.writeEventsEnabled = true;
    _retry ??= Timer(const Duration(milliseconds: 2), () {
      _retry = null;
      flush();
    });
  }

  /// Datagrams waiting for the socket.
  int get queued => _queue.length;

  /// Datagrams dropped because the queue was full or the send failed.
  int dropped = 0;

  void send(List<int> data, InternetAddress address, int port) {
    _queue.add((data, address, port));
    if (_queue.length > maxQueued) {
      _queue.removeFirst();
      dropped++;
    }
    if (_queue.length == 1) flush();
  }

  void flush() {
    while (_queue.isNotEmpty) {
      final (data, address, port) = _queue.first;
      final int written;
      try {
        written = socket.send(data, address, port);
      } on Object {
        _queue.removeFirst();
        dropped++;
        continue;
      }
      if (written == 0) {
        _waitForSocket();
        return;
      }
      _queue.removeFirst();
    }
  }
}
