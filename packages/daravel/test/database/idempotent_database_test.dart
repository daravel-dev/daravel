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
    build: (builder) => builder.withRouting(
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
        'expiration': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3,
      }),
    );
    answer = () async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return Response.created({'run': runs});
    };
    final refused = await send(apps.last);
    expect((refused.status, runs), (409, 1));
    expect(refused.headers['retry-after'], '1');
    await Future<void>.delayed(const Duration(milliseconds: 3100));
    await race(apps);
    expect(await orders(apps.first), 2);
  });

  test('a handler that outlasts its lock keeps it', () async {
    final apps = [
      await boot(lockFor: const Duration(seconds: 2)),
      await boot(lockFor: const Duration(seconds: 2)),
    ];
    answer = () async {
      await Future<void>.delayed(const Duration(seconds: 5));
      return Response.created({'run': runs});
    };
    final first = send(apps.first);
    final statuses = <int>[];
    for (var i = 0; i < 9; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      statuses.add((await send(apps.last)).status);
    }
    expect(statuses, everyElement(409));
    expect((await first).status, 201);
    await expectReplay(apps.last);
  });

  for (final (zone, env) in [
    ('the usual time zone', const <String, String>{}),
    if (server.otherZone.isNotEmpty) ('another time zone', server.otherZone),
  ]) {
    test('an answer is kept for its time and no longer, in $zone', () async {
      final app = await boot(ttl: const Duration(seconds: 3), env: env);
      expect((await send(app)).status, 201);
      await expectReplay(app);
      // `cache:prune-expired` leaves it alone.
      Future<int> prune() => app.run(
        () => (Cache.store().store as PrunableCacheStore).pruneExpired(),
      );
      expect(await prune(), 0);
      await expectReplay(app);
      await Future<void>.delayed(const Duration(milliseconds: 4100));
      final again = await send(app);
      expect((again.status, replayed(again), runs), (201, false, 2));
      await expectReplay(app, run: 2);
      await Future<void>.delayed(const Duration(milliseconds: 4100));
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
      expect(response.headers['retry-after'], '1');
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

    test('of many requests at once one runs there too', () async {
      final apps = [await boot(), await boot()];
      // As a middleware that finds the user or the tenant first.
      around = (route) => DB.transaction(() async {
        await DB.table('orders').where('id', 1).first();
        return route();
      });
      for (var i = 1; i <= 40; i++) {
        final answers = await Future.wait([
          for (var j = 0; j < 8; j++)
            Future<void>.delayed(Duration(milliseconds: 2 * j))
                .then((_) => send(apps[j % 2], key: 'order-$i')),
        ]);
        expect(runs, i);
        for (final a in answers) {
          // A 503 where the database gave the transaction up (a deadlock).
          expect(a.status, anyOf(201, 409, 503), reason: '${a.exception}');
          if (a.status != 201) {
            expect(a.headers.has('retry-after'), isTrue);
          }
        }
        expect(replayed(await send(apps.first, key: 'order-$i')), isTrue);
      }
      expect(await orders(apps.first), 40);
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

    test('a store that fails refuses, also when the transaction is lost with '
        'it', () async {
      final app = await boot();
      around = (route) => DB.transaction(() async {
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
        await Future<void>.delayed(const Duration(seconds: 5));
        return Response.created({'run': runs});
      };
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
