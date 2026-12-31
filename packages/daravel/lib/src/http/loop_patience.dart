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

  /// Whether one that has waited for [waitedUs] is refused, whose turn it is
  /// at [nowUs].
  bool refuses(int waitedUs, int nowUs) {
    final cameUs = nowUs - waitedUs;
    if (cameUs >= _lastUs) {
      _sinceUs = cameUs; // Nobody was in line then.
    }
    _lastUs = nowUs;
    return waitedUs > limitUs && nowUs - _sinceUs > burst * limitUs;
  }
}
