import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Adds [handler] to the application's logger once it is booted.
final class _SpyProvider extends ServiceProvider {
  const _SpyProvider(this.handler);

  final MemoryHandler handler;

  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// A unique job whose transaction waits for [_hold] half-way.
final class _Slow extends Job {
  const _Slow();

  @override
  String get jobName => 'slow';

  @override
  String? get uniqueId => 'slow';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) => DB.transaction(() async {
    await _note('job');
    _isAtWork = true;
    await _hold.future;
    await _note('job, late');
  });
}

/// Writes a row once it has answered.
final class _Audit implements TerminableMiddleware {
  const _Audit();

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  Future<void> terminate(Request request, Response response) =>
      _note('audit ${response.status}');
}

/// A query that its driver stops the moment the time of its work is up.
final class _StoppedAtTimeout implements QueryExecutor {
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    while (CancellationToken.current!.remaining! > Duration.zero) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    throw const FormatException('canceling statement due to user request');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What the slow part of every route waits for. Released only at the end of
/// a test: what happens before that happened without it.
late Completer<void> _hold;

/// Whether a [_Slow] has come to wait for it.
late bool _isAtWork;

Future<void> _note(String body) => DB.table('notes').insert({'body': body});

/// `HTTP_CANCEL_ON_TIMEOUT=enforce`: the work of a request past its timeout
/// is cancelled (#845).
void main() {
  late Application app;
  late MemoryHandler log;

  /// What the late parts of the handlers met, in order.
  late List<Object?> late_;

  Future<Application> boot(
    void Function(Router router) routes, {
    String mode = 'enforce',
    void Function(ExceptionHandler exceptions)? exceptions,
  }) async {
    final app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_cancel_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'CACHE_STORE': 'database',
              'QUEUE_UNIQUE_LOCK_STORE': 'database',
              'QUEUE_CONNECTION': 'sync',
              'LOG_CHANNEL': 'null',
              'HTTP_CANCEL_ON_TIMEOUT': mode,
            })
            .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
            .withProviders([_SpyProvider(log)])
            .withJobs([JobDefinition('slow', (_) => const _Slow())])
            .withExceptions(exceptions ?? (_) {})
            .withRouting(apiPrefix: '', api: routes)
            .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(() {
      if (!_hold.isCompleted) {
        _hold.complete();
      }
    });
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.statement('create table notes (body text)');
    });
    return app;
  }

  setUp(() {
    _hold = Completer<void>();
    _isAtWork = false;
    log = MemoryHandler();
    late_ = [];
  });

  Future<Response> get(String path) =>
      app.handle(Request.fake(path: path, id: 'req-1'));

  Future<void> waitFor(FutureOr<bool> Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// What the database holds, asked from outside the request: this waits
  /// for as long as a transaction has the connection.
  Future<List<Object?>> notes() => app
      .run(
        () async => [
          for (final row in await DB.table('notes').get()) row['body'],
        ],
      )
      .timeout(const Duration(milliseconds: 500));

  Future<int> locks() => app.run(() => DB.table('cache_locks').count());

  AppMetrics metrics() => app.container.make<AppMetrics>();
  int overruns() => metrics().overrun.count(const {'mode': 'enforce'});
  double timeouts(String waitingOn) =>
      metrics().timeouts.value({'mode': 'enforce', 'waiting_on': waitingOn});

  /// Records what [step] throws, or null.
  Future<void> attempt(Future<Object?> Function() step) async {
    try {
      await step();
      late_.add(null);
    } on Object catch (error) {
      late_.add(error);
    }
  }

  final cancelled = isA<OperationCancelledException>().having(
    (e) => '${e.reason}',
    'reason',
    startsWith('the request ran past its timeout'),
  );

  const short = Duration(milliseconds: 100);

  test('a transaction between two queries rolls back at once, and the body '
      'left behind can neither write nor begin another', () async {
    app = await boot((router) {
      router
          .get(
            '/transaction',
            (_) => DB.transaction(() async {
              await _note('first');
              await _hold.future;
              await attempt(() => _note('second'));
              await attempt(() => DB.transaction(() => _note('nested')));
              await attempt(() => DB.transaction(() => _note('again')));
              return null;
            }),
          )
          .timeout(short);
    });
    expect((await get('/transaction')).status, 503);
    expect(await notes(), isEmpty, reason: 'the connection is free');
    expect(timeouts('transaction'), 1);
    expect(overruns(), 1);
    final record = log.matching(LogLevel.warning, 'timed out').single;
    expect(
      record.message,
      contains('its work was cancelled: waiting on transaction [sqlite]'),
    );
    expect(
      log.matching(LogLevel.warning, 'after its timeout'),
      isEmpty,
      reason: 'it ended promptly',
    );

    _hold.complete();
    await waitFor(() => late_.length == 3);
    expect(late_, everyElement(cancelled));
    expect(await notes(), isEmpty);
  });

  test('a savepoint goes with the transaction around it', () async {
    app = await boot((router) {
      router
          .get(
            '/nested',
            (_) => DB.transaction(() async {
              await _note('outer');
              await attempt(
                () => DB.transaction(() async {
                  await _note('inner');
                  await _hold.future;
                  return null;
                }),
              );
              await attempt(() => _note('after'));
              return null;
            }),
          )
          .timeout(short);
    });
    expect((await get('/nested')).status, 503);
    expect(await notes(), isEmpty);
    await waitFor(() => late_.length == 2);
    expect(late_, everyElement(cancelled));
    expect(await notes(), isEmpty);
  });

  test('the next query of a handler that waited on something else does not '
      'run; what ran before stays', () async {
    app = await boot((router) {
      router
          .get('/handler', (_) async {
            await _note('before');
            await _hold.future;
            await attempt(() => _note('after'));
            return null;
          })
          .timeout(short);
    });
    expect((await get('/handler')).status, 503);
    expect(timeouts('handler'), 1);
    expect(overruns(), 0, reason: 'nothing stops a plain future');
    _hold.complete();
    await waitFor(() => overruns() == 1);
    expect(late_, [cancelled]);
    expect(await notes(), ['before']);
  });

  test('a query or a transaction that waited behind a transaction of '
      'somebody else does not run when that has ended', () async {
    app = await boot((router) {
      router.get('/insert', (_) => attempt(() => _note('late'))).timeout(short);
      router
          .get(
            '/begin',
            (_) => attempt(() => DB.transaction(() => _note('late'))),
          )
          .timeout(short);
    });
    final begun = <Object>[];
    await app.run(() async {
      await DB.transaction(() async {
        DB.listenTransactions(begun.add);
        final answers = await Future.wait([
          for (final path in ['/insert', '/begin'])
            Zone.root.run(() => get(path)),
        ]);
        expect(answers.map((answer) => answer.status), [503, 503]);
        expect(timeouts('query'), 1);
        expect(timeouts('transaction'), 1);
        begun.clear();
      });
    });
    await waitFor(() => late_.length == 2);
    expect(late_, everyElement(cancelled));
    expect(begun, [isA<DbTransactionCommitted>()], reason: 'the other one');
    expect(await notes(), isEmpty);
  });

  test('a query that the driver stops at the timeout, before the request is '
      'looked at, is what it waited for', () async {
    app = await boot((router) {
      // Timeouts from 2 seconds on share a timer. This one sets it out of step.
      router
          .get('/other', (_) => _hold.future)
          .timeout(const Duration(seconds: 9));
      router
          .get(
            '/query',
            (_) => QueryExceptionExecutor(
              _StoppedAtTimeout(),
              'fake',
              null,
            ).select('SELECT 1'),
          )
          .timeout(const Duration(seconds: 2));
    });
    final other = get('/other');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect((await get('/query')).status, 503);
    expect([timeouts('query'), timeouts('handler')], [1, 0]);
    _hold.complete();
    await other;
  });

  test('a handler that cancels its own work has not timed out', () async {
    app = await boot((router) {
      router
          .get('/gives-up', (request) async {
            request.cancellation.cancel('no longer needed');
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return 'done';
          })
          .timeout(const Duration(seconds: 5));
    });
    final answer = await get('/gives-up');
    expect(answer.status, 200);
    expect(await answer.bodyText(), 'done');
    expect(timeouts('handler'), 0);
  });

  test('a wait for a lock ends, and a held one is given back', () async {
    app = await boot((router) {
      router
          .get(
            '/lock',
            (_) => attempt(
              () => Cache.lock('reports').block(
                const Duration(seconds: 10),
                () => late_.add('held'),
                interval: const Duration(milliseconds: 5),
              ),
            ),
          )
          .timeout(short);
      router
          .get(
            '/holder',
            (_) => attempt(
              () => Cache.lock('mine', ttl: const Duration(hours: 1)).block(
                const Duration(seconds: 1),
                () => DB.transaction(() => _hold.future),
              ),
            ),
          )
          .timeout(short);
    });
    await app.run(() => Cache.lock('reports').acquire());
    expect((await get('/lock')).status, 503);
    await waitFor(() => late_.length == 1);
    expect(late_, [cancelled]);
    expect(await locks(), 1, reason: 'the one of the test');

    expect((await get('/holder')).status, 503);
    await waitFor(() async => await locks() == 1);
    expect(late_, [cancelled, cancelled]);
  });

  test(
    'after-commit callbacks finish: the transaction has committed',
    () async {
      app = await boot((router) {
        router
            .get('/after-commit', (_) async {
              await DB.transaction(() async {
                await _note('committed');
                await App.make<DatabaseManager>().afterCommit(() async {
                  await _hold.future;
                  await _note('callback');
                });
              });
              await attempt(() => _note('next step'));
              return null;
            })
            .timeout(short);
      });
      expect((await get('/after-commit')).status, 503);
      expect(timeouts('after_commit'), 1);
      _hold.complete();
      await waitFor(() => late_.isNotEmpty);
      expect(await notes(), ['committed', 'callback']);
      expect(late_, [cancelled]);
    },
  );

  test('a job of the sync queue rolls back, is recorded as failed, and its '
      'unique lock is free', () async {
    // As long as this machine needs until the job is at work.
    for (var limit = short; !_isAtWork; limit *= 4) {
      expect(limit, lessThan(const Duration(seconds: 30)));
      app = await boot((router) {
        router.get('/job', (_) => Queue.push(const _Slow())).timeout(limit);
      });
      expect((await get('/job')).status, 503);
    }
    expect(timeouts('sync_job'), 1);
    await waitFor(() => overruns() == 1);
    expect(await notes(), isEmpty);
    // With `sync` as the default connection the failed jobs stay in memory.
    final failed = await app.container
        .make<QueueManager>()
        .processor
        .failedJobs
        .all();
    expect(failed.single.exception, contains('the request ran past its'));
    expect(await locks(), 0);
  });

  test('a unique job dispatched in the transaction that rolls back can be '
      'dispatched again', () async {
    app = await boot((router) {
      router
          .get(
            '/dispatch',
            (_) => DB.transaction(() async {
              await Queue.push(const _Slow());
              await _hold.future;
              return null;
            }),
          )
          .timeout(short);
    });
    expect((await get('/dispatch')).status, 503);
    await waitFor(() => overruns() == 1);
    expect(await locks(), 0);
    _hold.complete();
    await app.run(() => Queue.push(const _Slow()));
    expect(await notes(), ['job', 'job, late']);
  });

  test('a handler that answers all the same is not heard, and its cancel '
      'is no error', () async {
    app = await boot((router) {
      router
          .get('/caught', (_) async {
            await attempt(() => DB.transaction(() => _hold.future));
            return 'all is well';
          })
          .timeout(short);
      router
          .get('/thrown', (_) => DB.transaction(() => _hold.future))
          .timeout(short);
    });
    for (final (i, path) in ['/caught', '/thrown'].indexed) {
      final response = await get(path);
      expect(response.status, 503);
      expect(await response.bodyText(), isNot(contains('well')));
      await waitFor(() => overruns() == i + 1);
    }
    expect(late_, [cancelled]);
    // The 503 of each is, as it always was.
    expect(log.matching(LogLevel.error).map((record) => record.error), [
      isA<ServiceUnavailableHttpException>(),
      isA<ServiceUnavailableHttpException>(),
    ]);
  });

  test('another error of cancelled work is still reported, by a reporter '
      'that needs a query', () async {
    app = await boot(
      (router) {
        router
            .get('/fails', (_) async {
              await _hold.future;
              throw StateError('a bug');
            })
            .timeout(short);
      },
      exceptions: (exceptions) => exceptions.report<StateError>(
        (error, stackTrace, request) => _note('reported: ${error.message}'),
      ),
    );
    expect((await get('/fails')).status, 503);
    _hold.complete();
    await waitFor(() => overruns() == 1);
    expect(await notes(), ['reported: a bug']);
  });

  // The transaction has ended for its caller by then: nobody waits for what
  // its body still throws.
  for (final nested in [false, true]) {
    test('another error of a transaction left behind is reported, the '
        'cancel itself is not (nested: $nested)', () async {
      Future<Object?> fails() => DB.transaction(() async {
        await _note('first');
        await _hold.future;
        throw StateError('a bug');
      });
      Future<Object?> goesOn() => DB.transaction(() async {
        await _note('first');
        await _hold.future;
        await _note('second');
        return null;
      });
      app = await boot((router) {
        for (final (path, body) in [('/fails', fails), ('/goes-on', goesOn)]) {
          router
              .get(
                path,
                (_) => nested
                    ? DB.transaction(() async {
                        await _note('outer');
                        return body();
                      })
                    : body(),
              )
              .timeout(short);
        }
      });
      for (final path in ['/goes-on', '/fails']) {
        expect((await get(path)).status, 503);
      }
      log.records.clear();
      _hold.complete();
      await waitFor(() => log.matching(LogLevel.error).isNotEmpty);
      await pumpEventQueue();
      final record = log.matching(LogLevel.error).single;
      expect('${record.error}', contains('a bug'));
      expect(record.message, contains('transaction'));
      expect(record.stackTrace, isNotNull);
      expect(await notes(), isEmpty);
    });
  }

  test("request.cancellation tells the handler's own loop", () async {
    app = await boot((router) {
      router
          .get('/loop', (request) async {
            expect(request.cancellation, same(CancellationToken.current));
            var turns = 0;
            while (!request.cancellation.isCancelled) {
              turns++;
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            late_.add(turns > 1);
            return null;
          })
          .timeout(short);
    });
    expect((await get('/loop')).status, 503);
    await waitFor(() => late_.isNotEmpty);
    expect(late_, [true]);
  });

  test(
    'the sweep of long timeouts cancels too, each request its own',
    () async {
      app = await boot((router) {
        router
            .get(
              '/long',
              (request) => attempt(
                () => request.cancellation.whenCancelled.then(
                  (_) => _note('late'),
                ),
              ),
            )
            .timeout(const Duration(seconds: 2));
        router
            .get('/longer', (request) async {
              await Future<void>.delayed(const Duration(milliseconds: 3200));
              await _note('longer');
              return 'done';
            })
            .timeout(const Duration(seconds: 10));
      });
      final longer = get('/longer');
      final answers = await Future.wait([get('/long'), get('/long')]);
      expect(answers.map((answer) => answer.status), [503, 503]);
      await waitFor(() => late_.length == 2);
      expect(late_, everyElement(cancelled));
      expect((await longer).status, 200);
      expect(await notes(), ['longer']);
    },
  );

  for (final mode in ['observe', 'enforce']) {
    test('$mode: a stream runs queries long after the timeout of the '
        'handler that returned it, and so does a timer', () async {
      app = await boot((router) {
        router
            .get('/sse', (_) {
              Timer(
                const Duration(milliseconds: 200),
                () => unawaited(attempt(() => _note('timer'))),
              );
              return Response.sse(() async* {
                await Future<void>.delayed(const Duration(milliseconds: 300));
                await _note('stream');
                yield 'sent';
              }(), heartbeat: null);
            })
            .timeout(short);
      }, mode: mode);
      final response = await get('/sse');
      expect(await response.bodyText(), contains('sent'));
      expect(await notes(), ['timer', 'stream']);
      expect(late_, [null]);
      expect(log.matching(LogLevel.warning, 'time'), isEmpty);
    });

    test('$mode: terminate() and deferred callbacks of a request that '
        'timed out run their queries', () async {
      app = await boot((router) {
        router
            .get('/audited', (request) async {
              request.defer(() => _note('deferred'));
              await _hold.future;
              return null;
            })
            .middleware([const _Audit()])
            .timeout(short);
      }, mode: mode);
      await app.run(() async {
        final request = Request.fake(path: '/audited');
        final response = await app.kernel.handle(request);
        expect(response.status, 503);
        await app.kernel.terminate(request, response);
      });
      expect(await notes(), ['audit 503', 'deferred']);
    });
  }

  test('observe: work that holds up the isolate past its timeout, and waits '
      'only then, is a 503', () async {
    app = await boot((router) {
      router
          .get('/busy', (_) async {
            final clock = Stopwatch()..start();
            while (clock.elapsedMilliseconds < 2100) {}
            await Future<void>.delayed(const Duration(milliseconds: 200));
            return 'late';
          })
          .timeout(const Duration(seconds: 2));
    }, mode: 'observe');
    expect((await get('/busy')).status, 503);
  });

  test('observe never cancels', () async {
    app = await boot((router) {
      router
          .get('/observed', (request) async {
            expect(CancellationToken.current, isNull);
            await _hold.future;
            late_.add(request.cancellation.isCancelled);
            await attempt(() => _note('late'));
            return null;
          })
          .timeout(short);
    }, mode: 'observe');
    expect((await get('/observed')).status, 503);
    _hold.complete();
    await waitFor(() => late_.length == 2);
    expect(late_, [false, null]);
    expect(await notes(), ['late']);
  });

  test(
    'a cancel at any moment around the commit: the row is there exactly '
    'when transaction() returned, and exactly then its callback ran',
    () async {
      app = await boot((_) {});
      final random = Random(845);
      var committed = 0;
      await app.run(() async {
        for (var i = 0; i < 500; i++) {
          final token = CancellationToken();
          var called = false;
          var returned = false;
          // From before the first query to after the callbacks.
          final turns = random.nextInt(60);
          unawaited(() async {
            for (var turn = 0; turn < turns; turn++) {
              await Future<void>.value();
            }
            token.cancel();
          }());
          try {
            await token.run(
              () => DB.transaction(() async {
                await _note('$i');
                await App.make<DatabaseManager>().afterCommit(() async {
                  called = true;
                });
              }),
            );
            returned = true;
            committed++;
          } on OperationCancelledException {
            // Rolled back.
          }
          final there = await DB.table('notes').where('body', '$i').exists();
          expect((there, called), (returned, returned), reason: 'after $turns');
          expect(token.listenerCount, 0);
        }
      });
      expect(committed, inExclusiveRange(20, 480), reason: 'both happened');
    },
  );
}
