import 'dart:async';

/// Who wants to know that work in this zone waits for a connection of a
/// pool: the handler limit of `HTTP_MAX_CONCURRENCY=auto`, which counts
/// the handlers of its worker that wait for one right now, and
/// `HTTP_MAX_QUEUE_DELAY`, which refuses requests while a pool gives nobody
/// a connection.
///
/// A pooled database driver reports every connection it asks its pool for:
///
/// ```dart
/// final ended = ConnectionWaits.current?.begin(pool, maxConnections);
/// try {
///   return await pool.withConnection((connection) {
///     ended?.call(connected: true);
///     return body(connection);
///   });
/// } finally {
///   // Only the first call counts: this one is for a pool that gave none.
///   ended?.call(connected: false);
/// }
/// ```
///
/// A driver that reports nothing works as before, and neither setting sees
/// its pool.
abstract interface class ConnectionWaits {
  static final Object _key = Object();

  /// The one of this zone, if any: work that no request handler does
  /// (a queue worker, a command, a WebSocket session) has none.
  static ConnectionWaits? get current =>
      _ran ? Zone.current[_key] as ConnectionWaits? : null;

  /// Whether [run] was ever called: until then no zone has one, and to find
  /// that out a query would look through every zone around it.
  static bool _ran = false;

  /// Runs [body] with [waits] as [current].
  static R run<R>(ConnectionWaits waits, R Function() body) {
    _ran = true;
    return runZoned(body, zoneValues: {_key: waits});
  }

  /// A query or a transaction asks [pool] for one of its [connections].
  /// Any object that is the same for the same pool will do: it only tells
  /// one pool from another. The function returned ends the wait, and says
  /// whether it ended with a connection (`connected`); only its first call
  /// counts.
  ///
  /// Throws a `PoolExhaustedException` when the request is refused: it has
  /// had no connection yet, and the pool has given none to anybody for longer
  /// than `HTTP_MAX_QUEUE_DELAY`. So call it before the pool is asked.
  void Function({required bool connected}) begin(Object pool, int connections);
}
