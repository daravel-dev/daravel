/// What a `throttle` middleware has counted for a request: kept with the
/// request until its response comes by (`Request.throttled`).
final class Throttled {
  /// Counted by the middleware [by], in front of what [outer] is of.
  const Throttled(this.by, this.limit, this.remaining, this.outer);

  /// The middleware, which alone reads this.
  final Object by;

  /// The attempts allowed under its strictest limit.
  final int limit;

  /// Those left.
  final int remaining;

  /// What the middleware around it have counted.
  final Throttled? outer;
}
