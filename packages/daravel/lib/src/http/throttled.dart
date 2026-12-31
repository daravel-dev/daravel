/// What a `throttle` middleware has counted for a request: kept beside the
/// request until its response comes by ([throttledOf]).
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

/// What the `throttle` middleware around a place have counted for the request
/// there, the innermost first; null for none. It goes with the request.
final Expando<Throttled> throttledOf = Expando<Throttled>('throttled');
