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
/// It knows no line and no clock: only those whose turn it is, in the order in
/// which they came.
///
/// One may be asked about before it has its turn: by whom to read it costs more
/// than to refuse it. It is refused then if it would be now, and otherwise
/// nothing has happened.
@internal
final class LoopPatience {
  /// One with a limit of [limitUs] microseconds.
  LoopPatience(this.limitUs);

  final int limitUs;

  /// How many times the limit a burst may take. At the 500 ms of production
  /// that is a second and a half: 300 requests of 5 ms.
  static const int burst = 3;

  /// When the first of the line came, and when the last one had its turn.
  int _sinceUs = 0;
  int _lastUs = 0;

  /// Whether one that has waited for [waitedUs] at [nowUs] is refused, whose
  /// turn has come if [isTurn].
  bool refuses(int waitedUs, int nowUs, {bool isTurn = true}) {
    final cameUs = nowUs - waitedUs;
    // Nobody was in line when it came, if the last one had its turn before.
    final sinceUs = cameUs >= _lastUs ? cameUs : _sinceUs;
    final isRefused = waitedUs > limitUs && nowUs - sinceUs > burst * limitUs;
    if (isTurn || isRefused) {
      _sinceUs = sinceUs;
      _lastUs = nowUs;
    }
    return isRefused;
  }
}
