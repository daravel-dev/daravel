import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'loop_line.dart';
import 'serve_clock.dart';

/// The line of those who are refused and have not been told yet, so that
/// telling them leaves the event loop its time for the others.
///
/// A refusal costs little, but some clients ask again as soon as they have it:
/// a load test, a pool of connections, whoever tries again at once. When there
/// are more of them than the worker can serve in time, each one that is told is
/// back a turn of the event loop later, to be refused again, and before long
/// the loop does nothing else. To tell them faster helps nobody: as many are
/// here as before.
///
/// So this has a share of the loop's time, which follows how many are here. It
/// is all of it at first, and again whenever more are here than can have come
/// back, as in a storm of clients that each want one thing: to be told is all
/// that is left for them, and the sooner the better. While they may all be the
/// same ones, however many are told, the share gets smaller. Who there is no
/// time for waits, and costs nothing meanwhile.
@internal
final class RefusalLine {
  /// [present] tells how many requests are here that are not refused: in line,
  /// or at work. And [served] how many have been answered, ever. A turn runs in
  /// the zone that [zone] gives, and [clock] tells the microseconds of a clock
  /// that only goes on.
  RefusalLine({
    required this._present,
    required this._served,
    required this._zone,
    this._clock = ServeClock.read,
  });

  final int Function() _present;
  final int Function() _served;
  final Zone Function() _zone;
  final int Function() _clock;

  /// The smallest share. With less, those who have to wait for most of
  /// [_longestUs] were told no sooner, and the others would hardly notice.
  static const double least = 1 / 6;

  /// How often it is looked how many are here.
  static const int _lookUs = 100000;

  /// For whoever has waited for so long the share does not count any more, only
  /// how much fits into a turn: a client does not wait for ever, and what it
  /// would do next, to connect again, costs more.
  static const int _longestUs = 1500000;

  /// How long a turn lasts at most, and how much time can be saved up for one.
  /// It has to be as long as a turn of those that are let in ([LoopLine.size]):
  /// with a shorter one, fewer could be told than have come meanwhile.
  TurnSize size = .small;

  /// What a refusal costs at least.
  static const int _leastUs = 25;

  final ListQueue<_Refused> _line = ListQueue<_Refused>();
  bool _isPlanned = false;
  bool _isStopping = false;

  /// The time there is for it now, as it was at [_sinceUs].
  double _allowedUs = 0;
  int _sinceUs = 0;

  double _share = 1;

  /// How many have been told.
  int _told = 0;

  /// How many were here at the last look, when that was, and how many have been
  /// refused since.
  int _here = 0;
  int _lookedUs = 0;
  int _came = 0;

  /// How many had left by then, ever, and how many of them since the look
  /// before that.
  int _gone = 0;
  int _left = 0;

  /// How many were here when there were fewest, and how many had left in the
  /// two looks before that, who may have come back since.
  int _fewest = 0;
  int _mayBeBack = 0;

  /// How many wait to be told.
  int get length => _line.length;

  /// The share of the loop's time that this has now.
  @visibleForTesting
  double get share => _share;

  /// Somebody is refused: [tell] says so, now or once there is time for it.
  void add(void Function() tell) {
    if (_isStopping) {
      tell();
      return;
    }
    final now = _clock();
    _came++;
    _look(now);
    if (_line.isEmpty && _hasTime(now)) {
      _tell(tell, now);
    } else {
      _line.add(_Refused(tell, now));
      _plan();
    }
  }

  /// The server stops: nobody comes back any more. So whoever comes is told at
  /// once, and those that wait as fast as they can be without the others
  /// noticing, for the length of a turn in each.
  void stop() => _isStopping = true;

  /// All that wait are told now: the server closes their connections.
  void tellAll() {
    final zone = _zone();
    while (_line.isNotEmpty) {
      zone.runGuarded(_line.removeFirst().tell);
    }
  }

  /// What the number of those who are here says about the share.
  ///
  /// Nobody but who has left can come back, and may take a moment for it. So
  /// while no more are here than when there were fewest, with those who had
  /// left shortly before that, all of them may be the same ones: each that is
  /// told makes room for itself only. Where there are more, others have come,
  /// and will make this line ever longer unless they are told as fast as can
  /// be. Where the number falls, there is enough time for them.
  void _look(int nowUs) {
    final passedUs = nowUs - _lookedUs;
    if (passedUs < _lookUs) {
      return;
    }
    final here = _present() + _line.length;
    final gone = _served() + _told;
    var left = gone - _gone;
    var mayBeBack = _left + left;
    final wasQuiet = passedUs > 4 * _lookUs; // Nobody was refused for a while.
    if (wasQuiet) {
      left = mayBeBack = 0;
    }
    final isMore = wasQuiet || here > _fewest + _mayBeBack;
    if (isMore) {
      _share = 1;
    } else if (_line.isEmpty || here - _here >= -_came / 20) {
      _share = math.max(least, _share * .8);
    }
    if (isMore || here <= _fewest) {
      _fewest = here;
      _mayBeBack = mayBeBack;
    }
    _here = here;
    _came = 0;
    _lookedUs = nowUs;
    _gone = gone;
    _left = left;
  }

  bool _hasTime(int nowUs) {
    _allowedUs = math.min(
      size.us.toDouble(),
      _allowedUs + (nowUs - _sinceUs) * _share,
    );
    _sinceUs = nowUs;
    return _allowedUs > 0;
  }

  /// Tells one, and gives the time after it.
  ///
  /// That is only a part of what a refusal costs: its request was read, often
  /// on a connection of its own, and the system works for all of it. So the
  /// time it takes counts three times. And for [_leastUs] at least, as next to
  /// nothing is seen here of an engine that does all of that itself. But for no
  /// longer than a turn, as then something else held up the worker.
  int _tell(void Function() tell, int nowUs) {
    _told++;
    tell();
    final toldUs = _clock();
    _allowedUs = math.max(
      -size.us.toDouble(),
      _allowedUs - math.max(_leastUs, 3 * (toldUs - nowUs)),
    );
    return toldUs;
  }

  void _plan() {
    if (!_isPlanned) {
      _isPlanned = true;
      _zone().run(() => Timer(const Duration(milliseconds: 1), _take));
    }
  }

  void _take() {
    _isPlanned = false;
    var now = _clock();
    _look(now);
    final endUs = now + size.us;
    try {
      while (_line.isNotEmpty &&
          now < endUs &&
          (_isStopping ||
              now - _line.first.sinceUs >= _longestUs ||
              _hasTime(now))) {
        now = _tell(_line.removeFirst().tell, now);
      }
    } finally {
      if (_line.isNotEmpty) {
        _plan();
      }
    }
  }
}

/// One who is refused since [sinceUs]. Not a record: a queue checks the type of
/// what is added, and with a record that goes to the runtime each time.
final class _Refused {
  _Refused(this.tell, this.sinceUs);

  final void Function() tell;
  final int sinceUs;
}
