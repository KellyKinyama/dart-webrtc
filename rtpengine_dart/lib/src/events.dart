import 'dart:async';
import 'dart:convert';
import 'dart:math';

/// What the engine reports on `GET /events` (server-sent events). The set
/// is closed: new kinds come with a new endpoint or field, so older
/// clients never meet an event they don't know.
enum MediaEventKind {
  /// A leg that was sending stopped for the idle timeout.
  legTimeout('leg.timeout'),

  /// A call was deleted (by request, or after the final timeout).
  callDeleted('call.deleted'),

  /// Media for a leg came from a new source address; `rejected` tells
  /// whether the engine switched to it.
  legPeerRelearn('leg.peer_relearn');

  const MediaEventKind(this.wireName);
  final String wireName;
}

final class MediaEvent {
  MediaEvent({
    required this.id,
    required this.kind,
    required this.callId,
    required this.timestamp,
    this.tag,
    this.fields = const {},
  });

  /// A ULID: unique and sorting in the order events happened.
  final String id;
  final MediaEventKind kind;
  final String callId;
  final DateTime timestamp;
  final String? tag;

  /// Kind-specific fields (`peerAddress`, `silenceMs`, `rejected`, ...).
  final Map<String, Object?> fields;

  Map<String, Object?> toJson() => {
        'callId': callId,
        'timestamp': timestamp.toUtc().toIso8601String(),
        if (tag != null) 'tag': tag,
        ...fields,
      };

  /// The event as one SSE frame.
  String toSse() =>
      'id: $id\nevent: ${kind.wireName}\ndata: ${jsonEncode(toJson())}\n\n';
}

/// Recent events, for live listeners and for clients that reconnect with
/// `Last-Event-ID`.
final class MediaEventLog {
  MediaEventLog({this.capacity = 1000, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final int capacity;
  final DateTime Function() _clock;
  final _ids = UlidGenerator();
  final _recent = <MediaEvent>[];
  final _live = StreamController<MediaEvent>.broadcast();

  Stream<MediaEvent> get stream => _live.stream;

  MediaEvent add(
    MediaEventKind kind,
    String callId, {
    String? tag,
    Map<String, Object?> fields = const {},
  }) {
    final now = _clock();
    final e = MediaEvent(
      id: _ids.next(now),
      kind: kind,
      callId: callId,
      timestamp: now,
      tag: tag,
      fields: fields,
    );
    _recent.add(e);
    if (_recent.length > capacity) _recent.removeAt(0);
    if (!_live.isClosed) _live.add(e);
    return e;
  }

  /// Events after [lastId] (all kept ones when it is null).
  List<MediaEvent> since(String? lastId) => [
        for (final e in _recent)
          if (lastId == null || e.id.compareTo(lastId) > 0) e,
      ];

  Future<void> close() => _live.close();
}

/// Monotonic ULIDs (https://github.com/ulid/spec): 48 bits of
/// milliseconds and 80 random bits, in Crockford base 32; within one
/// millisecond the random part counts up, so IDs stay in order.
final class UlidGenerator {
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  final _rng = Random.secure();
  int _lastMs = -1;
  final List<int> _random = List.filled(16, 0);

  String next([DateTime? at]) {
    var ms = (at ?? DateTime.now()).millisecondsSinceEpoch;
    if (ms <= _lastMs) {
      ms = _lastMs;
      _increment();
    } else {
      _lastMs = ms;
      for (var i = 0; i < 16; i++) {
        _random[i] = _rng.nextInt(32);
      }
    }
    final out = StringBuffer();
    for (var i = 9; i >= 0; i--) {
      out.write(_alphabet[(ms ~/ pow(32, i)) % 32]);
    }
    for (final d in _random) {
      out.write(_alphabet[d]);
    }
    return out.toString();
  }

  void _increment() {
    for (var i = 15; i >= 0; i--) {
      if (_random[i] < 31) {
        _random[i]++;
        return;
      }
      _random[i] = 0;
    }
    // 80 bits exhausted within one millisecond: borrow the next one.
    _lastMs++;
  }
}
