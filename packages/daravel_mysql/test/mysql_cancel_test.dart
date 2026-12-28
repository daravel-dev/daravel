@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test` (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// A statement that runs for [seconds].
Future<void> _sleep(num seconds) => DB.select('select sleep($seconds)');

/// The id of the server session the query runs on.
Future<Object?> _session() async =>
    (await DB.select('select connection_id() as id')).single['id'];

/// How many statements of this file the server runs, but for this one.
Future<int> _busy() async =>
    (await DB.select(
          'select count(*) as n from information_schema.processlist where '
          "id <> connection_id() and command <> 'Sleep' and "
          "(info like '%sleep(%' or info like '%cancel_notes%')",
        )).single['n']!
        as int;

/// A job that sleeps in the database, for longer than it may.
final class _Sleeps extends Job {
  const _Sleeps();

  @override
  String get jobName => 'sleeps';

  @override
  Duration get timeout => const Duration(milliseconds: 300);

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) => DB.transaction(() async {
    await _note('job');
    await _sleep(10);
  });
}

Future<void> _note(String body) =>
    DB.table('cancel_notes').insert({'body': body});

/// Passes connections on to the test server, and stops answering or poses
/// as another server when told to.
final class _Proxy {
  _Proxy._(this._listener, this._server);

  static Future<_Proxy> start(Uri server) async {
    final proxy = _Proxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      server,
    );
    proxy._listener.listen(proxy._pass);
    addTearDown(proxy.close);
    return proxy;
  }

  final ServerSocket _listener;
  final Uri _server;
  final List<Socket> _sockets = [];

  /// Nothing passes any more, on open connections and new ones.
  bool silent = false;

  /// The server's identity, given as another one to connections opened
  /// from now on.
  String? disguise;

  /// Whether a client sent `KILL QUERY`.
  bool killed = false;

  /// What the clients sent.
  final StringBuffer sent = StringBuffer();

  int get port => _listener.port;

  Future<void> _pass(Socket client) async {
    final identity = disguise;
    final server = await Socket.connect(_server.host, _server.port);
    _sockets.addAll([client, server]);
    for (final socket in [client, server]) {
      unawaited(socket.done.catchError((Object _) {}));
    }
    client.listen(
      (bytes) {
        final text = latin1.decode(bytes);
        sent.write(text);
        killed |= text.contains('KILL QUERY');
        if (!silent) {
          server.add(bytes);
        }
      },
      onError: (Object _) {},
      onDone: server.destroy,
    );
    server.listen(
      (bytes) {
        if (silent) {
          return;
        }
        client.add(
          identity == null
              ? bytes
              : latin1.encode(
                  latin1
                      .decode(bytes)
                      .replaceAll(identity, 'x' * identity.length),
                ),
        );
      },
      onError: (Object _) {},
      onDone: client.destroy,
    );
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _listener.close();
  }
}

/// Two connections of their own: a transaction, and an ALTER TABLE that waits
/// for it.
final class _Altering {
  _Altering(this._db);

  final MySqlDriver _db;

  /// Runs [body] in a transaction, then waits for the ALTER TABLE.
  Future<void> hold(Future<void> Function(QueryExecutor tx) body) async {
    await _db.transaction(body);
    await _altered;
  }

  late final Future<int> _altered;

  /// Starts the ALTER TABLE; completes when it waits.
  Future<void> alter() async {
    _altered = Zone.root.run(
      () => _db.execute('ALTER TABLE cancel_notes ADD COLUMN extra INT NULL'),
    );
    final watch = Stopwatch()..start();
    while ((await _db.select(
      'SELECT id FROM information_schema.processlist WHERE '
      "state LIKE 'Waiting for table metadata lock%'",
    )).isEmpty) {
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}

Future<_Altering> _altering(String url) async {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  final db = MySqlDriver(
    host: uri.host,
    port: uri.hasPort ? uri.port : 3306,
    database: uri.path.replaceFirst('/', ''),
    username: user.first,
    password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
    maxConnections: 3,
  );
  await db.connect();
  addTearDown(db.close);
  return _Altering(db);
}

/// The MySQL and MariaDB run of `daravel`'s
/// `test/database/postgres_cancel_test.dart`: the statement a request runs
/// at its timeout is stopped with `KILL QUERY` (#845).
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('MySQL', skip: skip, () {
    /// Serves the routes, with a pool of one connection.
    late Application app;

    /// Looks at the server from outside.
    late Application other;

    const short = Duration(milliseconds: 300);

    /// Well under the 10 s the statements sleep, well over a cancel.
    const soon = Duration(milliseconds: 1500);

    Future<Application> start({
      int pool = 1,
      int? port,
      int? queryTimeout,
      String? timeoutMode,
      void Function(Router router)? routes,
    }) async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {
            'APP_ENV': 'testing',
            'QUEUE_CONNECTION': 'sync',
            'HTTP_CANCEL_ON_TIMEOUT': 'enforce',
          })
          .withConfig<DatabaseConfig>(
            (_) => DatabaseConfig(
              defaultConnection: 'mysql',
              connections: {
                'mysql': ConnectionConfig(
                  driver: 'mysql',
                  // A [_Proxy] listens here, wherever the server is.
                  host: port == null ? uri.host : '127.0.0.1',
                  port: port ?? uri.port,
                  database: uri.pathSegments.first,
                  username: Uri.decodeComponent(user.first),
                  password: Uri.decodeComponent(user.last),
                  options: {
                    'pool': pool,
                    'query_timeout': ?queryTimeout,
                    'statement_timeout_mode': ?timeoutMode,
                  },
                ),
              },
            ),
          )
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withLogLevel(LogLevel.emergency)
          .withJobs([JobDefinition('sleeps', (_) => const _Sleeps())])
          .withRouting(apiPrefix: '', api: routes ?? (_) {})
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return app;
    }

    setUp(() async {
      other = await start(pool: 2);
      // Not a tearDown: that runs after the shutdown, which refuses it.
      addTearDown(
        () => other.run(
          () async => (await Schema.builder()).dropIfExists('cancel_notes'),
        ),
      );
      await other.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('cancel_notes');
        await schema.create('cancel_notes', (table) {
          table.id();
          table.string('body');
        });
      });
    });

    Future<List<Object?>> notes() => other.run(
      () async => [
        for (final row in await DB.table('cancel_notes').orderBy('id').get())
          row['body'],
      ],
    );

    Future<int> status(String path) async =>
        (await app.handle(Request.fake(path: path))).status;

    AppMetrics metrics() => app.container.make<AppMetrics>();
    int overruns() => metrics().overrun.count(const {'mode': 'enforce'});

    Future<void> within(
      Duration limit,
      FutureOr<bool> Function() condition,
    ) async {
      final waited = Stopwatch()..start();
      while (!await condition()) {
        if (waited.elapsed > limit) {
          fail('not within $limit');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    /// The server's own name for itself.
    Future<String> identity() => other.run(() async {
      for (final name in ['server_uuid', 'server_uid']) {
        try {
          return (await DB.select('select @@$name as s')).single['s']!
              as String;
        } on QueryException {
          // The other of MySQL and MariaDB.
        }
      }
      fail('a server without an identity');
    });

    /// The price of closing a connection instead of a KILL: the server runs
    /// its statement to the end.
    Future<void> soonIdle() => within(
      const Duration(seconds: 5),
      () => other.run(() async => await _busy() == 0),
    );

    test('a query is stopped on the server, and its connection serves the '
        'next request', () async {
      Object? met;
      app = await start(
        routes: (router) {
          router
              .get('/sleep', (_) async {
                try {
                  return await _sleep(10);
                } on Object catch (error) {
                  met = error;
                  rethrow;
                }
              })
              .timeout(short);
          router
              .get(
                '/sleep-in-transaction',
                (_) => DB.transaction(() async {
                  await _note('first');
                  await _sleep(10);
                  return null;
                }),
              )
              .timeout(short);
          // The second waits for its turn on the connection.
          router
              .get(
                '/sleep-together',
                (_) => DB.transaction(
                  () => Future.wait([_sleep(10), _sleep(10), _note('last')]),
                ),
              )
              .timeout(short);
          // The second nested transaction waits for the first to end.
          router
              .get(
                '/sleep-nested',
                (_) => DB.transaction(
                  () => Future.wait([
                    DB.transaction(() async {
                      await _note('nested');
                      await _sleep(10);
                    }),
                    DB.transaction(() => _note('waits')),
                  ]),
                ),
              )
              .timeout(short);
          // Found by the sweep, up to a second later than the statement's
          // own limit: the answer comes with the statement's end.
          router
              .get('/sleep-long', (_) => _sleep(10))
              .timeout(const Duration(seconds: 2));
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      Future<Object?> session() async =>
          (await app.handle(Request.fake(path: '/session'))).bodyText();
      final before = await session();
      var ended = 0;
      for (final path in [
        '/sleep',
        '/sleep-in-transaction',
        '/sleep-together',
        '/sleep-nested',
        '/sleep-long',
      ]) {
        final watch = Stopwatch()..start();
        expect(await status(path), 503);
        expect(
          watch.elapsed,
          lessThan(
            path == '/sleep-long' ? const Duration(milliseconds: 2900) : soon,
          ),
        );
        ended++;
        await within(soon, () => overruns() == ended);
        expect(await other.run(_busy), 0, reason: path);
        expect(await session(), before, reason: 'the connection was kept');
      }
      expect(await notes(), isEmpty);
      // Not a QueryException, which a handler may catch and go on from.
      expect(met, isA<OperationCancelledException>());
      num timeouts(String waitingOn) => metrics().timeouts.value({
        'mode': 'enforce',
        'waiting_on': waitingOn,
      });
      expect([timeouts('query'), timeouts('handler')], [5, 0]);
    });

    test('what a request leaves running when it has answered in time has no '
        'limit of the request any more', () async {
      final left = <Future<Object?>>[];
      final sleep = List.filled(2, 0.9);
      app = await start(
        pool: 2,
        routes: (router) {
          router
              .get('/leaves', (_) async {
                // As text and prepared: both are with the server before the
                // answer is.
                left
                  ..add(
                    DB.statement(
                      "INSERT INTO cancel_notes (body) SELECT 'text' FROM DUAL "
                      'WHERE SLEEP(${sleep[0]}) = 0',
                    ),
                  )
                  ..add(
                    DB.statement(
                      "INSERT INTO cancel_notes (body) SELECT 'bound' FROM DUAL "
                      'WHERE SLEEP(?) = 0',
                      [sleep[1]],
                    ),
                  );
                await Future<void>.delayed(const Duration(milliseconds: 100));
                return 'answered';
              })
              .timeout(const Duration(milliseconds: 400));
        },
      );
      expect(await status('/leaves'), 200);
      await Future.wait(left);
      expect(await notes(), unorderedEquals(['text', 'bound']));
      expect(overruns(), 0);
    });

    for (final timeout in [null, 1]) {
      test('and not while it still waits to be prepared either, '
          'query timeout: $timeout', () async {
        // A text without bindings is prepared first, which waits for the lock
        // that the ALTER TABLE wants.
        late Future<Object?> left;
        app = await start(
          queryTimeout: timeout,
          routes: (router) {
            router
                .get('/leaves', (_) async {
                  left = DB
                      .statement("UPDATE cancel_notes SET body = 'changed'")
                      .then<Object?>(
                        (_) => null,
                        onError: (Object error) => error,
                      );
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                  return 'answered';
                })
                .timeout(const Duration(milliseconds: 400));
          },
        );
        final altering = await _altering(_url!);
        await altering.hold((tx) async {
          await tx.execute("INSERT INTO cancel_notes (body) VALUES ('kept')");
          await altering.alter();
          expect(await status('/leaves'), 200);
          await Future<void>.delayed(
            Duration(milliseconds: timeout == null ? 700 : 1300),
          );
        });
        if (timeout == null) {
          expect(await left, isNull);
          expect(await notes(), ['changed']);
        } else {
          expect(
            await left,
            isA<QueryException>().having(
              (error) => error.previous,
              'previous',
              isA<StatementTimeoutException>(),
            ),
          );
          expect(await notes(), ['kept']);
        }
      });
    }

    for (final mode in ['client', 'server']) {
      test('and the query timeout still ends it, no earlier and no later: '
          '$mode', () async {
        late Future<Object?> left;
        app = await start(
          queryTimeout: 1,
          timeoutMode: mode,
          routes: (router) {
            router
                .get('/leaves', (_) async {
                  // Caught here: an error does not leave the request's zone.
                  left = _sleep(10).then<Object?>(
                    (_) => null,
                    onError: (Object error) => error,
                  );
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                  return 'answered';
                })
                .timeout(const Duration(milliseconds: 400));
          },
        );
        final watch = Stopwatch()..start();
        expect(await status('/leaves'), 200);
        // MySQL's own limit makes SLEEP return early, without an error.
        expect(await left, mode == 'client' ? isA<QueryException>() : anything);
        expect(watch.elapsedMilliseconds, inInclusiveRange(900, 2500));
        expect(await other.run(_busy), 0);
      });
    }

    test('a wait for a row lock ends, and does not write once the row is '
        'free', () async {
      app = await start(
        routes: (router) {
          router
              .get(
                '/update',
                (_) => DB.table('cancel_notes').update({'body': 'changed'}),
              )
              .timeout(short);
        },
      );
      await other.run(() async {
        await _note('kept');
        await DB.transaction(() async {
          await DB.table('cancel_notes').lockForUpdate().get();
          expect(await status('/update'), 503);
          await within(soon, () => overruns() == 1);
        });
      });
      expect(await notes(), ['kept']);
    });

    test(
      'the cancel never hits the next statement on the connection',
      () async {
        app = await start(
          routes: (router) {
            router
                .get('/a', (_) => _sleep(10))
                .timeout(const Duration(milliseconds: 25));
            router
                .get(
                  '/a-in-transaction',
                  (_) => DB.transaction(() async {
                    await _note('a');
                    await _sleep(10);
                    return null;
                  }),
                )
                .timeout(const Duration(milliseconds: 25));
            // Ends at about the moment it is cancelled.
            router
                .get('/a-ending', (_) => _sleep(0.024))
                .timeout(const Duration(milliseconds: 25));
            router.get(
              '/b',
              (_) => DB.transaction(() async {
                await _sleep(0.002);
                await _note('b');
                return 'done';
              }),
            );
          },
        );
        const rounds = 200;
        for (var i = 0; i < rounds; i++) {
          final first = status(['/a', '/a-in-transaction', '/a-ending'][i % 3]);
          // Queued behind it, for the one connection.
          await Future<void>.delayed(const Duration(milliseconds: 5));
          final second = status('/b');
          final answer = await first;
          expect(answer, i % 3 == 2 ? anyOf(200, 503) : 503);
          expect(await second, 200, reason: 'round $i');
        }
        final written = await notes();
        expect(written, hasLength(rounds));
        expect(written, everyElement('b'));
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test('a statement that waits for a table lock is stopped too', () async {
      app = await start(
        routes: (router) {
          router
              .get(
                '/bound',
                (_) => DB.table('cancel_notes').where('body', 'x').get(),
              )
              .timeout(short);
          router
              .get(
                '/bound-in-transaction',
                (_) => DB.transaction(
                  () => DB.table('cancel_notes').where('body', 'y').get(),
                ),
              )
              .timeout(short);
          router
              .get('/text', (_) => DB.select('select * from cancel_notes'))
              .timeout(short);
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      expect(await status('/session'), 200);
      await other.run(
        () => DB.transaction(() async {
          await DB.unprepared('lock tables cancel_notes write');
          try {
            var ended = 0;
            for (final path in ['/bound', '/bound-in-transaction', '/text']) {
              expect(await status(path), 503);
              ended++;
              await within(soon, () => overruns() == ended);
              // The one connection is free.
              expect(await status('/session').timeout(soon), 200);
            }
          } finally {
            await DB.unprepared('unlock tables');
          }
        }),
      );
      expect(await status('/bound'), 200);
    });

    test('a server that stops answering keeps the connection for a few '
        'seconds more, not for ever', () async {
      final proxy = await _Proxy.start(Uri.parse(_url!));
      app = await start(
        port: proxy.port,
        routes: (router) {
          router
              .get(
                '/bound',
                (_) => DB.table('cancel_notes').where('body', 'x').get(),
              )
              .timeout(short);
          router.get('/text', (_) => DB.select('select 1 as n')).timeout(short);
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      // Both are prepared first, one to bind and one to check.
      for (final (ended, path) in ['/bound', '/text'].indexed) {
        expect(await status('/session'), 200);
        proxy.silent = true;
        expect(await status(path), 503);
        await within(const Duration(seconds: 8), () => overruns() == ended + 1);
        proxy.silent = false;
      }
      expect(await status('/session').timeout(soon), 200);
    });

    test('a write in a transaction ends at the timeout also when that is '
        'later than DB_QUERY_TIMEOUT, which MySQL has for a SELECT '
        'only', () async {
      app = await start(
        queryTimeout: 1,
        routes: (router) {
          router
              .get(
                '/update',
                (_) => DB.transaction(
                  () => DB.statement(
                    "update cancel_notes set body = if(sleep(8), 'a', 'b')",
                  ),
                ),
              )
              .timeout(const Duration(milliseconds: 1800));
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      await other.run(() => _note('kept'));
      // MariaDB stops it itself, before.
      expect(await status('/update'), anyOf(500, 503));
      expect(await status('/session').timeout(const Duration(seconds: 3)), 200);
      expect(await notes(), ['kept']);
      expect(await other.run(_busy), 0);
    });

    test('a number that names another session of the same server by now is '
        'not killed', () async {
      final proxy = await _Proxy.start(Uri.parse(_url!));
      app = await start(
        port: proxy.port,
        routes: (router) {
          router.get('/sleep', (_) => _sleep(1)).timeout(short);
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      final id = jsonDecode(
        await (await app.handle(Request.fake(path: '/session'))).bodyText(),
      ) as Map<String, Object?>;
      final tag = await other.run(() async {
        try {
          return (await DB.select(
            'select attr_value as v from '
            'performance_schema.session_account_connect_attrs where '
            "processlist_id = ? and attr_name = 'daravel_tag'",
            [id['id']],
          )).firstOrNull?['v'];
        } on QueryException {
          return null;
        }
      });
      if (tag == null) {
        markTestSkipped('the server does not show connection attributes');
        return;
      }
      proxy.disguise = '$tag';
      expect(await status('/sleep'), 503);
      await within(soon, () => overruns() == 1);
      expect(proxy.killed, isFalse);
      await within(soon, () => other.run(() async => await _busy() == 0));
    });

    test('a statement whose turn comes after the timeout is not even '
        'prepared', () async {
      final proxy = await _Proxy.start(Uri.parse(_url!));
      app = await start(
        port: proxy.port,
        routes: (router) {
          router
              .get(
                '/together',
                (_) => DB.transaction(
                  () => Future.wait([
                    // Bound, so prepared and run in one turn.
                    DB.select('select sleep(?)', [10]),
                    _note('too late'),
                    DB.select("select 'too late as text'"),
                  ]),
                ),
              )
              .timeout(short);
        },
      );
      expect(await status('/together'), 503);
      await within(soon, () => overruns() == 1);
      expect('${proxy.sent}', contains('sleep(?)'));
      expect('${proxy.sent}', isNot(contains('cancel_notes')));
      expect('${proxy.sent}', isNot(contains('too late')));
    });

    // The timeout of the connection sends the same KILL as a cancel.
    for (final timeout in [null, const Duration(seconds: 20)]) {
      test('DB_QUERY_TIMEOUT in client mode does not kill on another server '
          'behind the same address (request timeout: $timeout)', () async {
        final proxy = await _Proxy.start(Uri.parse(_url!));
        app = await start(
          port: proxy.port,
          queryTimeout: 1,
          timeoutMode: 'client',
          routes: (router) {
            final sleep = router.get('/sleep', (_) => _sleep(3));
            if (timeout != null) {
              sleep.timeout(timeout);
            }
            router.get('/session', (_) async => {'id': await _session()});
          },
        );
        expect(await status('/session'), 200);
        proxy.disguise = await identity();
        expect(await status('/sleep'), 500);
        expect(proxy.killed, isFalse);
        expect(await status('/session').timeout(soon), 200);

        // Of that other server now, and then of the first again.
        proxy.disguise = null;
        expect(await status('/sleep'), 500);
        expect(proxy.killed, isFalse);
        expect(await status('/sleep'), 500);
        expect(proxy.killed, isTrue);
        await soonIdle();
      });
    }

    test('the cancel does not reach another server behind the same address: '
        'the connection is closed instead', () async {
      final proxy = await _Proxy.start(Uri.parse(_url!));
      app = await start(
        port: proxy.port,
        routes: (router) {
          router.get('/sleep', (_) => _sleep(3)).timeout(short);
          router.get('/session', (_) async => {'id': await _session()});
        },
      );
      expect(await status('/session'), 200);
      proxy.disguise = await identity();
      expect(await status('/sleep'), 503);
      await within(soon, () => overruns() == 1);
      expect(proxy.killed, isFalse);
      expect(await status('/session').timeout(soon), 200);

      // The next connection is of that other server, and the one after it
      // of the first again, whose KILL arrives where it should.
      proxy.disguise = null;
      for (var ended = 2; ended <= 3; ended++) {
        expect(proxy.killed, isFalse);
        expect(await status('/sleep'), 503);
        await within(soon, () => overruns() == ended);
      }
      expect(proxy.killed, isTrue);
      await soonIdle();
    });

    test('a request cancelled while it waits for a connection runs nothing '
        'once it gets one', () async {
      final release = Completer<void>(), held = Completer<void>();
      app = await start(
        routes: (router) {
          router.get(
            '/hold',
            (_) => DB.transaction(() async {
              await _sleep(0);
              held.complete();
              await release.future;
              return 'done';
            }),
          );
          router.get('/insert', (_) => _note('late')).timeout(short);
          router
              .get('/transaction', (_) => DB.transaction(() => _note('late')))
              .timeout(short);
        },
      );
      final sql = <String>[];
      final begun = <Object>[];
      final hold = status('/hold');
      await held.future.timeout(const Duration(seconds: 10));
      final (stopQueries, stopTransactions) = await app.run(
        () async => (
          DB.listen((event) => sql.add(event.sql)),
          DB.listenTransactions(begun.add),
        ),
      );
      expect(await Future.wait([status('/insert'), status('/transaction')]), [
        503,
        503,
      ]);
      release.complete();
      expect(await hold, 200);
      await within(soon, () => overruns() == 2);
      expect(sql, isEmpty);
      expect(begun, everyElement(isA<DbTransactionCommitted>()));
      stopQueries();
      stopTransactions();
      expect(await notes(), isEmpty);
      expect(await other.run(_busy), 0);
      expect(await app.run(() => DB.table('cancel_notes').count()), 0);
    });

    test('work given up already runs nothing on a connection that is free, '
        'and gives it back', () async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      final driver = MySqlDriver(
        host: uri.host,
        port: uri.port,
        database: uri.pathSegments.first,
        username: Uri.decodeComponent(user.first),
        password: Uri.decodeComponent(user.last),
        maxConnections: 1,
        metrics: MetricsRegistry(),
      );
      await driver.connect();
      addTearDown(driver.close);
      Future<Object?> id() async =>
          (await driver.select('select connection_id() as id')).single['id'];
      final before = await id();
      final token = CancellationToken()..cancel('gone');
      for (final work in <Future<Object?> Function()>[
        () => driver.select('select sleep(9)'),
        () => driver.execute('select sleep(9)'),
        () => driver.transaction((_) async => fail('begun')),
      ]) {
        await expectLater(
          token.run(work).timeout(soon),
          throwsA(isA<OperationCancelledException>()),
        );
        // The caller hears of it just before the pool has it back.
        await Future<void>.delayed(Duration.zero);
        expect(driver.inFlight, 0);
        expect(driver.poolUsage()!.idle, 1);
      }
      expect(await id(), before);
    });

    test('the row is there exactly when transaction() returned, wherever '
        'the deadline falls', () async {
      final random = Random(845);
      var committed = 0;
      var running = 0;
      // How long a round sleeps, in ms, give or take 4: more after one that has
      // committed and less after one that has not. So about half of them do, on
      // a quick machine and on a busy one, and most end near the deadline. (Not
      // by the status: a round may commit and then be too late with its note.)
      var aim = 8;
      app = await start(
        routes: (router) {
          router
              .get('/write/{i}', (request) async {
                final i = request.routeParams['i']!;
                running++;
                var isCommitted = false;
                try {
                  await DB.transaction(() async {
                    await _note(i);
                    await _sleep(max(0, aim - 4 + random.nextInt(9)) / 1000);
                    await App.make<DatabaseManager>().afterCommit(
                      () => _note('callback $i'),
                    );
                  });
                  committed++;
                  isCommitted = true;
                  // Kept from the request, which is cancelled by now, or soon.
                  await CancellationToken.uncancellable(
                    () => _note('returned $i'),
                  );
                  return 'done';
                } finally {
                  aim = max(0, aim + (isCommitted ? 1 : -1));
                  running--;
                }
              })
              .timeout(const Duration(milliseconds: 20));
        },
      );
      const rounds = 200;
      for (var i = 0; i < rounds; i++) {
        await status('/write/$i');
      }
      // A handler goes on behind its 503, for as long as the server needs: one
      // that writes slowly for a moment has the last thirty still at work.
      await within(const Duration(seconds: 30), () => running == 0);
      final there = (await notes()).toSet();
      for (var i = 0; i < rounds; i++) {
        final row = there.contains('$i');
        expect(there.contains('callback $i'), row, reason: 'callback of $i');
        expect(there.contains('returned $i'), row, reason: 'return of $i');
      }
      expect(committed, inExclusiveRange(5, rounds - 5), reason: 'both');
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('what follows the answer has no limit of the request: a stream, '
        'work left running and an after-commit callback', () async {
      final left = Completer<void>();
      app = await start(
        routes: (router) {
          router
              .get(
                '/stream',
                (_) => Response.sse(() async* {
                  await _sleep(0.6);
                  await _note('stream');
                  yield 'sent';
                }(), heartbeat: null),
              )
              .timeout(short);
          router
              .get('/left', (_) {
                // Its query starts after the answer: one it is already in
                // keeps the time of the request.
                left.complete(
                  Future<void>.delayed(const Duration(milliseconds: 50))
                      .then((_) => _sleep(0.6))
                      .then((_) => _note('left')),
                );
                return 'done';
              })
              .timeout(short);
          router
              .get(
                '/committed',
                (_) => DB.transaction(() async {
                  await _note('committed');
                  await App.make<DatabaseManager>().afterCommit(() async {
                    await _sleep(0.6);
                    await _note('callback');
                  });
                  return null;
                }),
              )
              .timeout(short);
        },
      );
      final stream = await app.handle(Request.fake(path: '/stream'));
      expect(await stream.bodyText(), contains('sent'));
      expect(await status('/left'), 200);
      await left.future;
      expect(await status('/committed'), 503);
      await within(soon, () => overruns() == 1);
      expect(await notes(), ['stream', 'left', 'committed', 'callback']);
    });

    test("a job past its timeout has its query stopped, and fails as timed "
        'out', () async {
      app = await start();
      await app.run(() async {
        final failed = <JobFailed>[];
        Event.listen<JobFailed>(failed.add);
        final watch = Stopwatch()..start();
        await Queue.push(const _Sleeps());
        expect(watch.elapsed, lessThan(soon));
        expect(failed.single.error, isA<TimeoutExceededException>());
        // The one connection is free: this waits for it.
        expect(await DB.table('cancel_notes').count(), 0);
        expect(watch.elapsed, lessThan(soon));
      });
      expect(await other.run(_busy), 0);
    });
  });
}
