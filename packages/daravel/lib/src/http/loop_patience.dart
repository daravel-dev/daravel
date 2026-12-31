import 'package:meta/meta.dart';

/// Who has waited for the event loop for too long when their turn comes.
///
/// [limitUs] is what anybody may wait, but not every line is a storm. Those of
/// a burst have come together: the last of them waits for all the others, and
/// then it is over. A refusal would only make its client come again. In a
/// storm more come than are served meanwhile, and the line does not end. By
/// that they are told apart: who is in a line that has stood for no longer than
/// [burst] times the limit is served, and from then on, until nobody is in it,
/// only who has waited no longer than [limitUs].
///
/// Somebody waits at any moment on a busy worker, for a millisecond or ten. So
/// the line ends with who has waited for less than a [calm]th of the limit as
/// well: else a worker that is held up once, for longer than the limit, would
/// refuse whoever came meanwhile.
///
/// It knows no line and no clock: only those who have [hadTurn], in the order
/// in which they came.
@internal
final class LoopPatience {
  /// One with a limit of [limitUs] microseconds.
  LoopPatience(this.limitUs);

  final int limitUs;

  /// How many times the limit a burst may take. At the 500 ms of production
  /// that is a second and a half: 300 requests of 5 ms.
  static const int burst = 3;

  /// Which part of the limit is no wait.
  static const int calm = 10;

  /// When the first of the line came, and when the last one had its turn.
  int _sinceUs = 0;
  int _lastUs = 0;

  /// Whether one that has waited for [waitedUs] is refused if its turn is at
  /// [nowUs].
  bool refuses(int waitedUs, int nowUs) =>
      waitedUs > limitUs && nowUs - _since(waitedUs, nowUs) > burst * limitUs;

  /// One that had waited for [waitedUs] has its turn at [nowUs], whatever
  /// comes of it.
  void hadTurn(int waitedUs, int nowUs) {
    _sinceUs = _since(waitedUs, nowUs);
    _lastUs = nowUs;
  }

  /// When the line began in which one was that has waited for [waitedUs] at
  /// [nowUs]: with itself, if the last one had its turn before it came, or it
  /// has hardly waited.
  int _since(int waitedUs, int nowUs) {
    final cameUs = nowUs - waitedUs;
    return cameUs >= _lastUs || waitedUs < limitUs ~/ calm ? cameUs : _sinceUs;
  }
}
