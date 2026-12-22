import 'dart:async';
import 'dart:collection';

import 'package:daravel/daravel.dart' show HttpException;

/// Thrown when a media's conversions cannot wait for their turn: as many
/// turns are already waiting as `MEDIA_CONVERSION_MAX_QUEUE` allows.
/// Nothing was converted. An upload is refused before it is stored, so
/// nothing of it is left; the conversions of a stored media (a job,
/// `media:regenerate`) are refused before its original is read. Answered
/// as `503 Service Unavailable` with a `Retry-After` of 1 to 3 seconds, so
/// that refused clients do not return in the same second, as hashing's full
/// queue is (`HashingSaturatedException`); [reason] is logged, not sent.
/// Spatie's media library has no such limit: PHP's own worker count
/// bounds its conversions.
final class ConversionQueueFullException extends HttpException {
  /// The conversions were refused for [reason].
  const ConversionQueueFullException(this.reason)
    : super(503, 'Service Unavailable');

  static const List<Map<String, String>> _retryAfter = <Map<String, String>>[
    <String, String>{'Retry-After': '1'},
    <String, String>{'Retry-After': '2'},
    <String, String>{'Retry-After': '3'},
  ];

  /// By identity: spread between exceptions, the same for one of them.
  @override
  Map<String, String> get headers => _retryAfter[identityHashCode(this) % 3];

  /// Why the conversions were refused.
  final String reason;

  @override
  String toString() => 'ConversionQueueFullException: $reason';
}

/// The turns of the image conversions of one isolate: at most a given
/// number run at once, and the others wait in one of two lanes.
///
/// A turn of the urgent lane (conversions someone is waiting for, as the
/// `nonQueued()` conversions of an upload, and its queued ones the sync
/// queue runs while it waits) goes ahead of every turn of the background
/// lane (`PerformConversionsJob` on other queues, `media:regenerate`). So
/// that a steady stream of urgent turns cannot hold background work back
/// for ever, at most [urgentTurnsAhead] urgent turns in a row go ahead of
/// waiting background turns: the next free slot goes to the background turn
/// that has waited longest.
final class ConversionGate {
  /// How many urgent turns may go ahead of a waiting background turn.
  static const int urgentTurnsAhead = 4;

  int _active = 0;
  final ListQueue<_Turn> _urgent = ListQueue();
  final ListQueue<_Turn> _background = ListQueue();

  /// Urgent turns given in a row while background turns waited.
  int _ahead = 0;

  int _urgentTurns = 0;
  int _backgroundTurns = 0;

  /// Turns running now.
  int get active => _active;

  /// Turns waiting now, in both lanes.
  int get waiting => _urgent.length + _background.length;

  /// Urgent turns given so far.
  int get urgentTurns => _urgentTurns;

  /// Background turns given so far.
  int get backgroundTurns => _backgroundTurns;

  /// Runs [body] once a turn is free: in the urgent lane when [urgent],
  /// with at most [maxConcurrent] turns running.
  ///
  /// When [maxQueue] turns already wait, in either lane, the call fails at
  /// once with a [ConversionQueueFullException] (see [checkRoom]); every
  /// waiting turn counts, those of calls without a [maxQueue] too. A turn
  /// waits as long as the turns ahead of it take: [maxQueue] is what bounds
  /// the wait, and a time limit is the work's own (`convertImages`), so a
  /// turn behind work that runs to its limit waits up to [maxQueue] /
  /// [maxConcurrent] times that limit.
  Future<T> run<T>(
    Future<T> Function() body, {
    required bool urgent,
    required int maxConcurrent,
    int? maxQueue,
  }) async {
    await _acquire(urgent, maxConcurrent, maxQueue);
    try {
      return await body();
    } finally {
      _active--;
      _serve();
    }
  }

  /// Throws the [ConversionQueueFullException] [run] would throw now for
  /// a turn with [maxConcurrent] and [maxQueue]: a turn would have to wait,
  /// and [maxQueue] turns wait already. A check made before work that
  /// costs something (reading the original); [run] checks again.
  void checkRoom({required int maxConcurrent, int? maxQueue}) {
    if (maxQueue != null &&
        !(waiting == 0 && _active < maxConcurrent) &&
        waiting >= maxQueue) {
      throw ConversionQueueFullException(
        '$waiting conversion turns wait, as many as '
        'MEDIA_CONVERSION_MAX_QUEUE ($maxQueue) allows; these conversions '
        'were not made.',
      );
    }
  }

  Future<void> _acquire(bool urgent, int limit, int? maxQueue) {
    if (waiting == 0 && _active < limit) {
      _grant(urgent);
      return Future<void>.value();
    }
    checkRoom(maxConcurrent: limit, maxQueue: maxQueue);
    final lane = urgent ? _urgent : _background;
    final turn = _Turn(limit);
    lane.add(turn);
    _serve();
    return turn.completer.future;
  }

  void _grant(bool urgent) {
    _active++;
    if (urgent) {
      _urgentTurns++;
      if (_background.isNotEmpty) {
        _ahead++;
      }
    } else {
      _backgroundTurns++;
      _ahead = 0;
    }
  }

  /// Gives free slots to waiting turns: urgent ones first, unless a
  /// background turn has waited behind [urgentTurnsAhead] of them.
  void _serve() {
    while (true) {
      final background =
          _background.isNotEmpty &&
          (_urgent.isEmpty || _ahead >= urgentTurnsAhead);
      final lane = background ? _background : _urgent;
      if (lane.isEmpty || _active >= lane.first.limit) {
        return;
      }
      final turn = lane.removeFirst();
      _grant(!background);
      turn.completer.complete();
    }
  }
}

/// A turn waiting in a lane, for fewer than [limit] turns to run.
final class _Turn {
  _Turn(this.limit);

  final int limit;
  final Completer<void> completer = Completer<void>();
}

/// The conversions of this isolate.
final ConversionGate conversionGate = ConversionGate();
