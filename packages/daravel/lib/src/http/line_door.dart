import 'dart:math' as math;

import 'package:meta/meta.dart';

/// Decides, for each request, whether the line for a handler is too long to
/// join.
///
/// The requests before it, times what a turn took in the last round in which
/// all of them were taken, less the time since the last one came back, are how
/// long it would wait; for longer than [limitUs] it is refused. Once a turn is
/// free, all that was read is over, so nothing is known of an earlier line or a
/// storm; and when none has come back for longer than one takes, the first in
/// line tells as well, by its age. The line may become as long again as it was
/// when the first turn came back, and whoever is in it stays: a burst, or a
/// fixed number of clients who each send the next request after an answer, is
/// no storm. In one, others come on top: each refusal takes one place off that
/// allowance, and once nothing is left of it, who has waited one and a half
/// times the limit is sent away. The allowance ends with the line, and is good
/// for nothing while no turn has come back for [limitUs]. It is good for a wait
/// of one and a half times the limit as well, or for any in a line that the
/// server itself makes (`isOurs`): without `HTTP_MAX_CONCURRENCY=auto` those in
/// it would be at work, each waiting for a query at a time.
///
/// It knows no gate and no clock, and works for each request in the same few
/// steps, however long the line is.
@internal
final class LineDoor {
  /// A door behind which nobody is to wait longer than [limitUs]
  /// microseconds.
  LineDoor(this.limitUs);

  final int limitUs;

  /// The fewest turns that tell how long one takes: a hiccup of the isolate
  /// holds one up.
  static const int few = 8;

  /// When the last turn came back, or since when all are taken.
  int _lastUs = 0;

  /// The turns that came back in this round, which began [_roundUs]. It is
  /// over when as many did as there are: handlers that started together end
  /// together, and halfway through that a turn looks longer than it is.
  int _round = 0;
  int _roundUs = 0;

  /// What a turn took in the last whole round: its time by its turns. `null`
  /// before one was over.
  double? _turnUs;

  /// How many turns there are besides the one that comes back next, and may
  /// come back with it.
  int _others = 0;

  /// How long the line may become again; `null` until the first turn came back
  /// or the first request was refused.
  int? _allowed;

  /// All turns are taken since [nowUs], or one is free: a new line begins.
  void restart(int nowUs) {
    _lastUs = _roundUs = nowUs;
    _round = 0;
    _turnUs = null;
    _allowed = null;
  }

  /// Nobody is in line any more: who comes next is in another one.
  void emptied() => _allowed = null;

  /// A turn came back at [nowUs] while all [turns] were taken and [before]
  /// requests waited for one.
  void ended(int nowUs, {required int before, required int turns}) {
    _allowed ??= before;
    _lastUs = nowUs;
    if (++_round >= turns && _round >= few) {
      _turnUs = (nowUs - _roundUs) / _round;
      _others = turns - 1;
      _round = 0;
      _roundUs = nowUs;
    }
  }

  /// A request was refused, or sent away, for the line of [before].
  void refused({required int before}) {
    final allowed = _allowed ??= before + 1;
    if (allowed > 0) {
      _allowed = allowed - 1;
    }
  }

  /// Whether it is known what a turn takes.
  bool get knowsPace => _turnUs != null;

  /// The longest anybody stays in line; `null` for as long as it takes.
  int? get longestUs => _allowed == 0 ? _boundUs : null;

  int get _boundUs => limitUs * 3 ~/ 2;

  /// How long a request that comes at [nowUs] would wait behind [before]
  /// others, the first of whom has waited for [firstUs]. No longer than
  /// [limitUs] when it is among those the line has room for all the same.
  int waitUs(
    int nowUs, {
    required int before,
    required int firstUs,
    required bool isOurs,
  }) {
    final turnUs = _turnUs;
    if (turnUs == null) {
      return firstUs;
    }
    // Handlers that work side by side come back in clumps: the time since
    // the last one did is part of the wait for those that come next.
    final sinceUs = nowUs - _lastUs;
    final paced = math.max(
      0,
      (before * turnUs - math.min(sinceUs, _others * turnUs)).round(),
    );
    final wait = sinceUs > turnUs ? math.max(paced, firstUs) : paced;
    final hasRoom = before < (_allowed ?? 0) && sinceUs <= limitUs;
    return hasRoom && (isOurs || wait <= _boundUs)
        ? math.min(wait, limitUs)
        : wait;
  }
}
