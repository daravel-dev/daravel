@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`; skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

/// A statement that runs for [seconds].
Future<void> _sleep(num seconds) => DB.select('select pg_sleep($seconds)');

/// The id of the server session the query runs on.
Future<Object?> _session() async =>
    (await DB.select('select pg_backend_pid() as id')).single['id'];

/// How many of [_app]'s other sessions run a statement or hold a
/// transaction open.
Future<int> _busy() async =>
    (await DB.select(
          "select count(*) as n from pg_stat_activity where application_name like "
          "'$_app%' and pid <> pg_backend_pid() and state <> 'idle'",
        )).single['n']!
        as int;

const _app = 'daravel_cancel_test';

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

/// `HTTP_CANCEL_ON_TIMEOUT=enforce` on a real server: the statement a
/// request runs at its timeout is stopped there, and its connection serves
/// the next request (#845). The MySQL and MariaDB run is `daravel_mysql`'s
/// `test/mysql_cancel_test.dart`.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;
  group('PostgreSQL', skip: skip, () {
    /// Serves the routes, with a pool of one connection.
    late Application app;

    /// Looks at the server from outside.
    late Application other;

    const short = Duration(milliseconds: 300);

    /// Well under the 10 s the statements sleep, well over a cancel.
    const soon = Duration(milliseconds: 1500);

    Future<Application> start({
      int pool = 1,
      String name = _app,
      Duration queryTimeout = const Duration(seconds: 30),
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
              defaultConnection: 'pgsql',
              connections: {
                'pgsql': ConnectionConfig(
                  driver: 'pgsql',
                  host: uri.host,
                  port: uri.port,
                  database: uri.pathSegments.first,
                  username: Uri.decodeComponent(user.first),
                  password: Uri.decodeComponent(user.last),
                ),
              },
            ),
          )
          // For its application name, which _busy looks for.
          .withDatabaseDriver(
            'pgsql',
            (connection, config) => PostgresDriver(
              name: connection,
              host: config.host!,
              port: config.port!,
              database: config.database,
              username: config.username,
              password: config.password,
              maxConnections: pool,
              queryTimeout: queryTimeout,
              applicationName: name,
            ),
          )
          .withLogLevel(LogLevel.emergency)
          .withJobs([JobDefinition('sleeps', (_) => const _Sleeps())])
          .withRouting(apiPrefix: '', api: routes ?? (_) {})
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return app;
    }

    setUp(() async {
      other = await start(name: 'daravel_cancel_other', pool: 2);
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

    // DB_QUERY_TIMEOUT does not hold for a script, so the time a request has
    // left does, also when that is longer.
    test(
      'a script is stopped at a timeout later than DB_QUERY_TIMEOUT',
      () async {
        app = await start(
          queryTimeout: const Duration(seconds: 1),
          routes: (router) {
            router
                .get('/script', (_) async {
                  await DB.unprepared('select 1; select pg_sleep(8)');
                  return null;
                })
                .timeout(const Duration(milliseconds: 1800));
            router.get('/session', (_) async => {'id': await _session()});
          },
        );
        expect(await status('/script'), 503);
        await within(soon, () => overruns() == 1);
        expect(await other.run(_busy), 0);
        // On another connection: the package closes this one.
        expect(await status('/session').timeout(soon), 200);
      },
    );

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

    // The insert and its NOTIFY are two statements: with the job in the
    // table, a dispatch that throws would be made again by its caller.
    test('a dispatch cancelled right after its row is written is a dispatch '
        'all the same', () async {
      app = await start();
      await app.run(() async {
        final schema = await Schema.builder();
        Future<void> dropped() async {
          for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
            await schema.dropIfExists(table);
          }
        }

        await dropped();
        await const CreateJobsTable().up(schema);
        final token = CancellationToken();
        final stop = DB.listen((event) {
          if (event.sql.toLowerCase().contains('insert into "jobs"')) {
            token.cancel('timeout');
          }
        });
        final id = await token.run(
          () => Queue.manager.push(const _Sleeps(), connection: 'database'),
        );
        stop();
        expect(token.isCancelled, isTrue);
        expect(await DB.table('jobs').pluck('id'), [id]);
        await dropped();
      });
    });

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
                left.complete(_sleep(0.6).then((_) => _note('left')));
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
