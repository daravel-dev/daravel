@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// `RouteEntry.idempotent()` on the `database` store of a real server. The
/// `test/http/idempotent_*` files have the rules themselves, on SQLite.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('idempotent (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  group(
    'PostgreSQL',
    () => idempotentDatabaseTests(StoreServer.postgres(url, 'idempotent')),
  );
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void idempotentDatabaseTests(StoreServer server) {
  server.prepare();

  late int runs;

  /// What the handler does, after it has written its order.
  late FutureOr<Object?> Function() answer;

  /// What a middleware around the route does.
  late Future<Response> Function(Future<Response> Function() route) around;

  tearDown(Clock.restore);
  setUp(() {
    runs = 0;
    answer = () => Response.created({'run': runs});
    around = (route) => route();
  });

  Future<Application> boot({
    Duration ttl = const Duration(hours: 24),
    Duration lockFor = const Duration(seconds: 30),
    Map<String, String> env = const {},
    ServerProxy? proxy,
    bool writes = true,
  }) => server.boot(
    env: env,
    proxy: proxy,
    build: (builder) => builder
        .withDatabaseDriver('losing', (_, _) => const _LosingDriver())
        .withDatabaseConnection(
          'other',
          (_) => const ConnectionConfig(driver: 'losing', database: ''),
        )
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (_) async {
                runs++;
                if (writes) {
                  await DB.table('orders').insertGetId({'item': 'tea'});
                }
                return answer();
              })
              .middleware([
                FunctionalMiddleware(
                  (request, next) => around(() => next(request)),
                ),
              ])
              .timeout(const Duration(seconds: 20))
              .idempotent(ttl: ttl, lockFor: lockFor),
        ),
  );

  Future<Response> send(
    Application app, {
    String key = 'key-1',
    Object? json = const {'item': 'tea'},
  }) => app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: json,
      headers: {'accept': 'application/json', 'idempotency-key': key},
    ),
  );

  bool replayed(Response response) =>
      response.headers['idempotency-replayed'] == 'true';

  Future<void> expectReplay(Application app, {int run = 1}) async {
    final repeat = await send(app);
    final body = await repeat.bodyText();
    expect((repeat.status, replayed(repeat)), (201, true), reason: body);
    expect(jsonDecode(body), {'run': run});
    expect(runs, run);
  }

  Future<int> orders(Application app) =>
      app.run(() => DB.table('orders').count());

  /// A second of the frozen [Clock], by which a lock expires, and at least one
  /// extension of a lock of two seconds before it is over: the holder extends it
  /// on the clock of the machine, three times in those two seconds, and what is
  /// due first runs first, however late both are.
  Future<void> secondOfALock() async {
    await Future<void>.delayed(const Duration(seconds: 1));
    Clock.travel(const Duration(seconds: 1));
  }

  /// Twenty requests at once, half to each of [apps]: one runs, and the
  /// others are refused meanwhile or get its answer.
  Future<void> race(List<Application> apps, {String key = 'key-1'}) async {
    final before = runs;
    final answers = await Future.wait([
      for (var i = 0; i < 20; i++) send(apps[i % apps.length], key: key),
    ]);
    expect(runs, before + 1);
    expect([
      for (final a in answers)
        if (a.status == 201 && !replayed(a)) a,
    ], hasLength(1));
    for (final a in answers) {
      expect(a.status, anyOf(201, 409));
      if (a.status == 409) {
        expect(a.headers['retry-after'], '1');
      }
    }
  }

  test('a repeat to another process gets the first answer', () async {
    final first = await boot();
    final second = await boot();
    answer = () =>
        Response.created({'run': runs})
            .withHeader('location', '/orders/1')
            .withHeader('x-note', 'kept');
    final response = await send(first);
    expect((response.status, replayed(response)), (201, false));

    final repeat = await send(second);
    expect((repeat.status, replayed(repeat)), (201, true));
    expect(jsonDecode(await repeat.bodyText()), {'run': 1});
    expect(repeat.headers['location'], '/orders/1');
    expect(repeat.headers['x-note'], 'kept');

    expect((await send(second, json: {'item': 'coffee'})).status, 422);
    expect((runs, await orders(first)), (1, 1));
    expect((await send(second, key: 'key-2')).status, 201);
    expect((runs, await orders(first)), (2, 2));
  });

  test('a refusal gives the key back', () async {
    final app = await boot();
    answer = () => throw const HttpException(422, 'no tea');
    expect((await send(app)).status, 422);
    answer = () => Response.created({'run': runs});
    expect((await send(app)).status, 201);
    await expectReplay(app, run: 2);
  });

  for (final commits in [true, false]) {
    test('a transaction around one of another connection whose COMMIT had no '
        'answer ${commits ? 'commits' : 'rolls back'}: a repeat gets a 409 '
        'all the same', () async {
      final app = await boot(writes: false);
      around = (route) => DB.transaction(() async {
        try {
          return await DB.transaction(route, connection: 'other');
        } on UnknownCommitException {
          if (!commits) {
            rethrow;
          }
          return Response.json(const {}, status: 500);
        }
      });
      expect((await send(app)).status, 500);
      around = (route) => route();
      final repeat = await send(app);
      expect((repeat.status, replayed(repeat)), (409, true));
      expect(await repeat.bodyText(), contains('not known'));
      expect(runs, 1);
    });
  }

  test('of many requests at once to two processes one runs', () async {
    final apps = [await boot(), await boot()];
    answer = () async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return Response.created({'run': runs});
    };
    for (var i = 1; i <= 5; i++) {
      await race(apps, key: 'order-$i');
      expect(await orders(apps.first), i);
    }
    // Nor does one that answers at once leave a gap.
    answer = () => Response.created({'run': runs});
    for (var i = 6; i <= 15; i++) {
      await race(apps, key: 'order-$i');
      expect(await orders(apps.first), i);
    }
  });

  test('the key of a process that died is taken until its lock ends, and '
      'then by one', () async {
    final apps = [await boot(), await boot()];
    Clock.freeze();
    // The lock of the key, as its holder wrote it.
    late Map<String, Object?> lock;
    answer = () async {
      lock = (await DB.table('cache_locks').get()).single;
      throw const HttpException(422, 'given back');
    };
    expect((await send(apps.first)).status, 422);
    expect(await apps.first.run(() => DB.table('cache_locks').count()), 0);
    await apps.first.run(
      () => DB.table('cache_locks').insert({
        ...lock,
        'owner': 'died',
        'expiration': Clock.now().millisecondsSinceEpoch ~/ 1000 + 3,
      }),
    );
    answer = () async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return Response.created({'run': runs});
    };
    final refused = await send(apps.last);
    expect((refused.status, runs), (409, 1));
    expect(refused.headers['retry-after'], '1');
    Clock.travel(const Duration(seconds: 3));
    await race(apps);
    expect(await orders(apps.first), 2);
  });

  test('a handler that outlasts its lock keeps it', () async {
    final apps = [
      await boot(lockFor: const Duration(seconds: 2)),
      await boot(lockFor: const Duration(seconds: 2)),
    ];
    final began = Completer<void>();
    final end = Completer<void>();
    answer = () async {
      began.complete();
      await end.future;
      return Response.created({'run': runs});
    };
    Clock.freeze();
    final first = send(apps.first);
    await began.future;
    final statuses = <int>[];
    for (var i = 0; i < 5; i++) {
      await secondOfALock();
      statuses.add((await send(apps.last)).status);
    }
    end.complete();
    expect(statuses, everyElement(409));
    expect((await first).status, 201);
    await expectReplay(apps.last);
  });

  for (final (zone, env) in [
    ('the usual time zone', const <String, String>{}),
    if (server.otherZone.isNotEmpty) ('another time zone', server.otherZone),
  ]) {
    test('an answer is kept for its time and no longer, in $zone', () async {
      Clock.freeze();
      final app = await boot(ttl: const Duration(seconds: 3), env: env);
      expect((await send(app)).status, 201);
      await expectReplay(app);
      // `cache:prune-expired` leaves it alone.
      Future<int> prune() => app.run(
        () => (Cache.store().store as PrunableCacheStore).pruneExpired(),
      );
      expect(await prune(), 0);
      await expectReplay(app);
      Clock.travel(const Duration(seconds: 4));
      final again = await send(app);
      expect((again.status, replayed(again), runs), (201, false, 2));
      await expectReplay(app, run: 2);
      Clock.travel(const Duration(seconds: 4));
      expect(await prune(), 1);
    });
  }

  test('a store that is away refuses before the handler', () async {
    final proxy = await server.proxy();
    // The handler needs no database: nothing but the store refuses.
    final app = await boot(proxy: proxy, writes: false);
    proxy.away();
    for (final key in ['key-1', 'key-2']) {
      final response = await send(app, key: key);
      expect((response.status, runs), (503, 0));
      expect(response.headers['retry-after'], isIn(['1', '2', '3']));
      expect(replayed(response), isFalse);
    }
    proxy.back();
    expect((await send(app)).status, 201);
    await expectReplay(app);
    // Nor is a repeat run while the store cannot tell of the first one.
    proxy.away();
    expect(((await send(app)).status, runs), (503, 1));
    proxy.back();
    await expectReplay(app);
  });

  test('so does one that does not answer', () async {
    final proxy = await server.proxy();
    final app = await boot(
      proxy: proxy,
      writes: false,
      env: const {'DB_QUERY_TIMEOUT': '1', 'DB_CONNECT_TIMEOUT': '1'},
    );
    expect((await send(app)).status, 201);
    proxy.silent = true;
    for (final key in ['key-1', 'key-2']) {
      expect(((await send(app, key: key)).status, runs), (503, 1));
    }
  });

  test('an answer that the store could not take is written when it is back, '
      'and no repeat runs meanwhile', () async {
    final proxy = await server.proxy();
    final apps = [await boot(proxy: proxy, writes: false), await boot()];
    answer = () {
      proxy.away();
      return Response.created({'run': runs});
    };
    // Tried for longer than the request waits: the outage lasts on.
    expect((await send(apps.first)).status, 201);
    expect(((await send(apps.last)).status, runs), (409, 1));
    proxy.back();
    final watch = Stopwatch()..start();
    var repeat = await send(apps.last);
    while (repeat.status == 409 && watch.elapsed.inSeconds < 10) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      repeat = await send(apps.last);
    }
    expect((repeat.status, replayed(repeat), runs), (201, true, 1));
  });

  test('an answer comes back byte for byte', () async {
    final app = await boot();
    final random = Random(1);
    final bodies = {
      'nothing': const <int>[],
      'every byte': [for (var i = 0; i < 256; i++) i],
      'not UTF-8, with NUL': const [0, 0xff, 0xfe, 0x27, 0x5c, 0, 0xc3],
      'other scripts': utf8.encode('Şişli 東京 \u{1F375} \\ \' " % _ ?'),
      'the longest that is kept': [
        for (var i = 0; i < IdempotentMiddleware.maxStoredBytes; i++)
          random.nextInt(256),
      ],
    };
    // The longest key there is, of the characters a query could trip over.
    String key(int i) => "$i'%_?;--".padRight(255, 'k');
    var i = 0;
    for (final MapEntry(key: name, value: bytes) in bodies.entries) {
      answer = () => Response(
        status: 201,
        headers: Headers({
          'content-type': ['application/octet-stream'],
        }),
        body: BytesBody(bytes),
      );
      final json = {'item': name, 'note': '\u{1F375} \u0000'};
      expect((await send(app, key: key(i), json: json)).status, 201);
      final repeat = await send(app, key: key(i), json: json);
      expect((repeat.status, replayed(repeat)), (201, true), reason: name);
      expect(await repeat.bodyBytes(), bytes, reason: name);
      expect(runs, ++i);
    }
  });

  test('an answer too large to keep: a 409, and no second run', () async {
    final app = await boot();
    answer = () => Response(
      status: 201,
      body: BytesBody(List.filled(IdempotentMiddleware.maxStoredBytes + 1, 7)),
    );
    expect((await send(app)).status, 201);
    final repeat = await send(app);
    expect((repeat.status, replayed(repeat), runs), (409, true, 1));
    expect(repeat.headers.has('retry-after'), isFalse);
  });

  for (final (name, damage) in [
    ('cut off', (String value) => value.substring(0, 60)),
    ('empty', (String _) => ''),
    ("another program's", (String _) => 's:2:"hi";'),
  ]) {
    test('a row that is $name: a final 409, and no second run', () async {
      final app = await boot();
      expect((await send(app)).status, 201);
      await app.run(() async {
        final value = (await DB.table('cache').first())!['value']! as String;
        await DB.table('cache').update({'value': damage(value)});
      });
      final repeat = await send(app);
      expect((repeat.status, replayed(repeat), runs), (409, true, 1));
      expect(repeat.headers.has('retry-after'), isFalse);
      // It ends as any other, and the key is free then.
      await app.run(() => DB.table('cache').update({'expiration': 1}));
      expect(((await send(app)).status, runs), (201, 2));
      await expectReplay(app, run: 2);
    });
  }

  group('in a transaction around the route', () {
    setUp(() => around = (route) => DB.transaction(route));

    test('an answer is kept once it committed', () async {
      final apps = [await boot(), await boot()];
      expect((await send(apps.first)).status, 201);
      await expectReplay(apps.last);
      expect(await orders(apps.first), 1);
      expect(await apps.first.run(() => DB.table('cache_locks').count()), 0);
    });

    /// A transaction at [level], the server's own when null, that has read
    /// something before the route: as a middleware that finds the user or the
    /// tenant first. MySQL and MariaDB take the level from the environment.
    Future<Response> Function(Future<Response> Function()) readsFirst(
      String? level, {
      Future<void> Function()? then,
    }) =>
        (route) => DB.transaction(() async {
          final pg = server.connection == 'pgsql';
          if (level != null && pg) {
            await DB.statement('SET TRANSACTION ISOLATION LEVEL $level');
          }
          await DB.table('orders').where('id', 1).first();
          if (level != null) {
            final now = await DB.select(
              pg
                  ? "SELECT current_setting('transaction_isolation') AS level"
                  : 'SELECT @@transaction_isolation AS level',
            );
            expect(
              '${now.single['level']}'.toUpperCase().replaceAll('-', ' '),
              level,
            );
          }
          await then?.call();
          return route();
        });

    for (final (level, rounds) in [
      (null, 40),
      ('REPEATABLE READ', 10),
      ('SERIALIZABLE', 10),
    ]) {
      final at = level == null ? '' : ' at $level';
      final env = {'DB_ISOLATION_LEVEL': ?level};

      // One that is there: at SERIALIZABLE MySQL and MariaDB lock what a read
      // touches, and where there is no row, the place of the next one.
      Future<void> seed(Application app) =>
          app.run(() => DB.table('orders').insert({'item': 'seen'}));

      test('a repeat whose transaction began before the first one ended does '
          'not run$at', () async {
        final apps = [await boot(env: env), await boot(env: env)];
        await seed(apps.first);
        final began = Completer<void>();
        final ended = Completer<void>();
        around = readsFirst(
          level,
          then: () async {
            began.complete();
            await ended.future;
          },
        );
        final repeat = send(apps.last);
        await began.future;
        around = (route) => DB.transaction(route);
        expect((await send(apps.first)).status, 201);
        ended.complete();
        final answer = await repeat;
        expect(runs, 1);
        // A 503 where that transaction cannot see the answer: on PostgreSQL
        // at these levels, and MariaDB 11.6 and later may end it (1020).
        final version = await apps.first.run(
          () => DB.select('SELECT version() AS version'),
        );
        final pg = server.connection == 'pgsql';
        expect(
          (answer.status, replayed(answer)),
          '${version.single['version']}'.contains('MariaDB')
              ? anyOf((201, true), (503, false))
              : pg && level != null
              ? (503, false)
              : (201, true),
        );
        if (answer.status == 503) {
          expect(answer.headers.has('retry-after'), isTrue);
        }
        around = readsFirst(level);
        await expectReplay(apps.last);
        expect(await orders(apps.first), 1 + 1);
      });

      test('of many requests at once one runs there too$at', () async {
        final apps = [await boot(env: env), await boot(env: env)];
        await seed(apps.first);
        around = readsFirst(level);
        for (var i = 1; i <= rounds; i++) {
          final answers = await Future.wait([
            for (var j = 0; j < 8; j++)
              Future<void>.delayed(Duration(milliseconds: 2 * j))
                  .then((_) => send(apps[j % 2], key: 'order-$i')),
          ]);
          expect(runs, i);
          expect([for (final a in answers) a.status], contains(201));
          for (final a in answers) {
            // At SERIALIZABLE PostgreSQL may refuse the COMMIT of the
            // transaction around the route, when the middleware is done: that
            // is the application's error, which has no `attempts` here.
            if (a.status == 500 &&
                level == 'SERIALIZABLE' &&
                server.connection == 'pgsql') {
              expect('${a.exception}', contains(' 40001: '));
              continue;
            }
            // A 503 where the database gave the transaction up (a deadlock).
            expect(a.status, anyOf(201, 409, 503), reason: '${a.exception}');
            if (a.status != 201) {
              expect(a.headers.has('retry-after'), isTrue);
            }
          }
          expect(replayed(await send(apps.first, key: 'order-$i')), isTrue);
        }
        expect(await orders(apps.first), 1 + rounds);
      });
    }

    test('nothing but the answer is ever in the table: a process that dies '
        'leaves no row that a server of 1.31 would read', () async {
      final app = await boot();
      late int rows;
      answer = () async {
        rows = await DB.table('cache').count();
        return Response.created({'run': runs});
      };
      expect(((await send(app)).status, rows), (201, 0));
      await expectReplay(app);
    });

    test('the mark of a damaged row that ended is no answer: the next one '
        'runs', () async {
      final app = await boot();
      expect((await send(app)).status, 201);
      await app.run(
        () => DB.table('cache').update({
          'value': jsonEncode({'v': 'ended'}),
        }),
      );
      expect(((await send(app)).status, runs), (201, 2));
      await expectReplay(app, run: 2);
    });

    /// Another connection that holds `cache_locks` and, once `updated` is
    /// complete, wants the order 'x' as well, which the request changed by
    /// then: the two wait for each other. PostgreSQL ends the one that finds
    /// out, MySQL and MariaDB the one that wrote less: the request.
    Future<({Completer<void> updated, Future<void> undone})> holdLocks(
      List<Application> apps,
    ) async {
      await apps.first.run(() => DB.table('orders').insert({'item': 'x'}));
      final locked = Completer<void>();
      final updated = Completer<void>();
      final other = apps.last.run(
        () => DB.transaction(() async {
          await DB.table('orders').insert([
            for (var i = 0; i < 200; i++) {'item': 'heavy'},
          ]);
          await (server.connection == 'pgsql'
              ? DB.statement('LOCK TABLE cache_locks IN EXCLUSIVE MODE')
              : DB.select('SELECT * FROM cache_locks FOR UPDATE'));
          locked.complete();
          await updated.future;
          // Not before the request waits for `cache_locks`: PostgreSQL ends the
          // one that has waited for a second first.
          while (server.connection == 'pgsql' &&
              (await DB.select(
                "SELECT 1 FROM pg_locks WHERE relation = 'cache_locks'::regclass "
                'AND NOT granted',
              )).isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await DB.table('orders').where('item', 'x').update({'item': 'y'});
          throw const _Undo();
        }),
      );
      final undone = expectLater(other, throwsA(isA<_Undo>()));
      await locked.future;
      return (updated: updated, undone: undone);
    }

    // PostgreSQL loses the savepoint alone, so nothing is left to try again.
    for (final (attempts, status, ran) in [
      (1, 503, 0),
      if (server.connection == 'pgsql') (3, 503, 0) else (3, 201, 1),
    ]) {
      test('a deadlock before the handler, with $attempts attempts: '
          '$status', () async {
        final apps = [await boot(), await boot()];
        final (:updated, :undone) = await holdLocks(apps);
        var tries = 0;
        around = (route) => DB.transaction(() async {
          tries++;
          await DB.table('orders').where('id', 1).update({'item': 'z'});
          if (!updated.isCompleted) {
            updated.complete();
          }
          return route();
        }, attempts: attempts);
        final response = await send(apps.first);
        await undone;
        expect((response.status, runs), (status, ran));
        expect(response.headers.has('retry-after'), status == 503);
        if (server.connection != 'pgsql') {
          expect(tries, attempts == 1 ? 1 : 2);
        }
        around = (route) => DB.transaction(route);
        expect((await send(apps.first)).status, 201);
        expect(runs, 1);
      });
    }

    if (server.connection == 'pgsql') {
      // What fails is the COMMIT itself, with the error of the driver.
      for (final fails in [false, true]) {
        test(
          'a COMMIT that the server refuses after a refusal: a '
          '${fails ? '500, when the next try fails for itself' : '503'}',
          () async {
            final apps = [await boot(), await boot()];
            await apps.first.run(
              () => DB.table('orders').insert([
                {'item': 'a'},
                {'item': 'b'},
              ]),
            );
            Future<void> serializable(int mine) async {
              await DB.statement(
                'SET TRANSACTION ISOLATION LEVEL SERIALIZABLE',
              );
              await DB.table('orders').get();
              await DB.table('orders').where('id', mine).update({'item': 'c'});
            }

            var tries = 0;
            Object? lost;
            around = (route) async {
              try {
                return await DB.transaction(() async {
                  if (++tries > 1) {
                    throw StateError('of the application');
                  }
                  await serializable(1);
                  // Beside it, and committed first: one of the two has to go.
                  await apps.last.run(
                    () => DB.transaction(() => serializable(2)),
                  );
                  return route();
                }, attempts: fails ? 3 : 1);
              } on Object catch (error) {
                lost = error;
                rethrow;
              }
            };
            final response = await send(apps.first);
            expect(runs, 0);
            expect((response.status, tries), fails ? (500, 2) : (503, 1));
            expect(response.headers.has('retry-after'), !fails);
            expect(lost, fails ? isStateError : isNot(isA<QueryException>()));
            around = (route) => DB.transaction(route);
            expect(((await send(apps.first)).status, runs), (201, 1));
          },
        );
      }
    } else {
      // PostgreSQL would lose the savepoint alone.
      test('a transaction lost before the route began: a 503 too, though what '
          'lost it was caught', () async {
        final apps = [await boot(), await boot()];
        final (:updated, :undone) = await holdLocks(apps);
        var caught = 0;
        around = (route) => DB.transaction(() async {
          await DB.table('orders').where('id', 1).update({'item': 'z'});
          updated.complete();
          try {
            await DB.transaction(
              () => DB.table('cache_locks').insert({
                'key': 'another',
                'owner': 'me',
                'expiration': 1,
              }),
            );
          } on QueryException {
            caught++;
          }
          return route();
        });
        final response = await send(apps.first);
        await undone;
        expect(caught, 1);
        expect((response.status, runs), (503, 0));
        expect(response.headers.has('retry-after'), isTrue);
        around = (route) => DB.transaction(route);
        expect(((await send(apps.first)).status, runs), (201, 1));
      });

      test(
        'a next try that fails for itself before the route is a 500',
        () async {
          final apps = [await boot(), await boot()];
          final (:updated, :undone) = await holdLocks(apps);
          var tries = 0;
          around = (route) => DB.transaction(() async {
            if (++tries > 1) {
              throw StateError('of the application');
            }
            await DB.table('orders').where('id', 1).update({'item': 'z'});
            updated.complete();
            return route();
          }, attempts: 3);
          final response = await send(apps.first);
          await undone;
          expect((response.status, tries, runs), (500, 2, 0));
          expect(response.headers.has('retry-after'), isFalse);
        },
      );
    }

    test('a server that goes away within the transaction: a 503', () async {
      final proxy = await server.proxy();
      final app = await boot(proxy: proxy);
      Object? lost;
      around = (route) async {
        try {
          return await DB.transaction(() async {
            await DB.table('orders').count();
            proxy.away();
            return route();
          });
        } on Object catch (error) {
          lost = error;
          rethrow;
        }
      };
      final response = await send(app);
      expect(
        (response.status, runs),
        (503, 0),
        reason: '${lost.runtimeType}: $lost',
      );
      expect(response.headers.has('retry-after'), isTrue);
      proxy.back();
      around = (route) => DB.transaction(route);
      expect(((await send(app)).status, runs), (201, 1));
    });

    test('a refusal gives the key back and leaves nothing', () async {
      final app = await boot();
      answer = () => Response.json(const {}, status: 422);
      expect((await send(app)).status, 422);
      for (final table in ['cache', 'cache_locks']) {
        expect(await app.run(() => DB.table(table).count()), 0, reason: table);
      }
      answer = () => Response.created({'run': runs});
      expect(((await send(app)).status, runs), (201, 2));
      await expectReplay(app, run: 2);
    });

    test('a store that fails refuses', () async {
      final app = await boot();
      around = (route) => DB.transaction(() async {
        await DB.statement('DROP TABLE IF EXISTS locks_away');
        await DB.statement('ALTER TABLE cache_locks RENAME TO locks_away');
        return route();
      });
      final refused = await send(app);
      expect((refused.status, runs), (503, 0));
      expect(refused.headers.has('retry-after'), isTrue);
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('locks_away');
      });
    });

    test('a rollback leaves nothing, and the next one runs', () async {
      final apps = [await boot(), await boot()];
      around = (route) => DB.transaction(() async {
        expect((await route()).status, 201);
        throw const HttpException(500, 'after the route');
      });
      expect((await send(apps.first)).status, 500);
      expect(await orders(apps.first), 0);
      around = (route) => DB.transaction(route);
      expect(((await send(apps.last)).status, runs), (201, 2));
      await expectReplay(apps.first, run: 2);
      expect(await orders(apps.first), 1);
    });

    test('of two requests at once one runs: the other waits for the '
        'transaction, not for the handler alone', () async {
      final apps = [await boot(), await boot()];
      final answered = Completer<void>();
      final end = Completer<void>();
      around = (route) => DB.transaction(() async {
        final response = await route();
        answered.complete();
        await end.future;
        return response;
      });
      final first = send(apps.first);
      await answered.future;
      around = (route) => route();
      final second = send(apps.last);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(runs, 1);
      end.complete();
      expect((await first).status, 201);
      expect((await second).status, anyOf(201, 409));
      expect(runs, 1);
      await expectReplay(apps.last);
      expect(await orders(apps.first), 1);
    });

    test('a handler that outlasts its lock keeps it there too', () async {
      final apps = [
        await boot(lockFor: const Duration(seconds: 2)),
        await boot(lockFor: const Duration(seconds: 2)),
      ];
      final began = Completer<void>();
      answer = () async {
        if (!began.isCompleted) {
          began.complete();
        }
        for (var i = 0; i < 5; i++) {
          await secondOfALock();
        }
        return Response.created({'run': runs});
      };
      Clock.freeze();
      final first = send(apps.first);
      await began.future;
      around = (route) => route();
      final others = [for (var i = 0; i < 5; i++) send(apps.last)];
      expect((await first).status, 201);
      for (final other in others) {
        expect((await other).status, anyOf(201, 409));
      }
      await expectReplay(apps.last);
      expect(await orders(apps.first), 1);
    });

    test('the other one runs when that transaction rolls back', () async {
      final apps = [await boot(), await boot()];
      final answered = Completer<void>();
      final end = Completer<void>();
      around = (route) => DB.transaction(() async {
        await route();
        answered.complete();
        await end.future;
        throw const HttpException(500, 'after the route');
      });
      final first = send(apps.first);
      await answered.future;
      around = (route) => route();
      final second = send(apps.last);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      end.complete();
      expect((await first).status, 500);
      expect(((await second).status, runs), (201, 2));
      await expectReplay(apps.first, run: 2);
      expect(await orders(apps.first), 1);
    });
  });
}

final class _Undo implements Exception {
  const _Undo();
}

final class _Lost implements UnknownCommitException {
  const _Lost();

  @override
  Object get cause => 'the network';
}

/// Has transactions only, and no answer to any COMMIT.
final class _LosingDriver implements DatabaseDriver {
  const _LosingDriver();

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    await body(this);
    throw const _Lost();
  }

  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  bool get isConnected => true;
  @override
  SqlDialect get dialect => SqlDialect.sqlite;
  @override
  String get name => 'losing';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
