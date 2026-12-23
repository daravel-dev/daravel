import 'package:meta/meta.dart';

/// The time by which the HTTP server of this isolate measures lags,
/// deadlines and answers: microseconds of a clock that only goes on.
///
/// The server reads it once as a request comes in. What the request passes
/// before anything waits takes that reading ([ofRequest]) instead of one
/// of its own.
@internal
abstract final class ServeClock {
  static final Stopwatch _watch = Stopwatch()..start();
  static int? _ofRequest;

  /// The time now.
  static int read() => _watch.elapsedMicroseconds;

  /// The reading of the request that is being served, where nothing has
  /// waited since; the time now anywhere else.
  static int ofRequest() => _ofRequest ?? read();

  /// [ofRequest], for the last time: what the request runs next may take
  /// long, and may serve another request.
  static int takeOfRequest() {
    final at = ofRequest();
    _ofRequest = null;
    return at;
  }

  /// Runs [serve] for a request read [at], or at an unknown time.
  static R serving<R>(int? at, R Function() serve) {
    final before = _ofRequest;
    _ofRequest = at;
    try {
      return serve();
    } finally {
      _ofRequest = before;
    }
  }
}
