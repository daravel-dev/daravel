import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_values.dart';
import 'package:test/test.dart';

/// A unique job that does nothing: its lock lives until it has run.
final class _Only extends Job {
  const _Only();

  @override
  String get jobName => 'only';

  @override
  String? get uniqueId => 'one';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A debounced job.
final class _Settle extends Job {
  const _Settle();

  @override
  String get jobName => 'settle';

  @override
  Duration? get debounceFor => const Duration(milliseconds: 1);

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => _log.add('settled');
}

/// Runs [_work], unique and without overlapping.
final class _Works extends Job {
  const _Works();

  @override
  String get jobName => 'works';

  @override
  String? get uniqueId => 'works';

  @override
  Duration get timeout => const Duration(milliseconds: 100);

  @override
  List<JobMiddleware> get middleware => const [
    WithoutOverlapping('works', expiresAfter: Duration(hours: 1)),
  ];

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) => _work(ctx);
}

/// Runs [_work] without overlapping, and holds no unique lock.
final class _Alone extends Job {
  const _Alone();

  @override
  String get jobName => 'alone';

  @override
  List<JobMiddleware> get middleware => const [
    WithoutOverlapping('alone', expiresAfter: Duration(hours: 1)),
  ];

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) => _work(ctx);
}

/// A store that says under which token a lock is taken.
final class _TokenStore implements CacheStore {
  final List<CancellationToken?> taken = [];

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    taken.add(CancellationToken.current);
    return true;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

late Future<void> Function(JobContext ctx) _work;
late List<String> _log;

/// Work whose [CancellationToken] is cancelled starts no further query, and
/// what it must still do (give a lock back, undo, finish what others wait
/// for) is not stopped by that (#845, item E and its shields).
///
/// The locks are rows of the database, so that giving one back is itself a
/// query.
void main() {
  late Application app;

  setUp(() async {
    _log = [];
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_cancelled_')
                  .path,
            )
            .withEnv(const {
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'CACHE_STORE': 'database',
              'QUEUE_UNIQUE_LOCK_STORE': 'database',
              'QUEUE_CONNECTION': 'database',
              'LOG_CHANNEL': 'null',
            })
            .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
            .withJobs([
              JobDefinition('only', (_) => const _Only()),
              JobDefinition('settle', (_) => const _Settle()),
              JobDefinition('works', (_) => const _Works()),
              JobDefinition('alone', (_) => const _Alone()),
            ])
            .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.statement('create table notes (body text)');
    });
  });

  DatabaseManager db() => app.container.make<DatabaseManager>();

  Future<void> note(String body) => DB.table('notes').insert({'body': body});

  Future<List<Object?>> notes() async => [
    for (final row in await DB.table('notes').get()) row['body'],
  ];

  Future<void> work() =>
      QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true, tries: 1));

  Future<int> locks() => DB.table('cache_locks').count();

  final cancelled = throwsA(isA<OperationCancelledException>());

  /// Cancels [token] as soon as a statement holding [sql] has run.
  void cancelAfter(CancellationToken token, String sql) {
    late final void Function() stop;
    stop = DB.listen((event) {
      if (event.sql.toLowerCase().contains(sql)) {
        stop();
        token.cancel('seen $sql');
      }
    });
  }

  group('a query', () {
    test(
      'of cancelled work does not reach the database',
      () => app.run(() async {
        final seen = <String>[];
        final stop = DB.listen((event) => seen.add(event.sql));
        final token = CancellationToken()..cancel('given up');
        await token.run(() async {
          await expectLater(note('late'), cancelled);
          await expectLater(DB.table('notes').get(), cancelled);
          await expectLater(DB.unprepared('delete from notes'), cancelled);
          await expectLater(DB.select('select 1'), cancelled);
        });
        stop();
        expect(seen, isEmpty);
        expect(await notes(), isEmpty);
      }),
    );

    test(
      'of a cancelled transaction throws the cancel, not a '
      'QueryException, also when the body goes on',
      () => app.run(() async {
        final token = CancellationToken();
        await expectLater(
          token.run(
            () => DB.transaction(() async {
              await note('first');
              token.cancel('given up');
              await expectLater(note('second'), cancelled);
              await expectLater(DB.transaction(() => note('third')), cancelled);
            }),
          ),
          cancelled,
        );
        expect(await notes(), isEmpty);
      }),
    );

    test(
      'a transaction leaves nothing on the token, however it ends',
      () => app.run(() async {
        final token = CancellationToken();
        await token.run(() async {
          await DB.transaction(() => note('kept'));
          await expectLater(
            DB.transaction<void>(() => throw StateError('no')),
            throwsStateError,
          );
          await expectLater(
            DB.transaction(
              () => Completer<void>().future,
              timeout: const Duration(milliseconds: 10),
            ),
            throwsA(isA<TransactionTimeoutException>()),
          );
        });
        expect(token.listenerCount, 0);
      }),
    );

    test(
      'a transaction of cancelled work does not begin',
      () => app.run(() async {
        final events = <Object>[];
        final stop = DB.listenTransactions(events.add);
        final token = CancellationToken()..cancel();
        await expectLater(
          token.run(() => DB.transaction(() => note('x'))),
          cancelled,
        );
        stop();
        expect(events, isEmpty);

        // Nor does a savepoint, and the transaction around it goes on.
        await DB.transaction(() async {
          final stop = DB.listenTransactions(events.add);
          await expectLater(
            token.run(() => DB.transaction(() => note('x'))),
            cancelled,
          );
          stop();
          await note('around');
        });
        expect(events, isEmpty);
        expect(await notes(), ['around']);
      }),
    );
  });

  group('what cancelled work must still do', () {
    test(
      'rollback callbacks run their queries',
      () => app.run(() async {
        final token = CancellationToken();
        await expectLater(
          token.run(
            () => DB.transaction(() async {
              db().afterRollback(() => note('undone'));
              token.cancel();
            }),
          ),
          cancelled,
        );
        expect(await notes(), ['undone']);
      }),
    );

    test(
      'after-commit callbacks run their queries: the commit '
      'happened',
      () => app.run(() async {
        final token = CancellationToken();
        await token.run(
          () => DB.transaction(() async {
            await note('committed');
            await db().afterCommit(() async {
              token.cancel();
              await note('first callback');
            });
            await db().afterCommit(() => note('second callback'));
          }),
        );
        expect(await notes(), [
          'committed',
          'first callback',
          'second callback',
        ]);
      }),
    );

    test(
      'a savepoint that is cancelled leaves the transaction around it '
      'usable by work that is not',
      () => app.run(() async {
        await DB.transaction(() async {
          await note('outer');
          final token = CancellationToken();
          await expectLater(
            token.run(
              () => DB.transaction(() async {
                await note('inner');
                token.cancel();
              }),
            ),
            cancelled,
          );
          await note('after');
        });
        expect(await notes(), ['outer', 'after']);
      }),
    );

    test(
      'Lock.block and Lock.get give their lock back',
      () => app.run(() async {
        for (final hold
            in <Future<void> Function(Lock, Future<void> Function())>[
              (lock, body) => lock.block(const Duration(seconds: 5), body),
              (lock, body) async => expect(await lock.get(body), isTrue),
              (lock, body) async {
                expect(await lock.acquire(), isTrue);
                try {
                  await body();
                } finally {
                  await lock.release();
                }
              },
            ]) {
          final token = CancellationToken();
          await expectLater(
            token.run(
              () => hold(
                Cache.lock('reports', ttl: const Duration(hours: 1)),
                () async {
                  expect(await CancellationToken.uncancellable(locks), 1);
                  token.cancel();
                  await note('late');
                },
              ),
            ),
            cancelled,
          );
          expect(await locks(), 0);
        }
      }),
    );

    test('a store takes a lock whole', () async {
      final store = _TokenStore();
      final lock = Lock(store, 'whole');
      final token = CancellationToken();
      expect(await token.run(lock.acquire), isTrue);
      token.cancel();
      await expectLater(token.run(lock.acquire), cancelled);
      expect(store.taken, [null]);
    });

    test(
      'a lock taken as the work is cancelled is given back',
      () => app.run(() async {
        final token = CancellationToken();
        cancelAfter(token, 'cache_locks');
        await expectLater(
          token.run(
            () => Cache.lock(
              'reports',
              ttl: const Duration(hours: 1),
            ).block(const Duration(seconds: 5), () => fail('it was cancelled')),
          ),
          cancelled,
        );
        expect(await locks(), 0);
      }),
    );

    test(
      'Cache.remember computes and stores its value: others may wait '
      'for it',
      () => app.run(() async {
        final token = CancellationToken();
        Future<String> slow() =>
            Cache.remember('slow', const Duration(hours: 1), () async {
              token.cancel();
              await note('computing');
              return 'made';
            });
        expect(await token.run(slow), 'made');
        expect(await Cache.get<String>('slow'), 'made');
        expect(await locks(), 0);
        expect(await notes(), ['computing']);
      }),
    );

    test(
      'a background refresh that Cache.flexible started goes on',
      () => app.run(() async {
        const window = (Duration(milliseconds: 1), Duration(hours: 1));
        await Cache.flexible('page', window, () => 'old');
        await Future<void>.delayed(const Duration(milliseconds: 5));
        final token = CancellationToken();
        final refreshed = Completer<void>();
        final value = await token.run(
          () => Cache.flexible('page', window, () async {
            token.cancel();
            await note('refreshing');
            refreshed.complete();
            return 'new';
          }),
        );
        expect(value, 'old');
        await refreshed.future.timeout(const Duration(seconds: 5));
        for (var i = 0; i < 100 && await locks() > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(await locks(), 0);
        expect(await notes(), ['refreshing']);
      }),
    );
  });

  group('others that wait for what cancelled work started', () {
    test(
      'a SharedResult is computed to its end',
      () => app.run(() async {
        final token = CancellationToken();
        late final SharedResult<int> shared;
        token.run(() {
          shared = SharedResult(() async {
            token.cancel();
            await note('shared');
            return DB.table('notes').count();
          });
        });
        expect(await shared.value, 1);
      }),
    );

    test(
      'a table whose column types cancelled work was the first to read '
      'is still read',
      () => app.run(() async {
        final token = CancellationToken();
        cancelAfter(token, 'notes');
        final first = token.run(
          () => ColumnValueTypes.of(db(), null, 'notes', 'body'),
        );
        final second = ColumnValueTypes.of(db(), null, 'notes', 'body');
        expect(await second, isNotNull);
        await first;
      }),
    );
  });

  group('a dispatch', () {
    test(
      'whose transaction is cancelled gives the unique lock back',
      () => app.run(() async {
        final token = CancellationToken();
        await expectLater(
          token.run(
            () => DB.transaction(() async {
              await Queue.dispatch(const _Only()).afterCommit();
              token.cancel();
            }),
          ),
          cancelled,
        );
        expect(await locks(), 0);
        expect(await Queue.push(const _Only()), isNotNull);
      }),
    );

    test(
      'in the body of a cancelled transaction throws, as a query does',
      () => app.run(() async {
        final token = CancellationToken();
        // Looked at outside: the transaction does not wait for its body.
        final met = <Future<Object?>>[];
        final left = Completer<void>();
        await expectLater(
          token.run(
            () => DB.transaction(() async {
              await note('first');
              token.cancel();
              for (final job in const [_Only(), _Alone()]) {
                met.add(
                  Queue.manager
                      .push(job, afterCommit: true)
                      .then<Object?>((_) => null, onError: (Object e) => e),
                );
              }
              await Future.wait(met);
              left.complete();
            }),
          ),
          cancelled,
        );
        await left.future;
        expect(
          await Future.wait(met),
          everyElement(isA<OperationCancelledException>()),
        );
        expect(await locks(), 0);
      }),
    );

    // Only the locks are queries here, as with a queue on Redis.
    test(
      'cancelled while it takes its unique lock is not pushed to a queue '
      'outside the database',
      () => app.run(() async {
        final token = CancellationToken();
        cancelAfter(token, 'cache');
        await expectLater(
          token.run(
            () => Queue.manager.push(const _Only(), connection: 'memory'),
          ),
          cancelled,
        );
        expect(await Queue.manager.connection('memory').size('default'), 0);
        expect(await locks(), 0);
        expect(await DB.table('cache').count(), 0);
      }),
    );

    test(
      'of a failed job, cancelled once it is queued, takes it off the '
      'failed jobs',
      () => app.run(() async {
        _work = (_) => throw StateError('failed');
        await Queue.push(const _Works());
        await work();
        final failed = (await Queue.manager.processor.failedJobs.all()).single;
        final token = CancellationToken();
        cancelAfter(token, 'insert into "jobs"');
        await token.run(() => Queue.manager.retryFailed(failed.id));
        expect(token.isCancelled, isTrue);
        expect(await Queue.manager.connection().size('default'), 1);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      }),
    );

    test(
      'of all failed jobs, cancelled after the first, leaves the others '
      'failed',
      () => app.run(() async {
        final failed = Queue.manager.processor.failedJobs;
        for (final name in ['a', 'b']) {
          await failed.log(
            connection: 'memory',
            queue: 'default',
            payload: JobPayload.forJob(const _Alone()).encode(),
            exception: name,
          );
        }
        final token = CancellationToken();
        await expectLater(
          token.run(
            () => Queue.manager.retryAllFailed(
              onRetried: (_) => token.cancel('timeout'),
            ),
          ),
          cancelled,
        );
        expect(await Queue.manager.connection('memory').size('default'), 1);
        expect(await failed.all(), hasLength(1));
      }),
    );

    test(
      'late, after its transaction has committed, is pushed',
      () => app.run(() async {
        final token = CancellationToken();
        final resume = Completer<void>();
        late Future<void> late_;
        await token.run(
          () => DB.transaction(() async {
            late_ = resume.future.then(
              (_) => Queue.manager.push(const _Only(), afterCommit: true),
            );
          }),
        );
        token.cancel();
        resume.complete();
        await late_;
        expect(await DB.table('jobs').count(), 1);
      }),
    );

    test(
      'cancelled while it takes its lock does not keep it',
      () => app.run(() async {
        final token = CancellationToken();
        cancelAfter(token, 'cache_locks');
        await expectLater(
          token.run(() => Queue.push(const _Only())),
          cancelled,
        );
        expect(await DB.table('jobs').count(), 0);
        expect(await locks(), 0);
        expect(await Queue.push(const _Only()), isNotNull);
      }),
    );

    // A worker that reaches the job queued before drops it once the new
    // dispatch owns the key: without the new job, neither would run.
    for (final connection in ['database', 'memory']) {
      test(
        'cancelled once it owns the debounce key is queued ($connection)',
        () => app.run(() async {
          Future<Object?> push() =>
              Queue.manager.push(const _Settle(), connection: connection);
          await push();
          final token = CancellationToken();
          cancelAfter(token, 'insert into "cache"');
          expect(await token.run(push), isNotNull);
          expect(token.isCancelled, isTrue);
          expect(await Queue.manager.connection(connection).size('default'), 2);
          await expectLater(token.run(push), cancelled);
          expect(await Queue.manager.connection(connection).size('default'), 2);
        }),
      );
    }

    test(
      'that is already cancelled takes no lock',
      () => app.run(() async {
        final token = CancellationToken()..cancel();
        await expectLater(
          token.run(() => Queue.push(const _Only())),
          cancelled,
        );
        expect(await locks(), 0);
      }),
    );
  });

  group('a job', () {
    test(
      'past its timeout has its transaction rolled back then, not when the '
      'body ends',
      () => app.run(() async {
        final gate = Completer<void>();
        _work = (_) => DB.transaction(() async {
          await note('in the job');
          await gate.future;
        });
        await Queue.push(const _Works());
        // SQLite: the worker could not even release the job before.
        await work().timeout(const Duration(seconds: 2));
        expect(await notes(), isEmpty);
        gate.complete();
      }),
    );

    test(
      'past its timeout runs no further query, and keeps its overlap lock '
      'while it runs',
      () => app.run(() async {
        final gate = Completer<void>();
        final late_ = Completer<Object?>();
        _work = (ctx) async {
          await gate.future;
          try {
            await note('late');
            late_.complete(null);
          } on Object catch (error) {
            late_.complete(error);
          }
        };
        await Queue.push(const _Works());
        await work();
        expect(await locks(), 1);
        gate.complete();
        expect(await late_.future, isA<OperationCancelledException>());
        expect(await notes(), isEmpty);
      }),
    );
  });

  group('a job of the sync queue in cancelled work', () {
    Future<void> dispatched(CancellationToken token) =>
        token.run(() => Queue.push(const _Works(), connection: 'sync'));

    test(
      'is cancelled with it: its transaction rolls back, it is recorded '
      'as failed, and its locks are free',
      () => app.run(() async {
        final token = CancellationToken();
        Object? thrown;
        _work = (ctx) async {
          expect(ctx.cancelled, isFalse);
          try {
            await DB.transaction(() async {
              await note('in the job');
              token.cancel('the request timed out');
              expect(ctx.cancelled, isTrue);
              await note('later');
            });
          } on Object catch (error) {
            thrown = error;
            rethrow;
          }
        };
        await dispatched(token);
        expect(
          thrown,
          isA<OperationCancelledException>().having(
            (e) => e.reason,
            'reason',
            'the request timed out',
          ),
        );
        expect(await notes(), isEmpty);
        final failed = await DB.table('failed_jobs').get();
        expect(failed, hasLength(1));
        expect(
          '${failed.single['exception']}',
          contains('the request timed out'),
        );
        expect(await locks(), 0, reason: 'the unique and the overlap lock');
      }),
    );

    test(
      'does not start when the work is already cancelled',
      () => app.run(() async {
        _work = (_) async => _log.add('ran');
        final token = CancellationToken()..cancel();
        await expectLater(dispatched(token), cancelled);
        expect(_log, isEmpty);
        expect(await locks(), 0);
        expect(await DB.table('failed_jobs').count(), 0);
      }),
    );

    test(
      'is refused even when it takes no lock at its dispatch',
      () => app.run(() async {
        _work = (_) async => _log.add('ran');
        final token = CancellationToken()..cancel();
        await expectLater(
          token.run(() => Queue.push(const _Alone(), connection: 'sync')),
          cancelled,
        );
        expect(_log, isEmpty);
        expect(await DB.table('failed_jobs').count(), 0);
      }),
    );

    test(
      'cancelled as it takes its unique lock does not start',
      () => app.run(() async {
        _work = (_) async => _log.add('ran');
        final token = CancellationToken();
        cancelAfter(token, 'cache_locks');
        await expectLater(dispatched(token), cancelled);
        expect(_log, isEmpty);
        expect(await locks(), 0);
        expect(await DB.table('failed_jobs').count(), 0);
      }),
    );

    test(
      'cancelled between its two overlap locks keeps neither',
      () => app.run(() async {
        _work = (_) async {
          _log.add('ran');
          await note('late');
        };
        final token = CancellationToken();
        cancelAfter(token, 'cache_locks');
        await token.run(() => Queue.push(const _Alone(), connection: 'sync'));
        expect(_log, ['ran']);
        expect(await notes(), isEmpty);
        expect(await locks(), 0);
      }),
    );

    test(
      'leaves nothing on the token once it ended',
      () => app.run(() async {
        _work = (_) async {};
        final token = CancellationToken();
        await dispatched(token);
        await dispatched(token);
        expect(token.listenerCount, 0);
      }),
    );

    test(
      'past its own timeout does not cancel the work around it',
      () => app.run(() async {
        final gate = Completer<void>();
        _work = (_) => gate.future;
        final token = CancellationToken();
        await dispatched(token);
        expect(token.isCancelled, isFalse);
        gate.complete();
        expect(await DB.table('failed_jobs').count(), 1);
      }),
    );
  });
}
