import 'dart:async';
import 'dart:collection';
import 'dart:io';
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
/// is all of it at first, and where those that are refused do not come back,
/// as in a storm of clients that each want one thing, nobody waits: to be told
/// is all that is left for them, and the sooner the better. While their number
/// stays the same, however many are told, the share gets smaller. Who there is
/// no time for waits, and costs nothing meanwhile.
@internal
final class RefusalLine {
  /// [present] tells how many requests are here that are not refused: in line,
  /// or at work. A turn runs in the zone that [zone] gives, and [clock] tells
  /// the microseconds of a clock that only goes on.
  RefusalLine({
    required this._present,
    required this._zone,
    this._clock = ServeClock.read,
    this.zzLeft,
    this.zzInfo,
  });

  final int Function()? zzLeft;
  final String Function()? zzInfo;
  static String? _env(String name) => Platform.environment[name];
  static final bool zzTrace = _env('ZZ_TRACE') == '1';
  static final bool _zzRise = _env('ZZ_RULE') == 'rise';
  static final double _zzCost = double.parse(_env('ZZ_COST') ?? '2');
  static final double _zzNew = double.parse(_env('ZZ_NEW') ?? '0');
  static final int _zzLooks = int.parse(_env('ZZ_Z') ?? '3');
  static final double _zzDecay = double.parse(_env('ZZ_DECAY') ?? '.9');
  static final double _zzUp = double.parse(_env('ZZ_UP') ?? '2');
  static final double _zzFloor = double.parse(_env('ZZ_FLOOR') ?? '0');
  static final double _zzGrow = double.parse(_env('ZZ_GROW') ?? '0');
  static final double _zzStart = double.parse(_env('ZZ_START') ?? '1');
  static final double _zzLeast = double.parse(_env('ZZ_LEAST') ?? '$least');
  int _zzTold = 0;
  int _zzToldUs = 0;
  int _zzToldBefore = 0;
  int _zzToldUsBefore = 0;
  int _zzLeftBefore = 0;
  final ListQueue<int> _zzRing = ListQueue<int>();
  int _zzLow = 0;
  int _zzBound = 0;

  final int Function() _present;
  final Zone Function() _zone;
  final int Function() _clock;

  /// The smallest share. With less, those who have to wait for most of
  /// [_longestUs] were told no sooner, and the others would hardly notice.
  static const double least = 1 / 6;

  /// How often it is looked how many are here.
  static const int _lookUs = 100000;

  /// Who has waited for so long is told in the next turn, whatever the share
  /// is: a client does not wait for ever, and what it would do next, to connect
  /// again, costs more.
  static const int _longestUs = 1500000;

  /// How long a turn lasts at most, and how much time can be saved up for one.
  static const int _turnUs = LoopLine.turnUs;

  final ListQueue<_Refused> _line = ListQueue<_Refused>();
  bool _isPlanned = false;
  bool _isStopping = false;

  /// The time there is for it now, as it was at [_sinceUs].
  double _allowedUs = 0;
  int _sinceUs = 0;

  double _share = 1;

  /// How many were here at the last look, when that was, and how many have been
  /// refused since.
  int _here = 0;
  int _lookedUs = 0;
  int _came = 0;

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
  /// noticing, 5 ms in each turn.
  void stop() => _isStopping = true;

  /// All that wait are told now: the server closes their connections.
  void tellAll() {
    while (_line.isNotEmpty) {
      _line.removeFirst().tell();
    }
  }

  /// What the number of those who are here says about the share.
  ///
  /// Where it grows by a good part of those that were refused, these are
  /// others, who did not come back: they are to be told faster. Where it
  /// falls, there is enough time for them. Else each of them makes room for
  /// itself only.
  void _look(int nowUs) {
    final passedUs = nowUs - _lookedUs;
    if (passedUs < _lookUs) {
      return;
    }
    final here = _present() + _line.length;
    final grown = here - _here;
    final left = (zzLeft?.call() ?? 0) + _zzTold;
    _zzRing.add(left - _zzLeftBefore);
    if (_zzRing.length > _zzLooks) {
      _zzRing.removeFirst();
    }
    int bound() => _zzRing.fold(0, (sum, one) => sum + one);
    if (passedUs > 4 * _lookUs) {
      _share = _zzStart; // Nobody was refused for a while.
      _zzRing.clear();
      _zzLow = here;
      _zzBound = 0;
    } else if (_zzRise) {
      if (here <= _zzLow) {
        _zzLow = here;
        _zzBound = bound();
      }
      if (here - _zzLow > _zzBound) {
        _share = math.min(1, _share * _zzUp);
        _zzLow = here;
        _zzBound = bound();
      } else if (_line.isEmpty ||
          grown >= -_came / 20 && (_zzGrow == 0 || grown <= _came * _zzGrow)) {
        _share = math.max(_zzLeast, _share * _zzDecay);
      }
    } else if (grown > _came / 4) {
      _share = math.min(1, _share * _zzUp);
    } else if (_line.isEmpty || grown >= -_came / 20) {
      _share = math.max(_zzLeast, _share * _zzDecay);
    }
    if (zzTrace) {
      final told = _zzTold - _zzToldBefore;
      stderr.writeln(
        'ZZ ${nowUs ~/ 1000} +${passedUs ~/ 1000} share ${_share.toStringAsFixed(2)} here $here low $_zzLow bound $_zzBound came $_came left ${left - _zzLeftBefore} told $told ${told == 0 ? 0 : ((_zzToldUs - _zzToldUsBefore) / told).toStringAsFixed(1)} us wait ${_line.length} ${zzInfo?.call() ?? ''}',
      );
    }
    _zzLeftBefore = left;
    _zzToldBefore = _zzTold;
    _zzToldUsBefore = _zzToldUs;
    _here = here;
    _came = 0;
    _lookedUs = nowUs;
  }

  bool _hasTime(int nowUs) {
    _allowedUs = math.min(
      _turnUs.toDouble(),
      _allowedUs + (nowUs - _sinceUs) * _share,
    );
    _sinceUs = nowUs;
    return _allowedUs > 0;
  }

  /// Tells one, and gives the time after it.
  ///
  /// It counts twice: to read the request, and what the system does for both,
  /// takes about as long again. But for no longer than a turn, as then
  /// something else held up the worker.
  int _tell(void Function() tell, int nowUs) {
    tell();
    final toldUs = _clock();
    _zzTold++;
    _zzToldUs += toldUs - nowUs;
    _allowedUs = math.max(
      -_turnUs.toDouble(),
      _allowedUs - math.max(_zzFloor, _zzCost * (toldUs - nowUs)) - _zzNew,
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
    final endUs = now + _turnUs;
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
