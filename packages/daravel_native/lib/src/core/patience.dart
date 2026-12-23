/// Whether it was worth it to wait, so far: whoever waited for nothing does
/// without for a while, longer each time, and starts afresh once something
/// came.
final class Patience {
  /// The most turns that go by without a wait.
  static const int most = 64;

  int _rest = 0;
  int _resting = 0;

  /// Whether to wait this time. After a `true`, [ended] tells how it went.
  bool mayWait() {
    if (_resting == 0) return true;
    _resting--;
    return false;
  }

  /// The wait is over, and something [came] or did not.
  void ended({required bool came}) {
    if (came) {
      _rest = 0;
    } else {
      _rest = _rest == 0 ? 1 : (_rest < most ? _rest * 2 : most);
      _resting = _rest;
    }
  }
}
