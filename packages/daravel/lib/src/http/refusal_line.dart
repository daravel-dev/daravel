import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'loop_line.dart';
import 'serve_clock.dart';

/// Tells those who are refused, and leaves the event loop its time for the
/// others.
@internal
final class RefusalLine {
  RefusalLine({
    required this.withinUs,
    required this._zone,
    this._clock = ServeClock.read,
    required this.share,
  });

  final int withinUs;
  final Zone Function() _zone;
  final int Function() _clock;
  final double share;

  static const int mostUs = LoopLine.turnUs;

  final ListQueue<({void Function() tell, int since})> _line = ListQueue();
  bool _isPlanned = false;
  double _allowedUs = mostUs.toDouble();
  int _sinceUs = 0;

  int get length => _line.length;

  void add(void Function() tell) {
    final now = _clock();
    if (_line.isEmpty && _mayTell(now)) {
      _tell(tell, now);
      return;
    }
    _line.add((tell: tell, since: now));
    _plan();
  }

  void tellAll() {
    while (_line.isNotEmpty) {
      _line.removeFirst().tell();
    }
  }

  bool _mayTell(int nowUs) {
    _allowedUs = math.min(
      mostUs.toDouble(),
      _allowedUs + (nowUs - _sinceUs) * _share(nowUs),
    );
    _sinceUs = nowUs;
    return _allowedUs > 0;
  }

  double _share(int nowUs) => _line.isEmpty
      ? share
      : share + (nowUs - _line.first.since) / (3 * withinUs);

  int _tell(void Function() tell, int nowUs) {
    tell();
    final afterUs = _clock();
    _allowedUs -= 2 * (afterUs - nowUs);
    return afterUs;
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
    final until = now + LoopLine.turnUs;
    while (_line.isNotEmpty &&
        (now - _line.first.since > withinUs || now < until && _mayTell(now))) {
      now = _tell(_line.removeFirst().tell, now);
    }
    if (_line.isNotEmpty) {
      _plan();
    }
  }
}
