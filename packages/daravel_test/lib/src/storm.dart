import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'redis.dart';

/// Something the application depends on fails, for the rest of the test or
/// until [end]: what does it answer meanwhile, and does it recover without
/// a restart?
///
/// ```dart
/// final storm = Storm.exhaustedPool(app);
/// (await client.get('/orders')).assertStatus(503);
/// expect(storm.hits, isPositive);
/// await storm.end();
/// (await client.get('/orders')).assertOk();
/// ```
///
/// Nothing is left of it after the test, also when the test fails. Storms
/// can run together.
final class Storm {
  Storm._(this._hits, this._undo) {
    addTearDown(end);
  }

  /// Takes [redis] away as [outage] says; [end] brings it back on the same
  /// port with the data it had.
  static Future<Storm> redisDown(
    TestRedis redis, {
    RedisOutage outage = RedisOutage.refused,
  }) async {
    await redis.setOutage(outage);
    return Storm._(() => redis.refusals, () => redis.setOutage(null));
  }

  /// Every statement and the start of every transaction of [app] take
  /// [delay] longer, on [connection] or on all of them. The delay counts in
  /// `DB.listen` and in slow query logs, and leaves the isolate free, as
  /// waiting for a server does.
  static Storm slowDatabase(
    Application app,
    Duration delay, {
    String? connection,
  }) => _database(
    app,
    connection,
    (name, {required holdsConnection}) => Future<void>.delayed(delay),
  );

  /// Every connection of the pool of [app] is taken: a statement or a
  /// transaction waits for [wait] and throws a [PoolExhaustedException], on
  /// [connection] or on all of them, also on SQLite, which has no pool. A
  /// transaction the application has begun goes on: it has its connection.
  /// The transaction of `refreshDatabase` does not count as one.
  ///
  /// The queries of the test itself (`assertDatabaseHas`) fail as well: call
  /// [end] before them.
  static Storm exhaustedPool(
    Application app, {
    Duration wait = const Duration(milliseconds: 50),
    String? connection,
  }) => _database(app, connection, (name, {required holdsConnection}) async {
    if (!holdsConnection) {
      await Future<void>.delayed(wait);
      throw PoolExhaustedException(name, wait);
    }
  });

  static Storm _database(
    Application app,
    String? connection,
    DatabaseObstacle obstacle,
  ) {
    var hits = 0;
    final remove = app.container.make<DatabaseManager>().obstruct((
      name, {
      required holdsConnection,
    }) async {
      if (connection == null || connection == name) {
        hits++;
        await obstacle(name, holdsConnection: holdsConnection);
      }
    });
    return Storm._(() => hits, () async => remove());
  }

  /// The upstream servers whose URL matches [pattern] (`*` wildcards, as in
  /// `Http.fake`) accept the requests of the `Http` client of [app] and
  /// never answer: each ends with its own `timeout`. The requests go over a
  /// real connection, also those `Http.fake` would answer. [end] closes the
  /// connections still waiting.
  static Future<Storm> hungUpstream(Application app, String pattern) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final open = <Socket>[];
    server.listen((socket) {
      open.add(socket);
      socket.done.ignore();
      socket.listen((_) {}, onError: (Object _) {});
    });
    final remove = app.container.make<HttpClientFactory>().divert(
      pattern,
      Uri(scheme: 'http', host: '127.0.0.1', port: server.port),
    );
    return Storm._(() => open.length, () async {
      remove();
      await server.close();
      for (final socket in open) {
        socket.destroy();
      }
    });
  }

  final int? Function() _hits;
  final Future<void> Function() _undo;
  int? _lastHits;
  Future<void>? _ended;

  /// How often the application met the storm: queries, requests, or what
  /// reached a Redis that is [RedisOutage.dropped] or [RedisOutage.silent].
  /// Null at a port that refuses, where nobody counts. A test that never
  /// met its storm proves nothing.
  int? get hits => _ended == null ? _hits() : _lastHits;

  /// Ends the storm: everything answers again. Once is enough; the end of
  /// the test does it otherwise.
  Future<void> end() {
    if (_ended == null) {
      _lastHits = _hits();
    }
    return _ended ??= _undo();
  }
}
