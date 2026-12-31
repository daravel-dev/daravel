import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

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
    this._present,
  });

  final int withinUs;
  final Zone Function() _zone;
  final int Function() _clock;
  final double share;
  final int Function()? _present;

  late double _now = share;
  int _hereBefore = 0;
  int _came = 0;
  int _lookedUs = 0;

  static final int windowUs =
      int.parse(Platform.environment['ZZ_WINDOW'] ?? '100') * 1000;
  static final double fall =
      int.parse(Platform.environment['ZZ_FALL'] ?? '90') / 100;
  static final double shrinks =
      int.parse(Platform.environment['ZZ_SHRINKS'] ?? '5') / 100;
  static final double first =
      int.parse(Platform.environment['ZZ_BEGIN'] ?? '100') / 100;
  static final double grows =
      int.parse(Platform.environment['ZZ_GROWS'] ?? '25') / 100;
  static final int mostHeldUs =
      int.parse(Platform.environment['ZZ_MOST'] ?? '1500') * 1000;

  void _look(int nowUs) {
    final present = _present;
    if (present == null || nowUs - _lookedUs < windowUs) {
      return;
    }
    final here = present() + _line.length;
    final grown = here - _hereBefore;
    if (nowUs - _lookedUs > 4 * windowUs) {
      _now = first;
    } else if (grown > _came * grows) {
      _now = math.min(1, _now * 2);
    } else if (_line.isEmpty || grown > -_came * shrinks) {
      _now = math.max(share, _now * fall);
    }
    _hereBefore = here;
    _came = 0;
    _lookedUs = nowUs;
  }

  static const int mostUs = LoopLine.turnUs;

  final ListQueue<({void Function() tell, int since})> _line = ListQueue();
  bool _isPlanned = false;
  double _allowedUs = mostUs.toDouble();
  int _sinceUs = 0;

  int get length => _line.length;

  static const int againUs = 1000000;
  static final bool zzFirst = Platform.environment['ZZ_FIRST'] == '1';

  final Uint32List _refusedMs = Uint32List(1 << 16);

  /// Whether the last request on [connection] was refused less than a second
  /// ago.
  bool isAgain(int? connection) {
    if (connection == null) {
      return false;
    }
    final nowMs = _clock() ~/ 1000 + 1;
    final at = connection & 0xffff;
    final before = _refusedMs[at];
    return before != 0 && nowMs - before < againUs ~/ 1000;
  }

  void add(void Function() tell, {int? connection}) {
    final now = _clock();
    if (zzFirst) {
      final isAgain = this.isAgain(connection);
      void told() {
        tell();
        if (connection != null) {
          _refusedMs[connection & 0xffff] = _clock() ~/ 1000 + 1;
        }
      }

      if (!isAgain) {
        _mayTell(now);
        _tell(told, now);
        _allowedUs = math.max(-mostUs.toDouble(), _allowedUs);
        return;
      }
      if (_line.isEmpty && _mayTell(now)) {
        _tell(told, now);
        return;
      }
      _line.add((tell: told, since: now));
      _plan();
      return;
    }
    _came++;
    _look(now);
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

  double _share(int nowUs) => _present != null
      ? _now
      : _line.isEmpty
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
    _look(now);
    final until = now + LoopLine.turnUs;
    while (_line.isNotEmpty &&
        (now - _line.first.since > mostHeldUs ||
            now < until && _mayTell(now))) {
      now = _tell(_line.removeFirst().tell, now);
    }
    if (_line.isNotEmpty) {
      _plan();
    }
  }
}
