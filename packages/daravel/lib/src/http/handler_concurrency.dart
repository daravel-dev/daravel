import 'package:meta/meta.dart';

/// How many handlers one worker runs at once: `HTTP_MAX_CONCURRENCY`,
/// `serve --max-concurrency` and `ServeOptions.concurrency`.
///
/// ```dart
/// const ServeOptions(concurrency: HandlerConcurrency.auto());
/// const ServeOptions(concurrency: HandlerConcurrency.auto(min: 8, max: 64));
/// const ServeOptions(concurrency: HandlerConcurrency.fixed(16));
/// ```
@immutable
final class HandlerConcurrency {
  /// No limit: every handler starts as soon as its request has arrived.
  const HandlerConcurrency.off() : limit = null, min = null, max = null;

  /// At most [limit] handlers at once, as `HTTP_MAX_CONCURRENCY=N`.
  const HandlerConcurrency.fixed(int this.limit)
    : assert(limit > 0, 'A fixed limit is at least 1'),
      min = null,
      max = null;

  /// The worker sets the limit itself, between [min] and [max], from what
  /// it measures: `HTTP_MAX_CONCURRENCY=auto` (`auto:MIN-MAX` with bounds
  /// of your own).
  ///
  /// The limit is [max] until handlers queue for the connections of a busy
  /// database pool. Then it comes down to what uses that pool: more
  /// handlers would only hold what they loaded while they wait. It goes up
  /// again when requests wait for a turn that the pool is no reason for, so
  /// handlers that wait on something slow do not keep quick requests
  /// waiting behind them. A handler that runs query after query, as an
  /// export does, goes on without a turn from its 100th query on; only
  /// [max] counts it too.
  ///
  /// `const` bounds are checked by an assertion and, for a compiled
  /// server, by whatever takes the value: bounds that cannot hold are an
  /// [ArgumentError] of [ServeOptions.fromEnv], `Application.serveWith` and
  /// [ServerEngine].
  const HandlerConcurrency.auto({int this.min = 4, int this.max = 65536})
    : assert(min >= 1, 'The lower bound is at least 1'),
      assert(max >= min, 'The upper bound is not below the lower one'),
      limit = null;

  /// Reads a value of `HTTP_MAX_CONCURRENCY`: a number (`0` for no limit),
  /// `off`, `auto` or `auto:MIN-MAX`. Anything else is an [ArgumentError]
  /// that names [name].
  static HandlerConcurrency parse(
    String value, {
    String name = 'HTTP_MAX_CONCURRENCY',
  }) {
    final text = value.trim().toLowerCase();
    if (text == 'off') {
      return const HandlerConcurrency.off();
    }
    if (text == 'auto') {
      return const HandlerConcurrency.auto();
    }
    final bounds = _bounds.firstMatch(text);
    if (bounds != null) {
      final min = int.tryParse(bounds[1]!);
      final max = int.tryParse(bounds[2]!);
      if (min == null || max == null || min < 1 || max < min) {
        throw ArgumentError.value(
          value,
          name,
          'the bounds of auto are MIN-MAX, with MIN at least 1 and MAX not '
          'below MIN',
        );
      }
      return HandlerConcurrency.auto(min: min, max: max);
    }
    final number = int.tryParse(text);
    if (number == null || number < 0) {
      throw ArgumentError.value(
        value,
        name,
        'must be a positive integer, 0 or off for no limit, auto, or '
        'auto:MIN-MAX',
      );
    }
    return number == 0
        ? const HandlerConcurrency.off()
        : HandlerConcurrency.fixed(number);
  }

  static final RegExp _bounds = RegExp(r'^auto:([0-9]+)-([0-9]+)$');

  /// The fixed limit; `null` for [HandlerConcurrency.off] and
  /// [HandlerConcurrency.auto].
  final int? limit;

  /// The lower bound of [HandlerConcurrency.auto]; `null` otherwise.
  final int? min;

  /// The upper bound of [HandlerConcurrency.auto]; `null` otherwise.
  final int? max;

  /// Throws an [ArgumentError] that names [name] when no worker could
  /// apply this: a fixed limit below 1, a lower bound below 1 or an upper
  /// bound below the lower one.
  @internal
  void checkBounds(String name) {
    final limit = this.limit;
    final min = this.min;
    final max = this.max;
    if (limit != null && limit < 1) {
      throw ArgumentError.value(
        limit,
        name,
        'a fixed limit is at least 1 (HandlerConcurrency.off() is no limit)',
      );
    }
    if (min != null && max != null && (min < 1 || max < min)) {
      throw ArgumentError.value(
        '$min-$max',
        name,
        'the lower bound of auto is at least 1, and the upper bound is not '
            'below it',
      );
    }
  }

  /// Whether the worker sets the limit itself.
  bool get isAuto => min != null;

  /// Whether there is no limit.
  bool get isOff => limit == null && min == null;

  @override
  bool operator ==(Object other) =>
      other is HandlerConcurrency &&
      other.limit == limit &&
      other.min == min &&
      other.max == max;

  @override
  int get hashCode => Object.hash(limit, min, max);

  /// As `HTTP_MAX_CONCURRENCY` spells it: `off`, `16`, `auto`, `auto:8-64`.
  @override
  String toString() {
    if (!isAuto) {
      return limit == null ? 'off' : '$limit';
    }
    return min == 4 && max == 65536 ? 'auto' : 'auto:$min-$max';
  }
}
