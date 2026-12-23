import 'dart:async';
import 'dart:collection';

/// A number of [places] and the line of those who wait for one: first come,
/// first served.
final class WaitingLine {
  /// A line for [places] places, all of them free.
  WaitingLine(this.places);

  /// How many can have a place at a time.
  final int places;

  int _taken = 0;
  Object? _closed;
  final LinkedList<_Waiter> _waiting = LinkedList<_Waiter>();

  /// How many places are taken.
  int get taken => _taken;

  /// How many wait for a place.
  int get waiting => _waiting.length;

  /// Waits for a place, for [limit] at most ([Duration.zero]: without limit),
  /// and gives whether there is one. Who has got one gives it back with
  /// [leave], once.
  Future<bool> enter(Duration limit) {
    if (_closed case final reason?) {
      return Future.error(reason, StackTrace.current);
    }
    // While someone waits all places are taken: nobody gets in before them.
    if (_taken < places) {
      _taken++;
      return Future.value(true);
    }
    final waiter = _Waiter();
    _waiting.add(waiter);
    if (limit != Duration.zero) {
      waiter.timer = Timer(limit, () {
        waiter.unlink();
        waiter.entered.complete(false);
      });
    }
    return waiter.entered.future;
  }

  /// Gives a place back: to the first who waits, or to who comes next.
  void leave() {
    if (_next() case final next?) {
      next.entered.complete(true); // The place stays taken, by them.
    } else {
      _taken--;
    }
  }

  /// Ends the line: all who wait, and who comes from now on, get [reason] as
  /// an error. The places that are taken are still given back.
  void close(Object reason) {
    _closed = reason;
    for (var next = _next(); next != null; next = _next()) {
      next.entered.completeError(reason, StackTrace.current);
    }
  }

  _Waiter? _next() {
    if (_waiting.isEmpty) {
      return null;
    }
    final next = _waiting.first..unlink();
    next.timer?.cancel();
    return next;
  }
}

final class _Waiter extends LinkedListEntry<_Waiter> {
  final Completer<bool> entered = Completer<bool>();
  Timer? timer;
}
