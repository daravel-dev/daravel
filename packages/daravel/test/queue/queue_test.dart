import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> log = <String>[];

final class Greet extends Job {
  const Greet(this.name, {this.failTimes = 0, this.unique});

  factory Greet.fromJson(Map<String, Object?> json) => Greet(
    json['name']! as String,
    failTimes: (json['fail'] as num?)?.toInt() ?? 0,
    unique: json['unique'] as String?,
  );

  final String name;
  final int failTimes;
  final String? unique;

  @override
  String get jobName => 'greet';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => const [
    Duration(seconds: 1),
    Duration(seconds: 5),
  ];

  @override
  String? get uniqueId => unique;

  @override
  List<String> get tags => ['user:$name', 'greetings'];

  @override
  Map<String, Object?> toJson() => {
    'name': name,
    'fail': failTimes,
    'unique': unique,
  };

  @override
  Future<void> handle(JobContext ctx) async {
    log.add('greet:$name:${ctx.attempt}');
    if (ctx.attempt <= failTimes) {
      throw StateError('flaky $name');
    }
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      log.add('failed:$name');
}

final class Slow extends Job {
  const Slow();
  @override
  String get jobName => 'slow';
  @override
  Duration get timeout => const Duration(milliseconds: 50);
  @override
  bool get failOnTimeout => true;
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    log.add(ctx.cancelled ? 'slow:cancelled' : 'slow:done');
  }
}

final class Exclusive extends Job {
  const Exclusive(this.key);
  final String key;
  @override
  String get jobName => 'exclusive';
  @override
  List<JobMiddleware> get middleware => [
    WithoutOverlapping(key, releaseAfter: const Duration(seconds: 30)),
  ];
  @override
  Map<String, Object?> toJson() => {'key': key};
  @override
  Future<void> handle(JobContext ctx) async => log.add('exclusive:$key');
}

final class Controlled extends Job {
  const Controlled(this.action);
  final String action;
  @override
  String get jobName => 'controlled';
  @override
  Map<String, Object?> toJson() => {'action': action};
  @override
  Future<void> handle(JobContext ctx) async {
    switch (action) {
      case 'release':
        ctx.release(const Duration(seconds: 2));
      case 'delete':
        ctx.delete();
      case 'fail':
        ctx.fail(StateError('manual'));
    }
  }
}

/// Takes longer than its timeout and does not fail on it: released for
/// another attempt while its future still runs.
final class Stale extends Job {
  const Stale({required this.drop});
  final bool drop;
  @override
  String get jobName => 'stale';
  @override
  int get tries => 3;
  @override
  bool get deleteWhenMissingModels => drop;
  @override
  Map<String, Object?> toJson() => {'drop': drop};
  @override
  Future<void> handle(JobContext ctx) async {
    throw ModelNotFoundException(r'App\Models\User', const [7]);
  }
}

final class Saved extends Job {
  const Saved(this.value, {this.maxWait});
  final int value;
  final Duration? maxWait;
  @override
  String get jobName => 'saved';
  @override
  Duration? get debounceFor => const Duration(minutes: 1);
  @override
  Duration? get debounceMaxWait => maxWait;
  @override
  String get debounceId => 'doc-1';
  @override
  Map<String, Object?> toJson() => {'value': value};
  @override
  Future<void> handle(JobContext ctx) async => log.add('saved:$value');
}

final class SavedFailing extends Job {
  const SavedFailing();
  @override
  String get jobName => 'saved-failing';
  @override
  Duration? get debounceFor => const Duration(minutes: 1);
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => throw StateError('no');
}

final class SavedUnique extends Job {
  const SavedUnique();
  @override
  String get jobName => 'saved-unique';
  @override
  String? get uniqueId => 'x';
  @override
  Duration? get debounceFor => const Duration(minutes: 1);
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class Lingering extends Job {
  const Lingering({this.retryUntil});
  @override
  final Duration? retryUntil;
  @override
  String get jobName => 'lingering';
  @override
  int get tries => 3;
  @override
  Duration get timeout => const Duration(milliseconds: 20);
  @override
  bool get failOnTimeout => false;
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) =>
      Future<void>.delayed(const Duration(milliseconds: 150));
}

/// Outlives its timeout and a `retry_after` of a second, and counts how many
/// of it run at once.
final class Outlasting extends Job {
  const Outlasting({this.failOnTimeout = false, this.maxExceptions});

  factory Outlasting.fromJson(Map<String, Object?> json) => Outlasting(
    failOnTimeout: json['fail']! as bool,
    maxExceptions: json['exceptions'] as int?,
  );

  static int running = 0;
  static int most = 0;

  @override
  String get jobName => 'outlasting';
  @override
  int get tries => 3;
  @override
  Duration get timeout => const Duration(milliseconds: 20);
  @override
  final bool failOnTimeout;
  @override
  final int? maxExceptions;
  @override
  Map<String, Object?> toJson() => {
    'fail': failOnTimeout,
    'exceptions': maxExceptions,
  };
  @override
  Future<void> handle(JobContext ctx) async {
    running++;
    most = running > most ? running : most;
    await Future<void>.delayed(const Duration(seconds: 4));
    running--;
  }
}

/// Queries once it is told to go on.
final class Querying extends Job {
  const Querying();
  static Completer<void> started = Completer<void>();
  static Completer<void> goOn = Completer<void>();
  @override
  String get jobName => 'querying';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {
    started.complete();
    await goOn.future;
    await DB.table('jobs').get();
  }
}

/// A queue that [releases] a job as the test says and cannot delete one.
final class _ReleaseQueue implements QueueDriver {
  _ReleaseQueue(this.releases);

  final Future<void> Function() releases;

  @override
  String get name => 'releases';

  @override
  Future<void> release(QueuedJob job, Duration delay) => releases();

  @override
  Future<void> delete(QueuedJob job) async => throw StateError('read only');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final List<JobDefinition> definitions = [
  JobDefinition('greet', Greet.fromJson),
  JobDefinition('querying', (_) => const Querying()),
  JobDefinition('lingering', (_) => const Lingering()),
  JobDefinition('outlasting', Outlasting.fromJson),
  JobDefinition('saved', (j) => Saved(j['value']! as int)),
  JobDefinition('saved-failing', (_) => const SavedFailing()),
  JobDefinition('stale', (j) => Stale(drop: j['drop']! as bool)),
  JobDefinition('slow', (_) => const Slow()),
  JobDefinition('exclusive', (j) => Exclusive(j['key']! as String)),
  JobDefinition('controlled', (j) => Controlled(j['action']! as String)),
];

void main() {
  Application? app;

  Future<void> boot(
    String connection, {
    Map<String, String> env = const {},
  }) async {
    log.clear();
    app =
        Application.configure(
              // Its own directory: queue:pause signals live in the file store.
              basePath: Directory.systemTemp
                  .createTempSync('daravel_queue_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': connection,
              ...env,
            })
            .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
            .withJobs(definitions)
            .create();
    await app!.boot();
    await app!.run(() => App.make<Migrator>().run());
  }

  tearDown(() async {
    await app?.shutdown();
    app = null;
  });

  test('payload round-trips with Laravel-shaped keys', () {
    final payload = JobPayload.forJob(
      const Greet('ana', failTimes: 1),
      now: DateTime.utc(2026, 1, 1),
    );
    final json = payload.toJson();
    expect(
      json.keys,
      containsAll([
        'uuid',
        'displayName',
        'job',
        'maxTries',
        'backoff',
        'timeout',
        'data',
      ]),
    );
    expect(json['job'], 'greet');
    expect(json['displayName'], 'Greet');
    expect(json['maxTries'], 3);
    expect(json['backoff'], [1, 5]);
    expect(
      json['pushedAt'],
      DateTime.utc(2026, 1, 1).millisecondsSinceEpoch ~/ 1000,
    );
    final back = JobPayload.decode(payload.encode());
    expect(back.data, {'name': 'ana', 'fail': 1, 'unique': null});
    expect(back.uuid, payload.uuid);
    expect(
      () => JobRegistry().make('nope', const {}),
      throwsA(isA<UnknownJobException>()),
    );
  });

  group('extension hooks (Horizon-style tooling)', () {
    test('job tags are stored in the payload', () {
      final payload = JobPayload.forJob(const Greet('ana'));
      expect(payload.tags, ['user:ana', 'greetings']);
      expect(payload.toJson()['tags'], ['user:ana', 'greetings']);
      expect(JobPayload.decode(payload.encode()).tags, payload.tags);
    });

    for (final connection in ['memory', 'database']) {
      test('oldestWait on $connection', () async {
        await boot(connection);
        await app!.run(() async {
          final driver = Queue.connection();
          expect(await driver.oldestWait('default'), isNull);
          await Queue.push(const Greet('ana'));
          final wait = await driver.oldestWait('default');
          expect(wait, isNotNull);
          expect(wait!.inSeconds, lessThan(5));
          await Queue.later(
            const Duration(hours: 1),
            const Greet('bo'),
            queue: 'later',
          );
          expect(
            await driver.oldestWait('later'),
            isNull,
            reason: 'delayed jobs are not waiting yet',
          );
        });
      });
    }

    test(
      'queue:pause stops every worker taking jobs until continued',
      () async {
        await boot('database');
        await app!.run(() async {
          await Queue.push(const Greet('ana'));
          await Queue.manager.pause('default');
          expect(await Queue.manager.isPaused('default'), isTrue);
          await QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true));
          expect(log, isEmpty);
          expect(await Queue.size(), 1);

          await Queue.manager.resume('default');
          await QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true));
          expect(log, ['greet:ana:1']);
        });
      },
    );

    test('a paused worker takes nothing until resumed', () async {
      await boot('memory');
      await app!.run(() async {
        await Queue.push(const Greet('ana'));
        final worker = QueueWorker(Queue.manager)..pause();
        expect(worker.paused, isTrue);
        final driver = Queue.connection();
        expect(await worker.runNextJob(driver, const WorkerOptions()), isFalse);
        worker.resume();
        expect(await worker.runNextJob(driver, const WorkerOptions()), isTrue);
        expect(log, ['greet:ana:1']);
      });
    });
  });

  group('sharing the jobs table with Laravel', () {
    // Illuminate\Queue\Queue::createObjectPayload (Laravel 12), as stored by
    // `SendWelcomeEmail::dispatch($user)` in a Laravel app.
    final laravelPayload = jsonEncode({
      'uuid': '5f1c7a2e-1e2a-4c1d-9a5e-0d9b3f6c2a11',
      'displayName': r'App\Jobs\SendWelcomeEmail',
      'job': r'Illuminate\Queue\CallQueuedHandler@call',
      'maxTries': null,
      'maxExceptions': null,
      'failOnTimeout': false,
      'backoff': '1,5,10',
      'timeout': null,
      'retryUntil': null,
      'data': {
        'commandName': r'App\Jobs\SendWelcomeEmail',
        'command': r'O:25:"App\Jobs\SendWelcomeEmail":1:{s:4:"user";i:42;}',
        'batchId': null,
      },
      'createdAt': 1792832400,
    });

    test('recognises Laravel payloads and nothing else', () {
      expect(DatabaseQueue.isForeignPayload(laravelPayload), isTrue);
      expect(DatabaseQueue.isForeignPayload('not json'), isTrue);
      expect(
        DatabaseQueue.isForeignPayload(
          JobPayload.forJob(const Greet('ana')).encode(),
        ),
        isFalse,
      );
    });

    test(
      'Laravel jobs are skipped untouched; Daravel jobs behind them run',
      () async {
        await boot('database');
        await app!.run(() async {
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          // Twenty Laravel jobs queued first, on the same queue name.
          for (var i = 0; i < 20; i++) {
            await DB.table('jobs').insert({
              'queue': 'default',
              'payload': laravelPayload,
              'attempts': 0,
              'reserved_at': null,
              'available_at': now,
              'created_at': now,
            });
          }
          await Queue.push(const Greet('ana'));
          await QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true));

          expect(log, ['greet:ana:1'], reason: 'the Daravel job ran');
          final laravel = await DB
              .table('jobs')
              .where('payload', laravelPayload)
              .get();
          expect(laravel, hasLength(20), reason: 'Laravel jobs stay queued');
          expect(
            laravel.every(
              (r) => r['attempts'] == 0 && r['reserved_at'] == null,
            ),
            isTrue,
            reason: 'never reserved, attempts untouched',
          );
          expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
        });
      },
    );
  });

  group('debounce', () {
    tearDown(Clock.restore);

    Future<void> drain() =>
        QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));

    test('only the last of a burst runs, and it waits', () async {
      await boot('memory');
      Clock.fake(DateTime.utc(2026, 11, 1, 8));
      await app!.run(() async {
        await Queue.push(const Saved(1));
        await Queue.push(const Saved(2));
        await Queue.push(const Saved(3));
        await drain();
        expect(log, isEmpty, reason: 'still in the window');
        Clock.travel(const Duration(minutes: 2));
        await drain();
        expect(log, ['saved:3']);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    });

    test('maxWait lets a long burst through', () async {
      await boot('memory');
      Clock.fake(DateTime.utc(2026, 11, 1, 8));
      await app!.run(() async {
        const maxWait = Duration(minutes: 3);
        await Queue.push(const Saved(1, maxWait: maxWait));
        Clock.travel(const Duration(minutes: 4));
        await Queue.push(const Saved(2, maxWait: maxWait));
        await drain();
        expect(log, ['saved:2'], reason: 'no delay past the limit');
      });
    });

    test('on the database driver too', () async {
      await boot('database');
      Clock.fake(DateTime.utc(2026, 11, 1, 8));
      await app!.run(() async {
        await Queue.push(const Saved(1));
        await Queue.push(const Saved(2));
        await drain();
        expect(log, isEmpty);
        Clock.travel(const Duration(minutes: 2));
        await drain();
        expect(log, ['saved:2']);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    });

    test('a job that failed for good keeps none after it waiting', () async {
      await boot('memory');
      Clock.fake(DateTime.utc(2026, 11, 1, 8));
      await app!.run(() async {
        for (var times = 1; times <= 2; times++) {
          await Queue.push(const SavedFailing());
          Clock.travel(const Duration(minutes: 2));
          await drain();
          expect(
            await Queue.manager.processor.failedJobs.all(),
            hasLength(times),
          );
        }
      });
    });

    test('a fake refuses the mistake too', () async {
      await boot('memory');
      await app!.run(() async {
        Queue.fake();
        await expectLater(
          Queue.push(const SavedUnique()),
          throwsA(isA<StateError>()),
        );
      });
    });

    test('a debounced job cannot be unique', () async {
      await boot('memory');
      await app!.run(() async {
        await expectLater(
          Queue.push(const SavedUnique()),
          throwsA(isA<StateError>()),
        );
      });
    });
  });

  test('a missing model drops the job, or fails it at once', () async {
    await boot('sync');
    await app!.run(() async {
      await Queue.push(const Stale(drop: true));
      expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      await Queue.push(const Stale(drop: false));
      expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
    });
  });

  test('sync connection runs jobs inline and records failures', () async {
    await boot('sync');
    await app!.run(() async {
      expect(await Queue.dispatch(const Greet('ana')), isNotNull);
      expect(log, ['greet:ana:1']);
      // Sync jobs get one attempt; a failure goes straight to failed_jobs.
      await Queue.push(const Greet('bo', failTimes: 5));
      expect(log, ['greet:ana:1', 'greet:bo:1', 'failed:bo']);
      final failed = await Queue.manager.processor.failedJobs.all();
      expect(failed.single.queue, 'default');
      expect(failed.single.exception, contains('flaky bo'));
    });
  });

  for (final connection in ['memory', 'database']) {
    test(
      '$connection: worker retries with backoff then fails after tries',
      () async {
        await boot(connection);
        await app!.run(() async {
          final manager = Queue.manager;
          final driver = manager.connection();
          await Queue.dispatch(const Greet('cy', failTimes: 1))
              .onQueue('emails');
          await Queue.dispatch(const Greet('di', failTimes: 9));
          expect(await driver.size('emails'), 1);
          expect(await driver.size('default'), 1);
          final events = Event.fake();

          // First pass: both fail once and are released with 1s backoff.
          // Domain time stands still, so a slow runner cannot let the
          // backoff run out during the pass and process a job twice.
          Clock.freeze();
          addTearDown(Clock.restore);
          final worker = QueueWorker(manager);
          await worker.run(
            const WorkerOptions(
              queues: ['emails', 'default'],
              stopWhenEmpty: true,
            ),
          );
          expect(worker.processed, 2);
          expect(log, ['greet:cy:1', 'greet:di:1']);
          expect(
            await driver.pop('default'),
            isNull,
            reason: 'released job is delayed',
          );
          expect(
            events.of<JobExceptionOccurred>().every((e) => e.willRetry),
            isTrue,
          );

          // After the backoff they come back; cy succeeds, di keeps failing.
          Clock.travel(const Duration(milliseconds: 1100));
          final second = QueueWorker(manager);
          await second.run(
            const WorkerOptions(
              queues: ['emails', 'default'],
              stopWhenEmpty: true,
            ),
          );
          expect(log, contains('greet:cy:2'));
          expect(log, contains('greet:di:2'));
          expect(await driver.size('emails'), 0);

          // Third attempt of di exhausts tries=3 → failed_jobs + failed() hook.
          Clock.travel(const Duration(milliseconds: 5100));
          await QueueWorker(manager)
              .run(const WorkerOptions(stopWhenEmpty: true));
          expect(log, contains('failed:di'));
          expect(await driver.size('default'), 0);
          final failed = await manager.processor.failedJobs.all();
          expect(failed.single.exception, contains('flaky di'));
          expect(events.dispatchedTimes<JobFailed>(), 1);
          expect(events.dispatchedTimes<JobProcessed>(), 1);
          Event.restore();
        });
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }

  test(
    'timeouts set cancelled and fail immediately with failOnTimeout',
    () async {
      await boot('memory');
      await app!.run(() async {
        await Queue.push(const Slow());
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        final failed = await Queue.manager.processor.failedJobs.all();
        expect(failed.single.exception, contains('TimeoutExceededException: '));
        expect(failed.single.exception, contains(' has timed out.'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(log, ['slow:cancelled']);
      });
    },
  );

  for (final connection in ['memory', 'database']) {
    test(
      'a push from the original zone dispatches after commit ($connection)',
      () async {
        await boot(connection);
        await app!.run(() async {
          final resume = Completer<void>();
          late Future<void> later;
          await DB.transaction(() async {
            later = resume.future.then((_) async {
              expect(DB.inTransaction, isFalse);
              expect(DB.transactionLevel(), 0);
              expect(DB.applicationTransactionLevel(), 0);
              expect(DB.inApplicationTransaction, isFalse);
              await Queue.manager.push(const Greet('after'), afterCommit: true);
            });
          });
          resume.complete();
          await later;
          expect(await Queue.size(), 1);
        });
      },
    );
  }

  test(
    'a unique push after timeout releases its lock for the next push',
    () async {
      await boot('memory');
      await app!.run(() async {
        const job = Greet('x', unique: 'order-1');
        final resume = Completer<void>();
        late Future<void> dispatch;
        await expectLater(
          DB.transaction(() {
            dispatch = resume.future.then((_) async {
              expect(DB.inTransaction, isFalse);
              await Queue.manager.push(job, afterCommit: true);
            });
            return dispatch;
          }, timeout: const Duration(milliseconds: 50)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        resume.complete();
        await dispatch;
        expect(await Queue.size(), 0);
        await Queue.manager.push(job);
        expect(await Queue.size(), 1);
      });
    },
  );

  test(
    'a push from a released savepoint still waits for the outer commit',
    () async {
      await boot('memory');
      await app!.run(() async {
        final resume = Completer<void>();
        late Future<void> later;
        await DB.transaction(() async {
          await DB.transaction(() async {
            later = resume.future.then((_) async {
              expect(DB.transactionLevel(), 1);
              await Queue.manager.push(const Greet('later'), afterCommit: true);
            });
          });
          resume.complete();
          await later;
          expect(await Queue.size(), 0);
        });
        expect(await Queue.size(), 1);
      });
    },
  );

  for (final timeout in [false, true]) {
    test('a parent that ${timeout ? 'times out' : 'returns'} frees the unique '
        'lock of a suspended savepoint', () async {
      await boot('memory');
      await app!.run(() async {
        const job = Greet('nested', unique: 'child');
        final resume = Completer<void>();
        final ready = Completer<void>();
        late Future<void> child;
        final parent = DB.transaction(() async {
          child = DB.transaction(() async {
            await Queue.manager.push(job, afterCommit: true);
            ready.complete();
            await resume.future;
          });
          await ready.future;
          if (timeout) {
            await child;
          }
        }, timeout: timeout ? const Duration(milliseconds: 150) : null);
        await expectLater(
          parent,
          timeout
              ? throwsA(isA<TransactionTimeoutException>())
              : throwsStateError,
        );
        try {
          expect(ready.isCompleted, isTrue);
          expect(await Queue.size(), 0);
          await Queue.manager.push(job);
          expect(await Queue.size(), 1);
        } finally {
          resume.complete();
          await expectLater(
            child,
            timeout
                ? throwsA(isA<TransactionTimeoutException>())
                : throwsStateError,
          );
        }
      });
    });
  }

  test('a savepoint rollback releases a database unique lock without waiting on itself', () async {
    await boot('database');
    await app!.run(() async {
      const job = Greet('nested', unique: 'database-child');
      await DB.transaction(() async {
        final failure = StateError('abort');
        await expectLater(
          DB
              .transaction(() async {
                await Queue.manager.push(job, afterCommit: true);
                expect(await DB.table('cache_locks').count(), greaterThan(0));
                throw failure;
              })
              .timeout(const Duration(seconds: 2)),
          throwsA(same(failure)),
        );
        expect(await DB.table('cache_locks').count(), 0);
        await Queue.manager.push(job, afterCommit: true);
      });
      expect(await Queue.size(), 1);
    });
  }, timeout: const Timeout(Duration(seconds: 6)));

  test(
    'a savepoint that rolls back frees the database lock of a child left open',
    () async {
      await boot('database');
      await app!.run(() async {
        const job = Greet('nested', unique: 'abandoned');
        final ready = Completer<void>();
        final resume = Completer<void>();
        late Future<void> child;
        await DB.transaction(() async {
          final middle = DB
              .transaction(() async {
                child = DB.transaction(() async {
                  await Queue.manager.push(job, afterCommit: true);
                  expect(await DB.table('cache_locks').count(), greaterThan(0));
                  ready.complete();
                  await resume.future;
                });
                await ready.future;
              })
              .timeout(const Duration(seconds: 2));
          await expectLater(middle, throwsStateError);
          expect(await DB.table('cache_locks').count(), 0);
          resume.complete();
          await expectLater(child, throwsStateError);
          await Queue.manager.push(job, afterCommit: true);
        });
        expect(await Queue.size(), 1);
      });
    },
    timeout: const Timeout(Duration(seconds: 6)),
  );

  test('unique jobs are deduplicated until processed', () async {
    await boot('memory');
    await app!.run(() async {
      final first = await Queue.push(const Greet('ed', unique: 'ed'));
      final duplicate = await Queue.push(const Greet('ed', unique: 'ed'));
      expect(first, isNotNull);
      expect(duplicate, isNull);
      expect(await Queue.size(), 1);
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true));
      expect(await Queue.push(const Greet('ed', unique: 'ed')), isNotNull);
    });
  });

  test('job middleware and context controls (release/delete/fail)', () async {
    await boot('memory');
    await app!.run(() async {
      final driver = Queue.connection();
      final lock = Cache.store('process')
          .lock('laravel-queue-overlap:Exclusive:k1', owner: 'someone');
      expect(await lock.acquire(), isTrue);
      await Queue.push(const Exclusive('k1'));
      await Queue.push(const Exclusive('k2'));
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true));
      expect(log, ['exclusive:k2']);
      expect(
        await driver.size('default'),
        1,
        reason: 'k1 was released for later',
      );
      await lock.forceRelease();

      log.clear();
      await Queue.bulk([
        const Controlled('release'),
        const Controlled('delete'),
        const Controlled('fail'),
      ]);
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true));
      expect(
        await driver.size('default'),
        2,
        reason: 'released controlled job + released k1',
      );
      final failed = await Queue.manager.processor.failedJobs.all();
      expect(failed.single.exception, contains('manual'));
    });
  });

  test('dispatch inside a transaction waits for the commit', () async {
    await boot('memory');
    await app!.run(() async {
      final driver = Queue.connection();
      await DB.transaction(() async {
        await Queue.dispatch(const Greet('tx'));
        expect(await driver.size('default'), 0);
      });
      expect(await driver.size('default'), 1);
      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const Greet('rolled-back'));
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await driver.size('default'), 1);
      await DB.transaction(() async {
        await Queue.dispatch(const Greet('now')).beforeCommit();
        expect(await driver.size('default'), 2);
      });
    });
  });

  test('a job pushed at once as the last act of a transaction is in it, '
      'awaited or not', () async {
    await boot('database');
    await app!.run(() async {
      final driver = Queue.connection();
      for (final nested in [false, true]) {
        final before = await driver.size('default');
        Future<void> body() async =>
            unawaited(Queue.dispatch(const Greet('last')).beforeCommit());
        await DB.transaction(() => nested ? DB.transaction(body) : body());
        expect(await driver.size('default'), before + 1);
        await expectLater(
          DB.transaction(() async {
            await body();
            throw StateError('rollback');
          }),
          throwsStateError,
        );
        expect(await driver.size('default'), before + 1);
      }
      // One that fails takes the rest with it, unless its error is handled.
      await DB.statement('ALTER TABLE jobs RENAME TO other_jobs');
      await DB.statement('CREATE TABLE marks (id integer)');
      Future<void> fails({required bool handled}) => DB.transaction(() async {
        await DB.statement('INSERT INTO marks VALUES (1)');
        final push = Queue.dispatch(const Greet('lost')).beforeCommit();
        handled ? push.ignore() : unawaited(push);
      });
      await expectLater(fails(handled: false), throwsA(isA<QueryException>()));
      expect(await DB.table('marks').count(), 0);
      await fails(handled: true);
      expect(await DB.table('marks').count(), 1);
    });
  });

  test(
    'a Daravel-shaped payload that does not decode goes to failed_jobs',
    () async {
      await boot('database');
      await app!.run(() async {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        // Daravel-shaped (not skipped as foreign), but `backoff` is not a
        // list of seconds: decoding threw out of pop(), the worker died, and
        // the row came back after retry_after to kill the next one.
        await DB.table('jobs').insert({
          'queue': 'default',
          'payload':
              '{"uuid":"u1","job":"greet","displayName":"greet",'
              '"data":{"name":"x"},"backoff":[null],"createdAt":$now}',
          'attempts': 0,
          'reserved_at': null,
          'available_at': now,
          'created_at': now,
        });
        await Queue.push(const Greet('after'));
        final code = await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(code, 0);
        expect(log, ['greet:after:1'], reason: 'the worker went on');
        expect(await DB.table('jobs').count(), 0);
        final failed = await Queue.manager.processor.failedJobs.all();
        expect(failed, hasLength(1));
        expect(failed.single.payload, contains('"backoff":[null]'));
        expect(failed.single.exception, contains('does not decode'));
      });
    },
  );

  test(
    'a job whose fromJson throws fails instead of killing the worker',
    () async {
      await boot('database');
      await app!.run(() async {
        // `exclusive` needs a `key`; a payload without one (another release
        // wrote it) made registry.make throw out of the processor.
        final payload = JobPayload.forJob(const Exclusive('k'))
            .encode()
            .replaceFirst('"key":"k"', '"key":null');
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        await DB.table('jobs').insert({
          'queue': 'default',
          'payload': payload,
          'attempts': 0,
          'reserved_at': null,
          'available_at': now,
          'created_at': now,
        });
        final code = await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(code, 0);
        expect(await DB.table('jobs').count(), 0);
        expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
      });
    },
  );

  test(
    'a job released after a timeout stops the worker for a restart',
    () async {
      await boot('database');
      await app!.run(() async {
        // Lingering outlives its 20 ms timeout, does not fail on it and
        // allows 3 tries: attempt 1 is released while its future still runs,
        // so the worker must not start attempt 2 next to it; it stops with 1
        // (restart me) and the job stays queued for the next worker.
        await Queue.push(const Lingering());
        final worker = QueueWorker(Queue.manager);
        final code = await worker.run(const WorkerOptions());
        expect(code, 1, reason: 'a restart, like queue:restart');
        expect(Queue.manager.processor.timedOutAndReleased, 1);
        final rows = await DB.table('jobs').get();
        expect(rows, hasLength(1), reason: 'released for the next worker');
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    },
  );

  // Attempt 1 still runs, and the job stays reserved: this worker must not
  // take it again once retry_after is over.
  for (final (what, job, trigger) in [
    (
      'counted (maxExceptions)',
      const Outlasting(maxExceptions: 2),
      "before insert on cache when new.key like '%job-exceptions%'",
    ),
    (
      'released',
      const Outlasting(),
      'before update on jobs when new.reserved_at is null',
    ),
    (
      'failed (failOnTimeout)',
      const Outlasting(failOnTimeout: true),
      'before insert on failed_jobs',
    ),
    (
      'failed (maxExceptions)',
      const Outlasting(maxExceptions: 1),
      'before insert on failed_jobs',
    ),
  ]) {
    test('a job past its timeout that cannot be $what stops the worker for a '
        'restart too', () async {
      await boot(
        'database',
        env: {'QUEUE_RETRY_AFTER': '1s', 'CACHE_STORE': 'database'},
      );
      await app!.run(() async {
        Outlasting.running = Outlasting.most = 0;
        // The rest of the store works: only this one write fails.
        await DB.statement(
          "create trigger no_store $trigger "
          "begin select raise(abort, 'no store'); end",
        );
        await Queue.push(job);
        final told = <String>[];
        Queue.manager.processor
          ..onHandlerLeft = () {
            told.add('left');
            return Duration.zero;
          }
          ..onStillReserved = () => told.add('reserved');
        final code = await QueueWorker(Queue.manager).run(
          const WorkerOptions(
            sleep: Duration(milliseconds: 100),
            maxTime: Duration(seconds: 3),
          ),
        );
        expect(Outlasting.most, 1, reason: 'no try beside the first');
        expect(code, 1, reason: 'a restart, as after a release');
        expect(told.first, 'left', reason: 'a scheduler ends as well');
        expect(told.last, 'reserved', reason: 'and at once');
        final row = (await DB.table('jobs').get()).single;
        expect(row['reserved_at'], isNotNull, reason: 'for another worker');
      });
    });
  }

  test('a job past its timeout that is in failed_jobs but still in its queue '
      'counts as one that can run again', () async {
    await boot('memory');
    await app!.run(() async {
      var told = 0;
      final processor = Queue.manager.processor..onStillReserved = () => told++;
      await Queue.push(const Outlasting(failOnTimeout: true));
      final queued = await Queue.connection().pop('default');
      final outcome = await processor.process(
        _ReleaseQueue(() async {}),
        queued!,
      );
      expect(outcome, JobOutcome.failed);
      expect(await processor.failedJobs.all(), hasLength(1));
      expect(processor.timedOutAndReleased, 1);
      expect(told, 1);
    });
  });

  test('a job on its last try that cannot be failed does not stop the worker: '
      'it never runs again', () async {
    await boot('database', env: {'QUEUE_RETRY_AFTER': '1s'});
    await app!.run(() async {
      Outlasting.running = Outlasting.most = 0;
      await DB.statement(
        'create trigger no_store before insert on failed_jobs '
        "begin select raise(abort, 'no store'); end",
      );
      await Queue.push(const Outlasting());
      var told = 0;
      Queue.manager.processor.onStillReserved = () => told++;
      final code = await QueueWorker(Queue.manager).run(
        const WorkerOptions(
          tries: 1,
          sleep: Duration(milliseconds: 100),
          maxTime: Duration(seconds: 3),
        ),
      );
      expect(Outlasting.most, 1);
      expect(code, 0);
      expect(told, 0);
      expect(await DB.table('jobs').count(), 1);
    });
  });

  test('a job released with its handler still running waits for as long as its '
      'process may go on; another failure waits as it did', () async {
    await boot('database');
    await app!.run(() async {
      final processor = Queue.manager.processor
        ..onHandlerLeft = () => const Duration(minutes: 2);
      Future<int> wait() async {
        final row = (await DB.table('jobs').get()).single;
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        return (row['available_at']! as int) - now;
      }

      await Queue.push(const Lingering());
      await QueueWorker(Queue.manager).run(const WorkerOptions());
      expect(processor.timedOutAndReleased, 1);
      expect(await wait(), inInclusiveRange(110, 121));
      await DB.table('jobs').delete();
      // Its own backoff is longer.
      await Queue.push(const Lingering());
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(backoff: [Duration(minutes: 5)]));
      expect(await wait(), inInclusiveRange(290, 301));
      await DB.table('jobs').delete();
      // Its handler has ended.
      await Queue.push(const Greet('flaky', failTimes: 1));
      await QueueWorker(Queue.manager).run(const WorkerOptions(maxJobs: 1));
      expect(await wait(), lessThanOrEqualTo(1));
    });
  });

  for (final (window, outcome, error) in [
    (90, JobOutcome.failed, 'MaxAttemptsExceededException'),
    (300, JobOutcome.released, null),
  ]) {
    test('the wait for the process of a handler counts towards retryUntil: '
        '${window}s, a job $outcome', () async {
      await boot('database');
      await app!.run(() async {
        Clock.freeze();
        addTearDown(Clock.restore);
        final processor = Queue.manager.processor
          ..onHandlerLeft = () => const Duration(minutes: 2);
        Future<JobOutcome> next() async => processor.process(
          Queue.connection(),
          (await Queue.connection().pop('default'))!,
        );

        await Queue.push(Lingering(retryUntil: Duration(seconds: window)));
        expect(await next(), JobOutcome.released);
        Clock.travel(const Duration(minutes: 2));
        expect(await next(), outcome);
        final failed = await processor.failedJobs.all();
        expect(
          failed.map((job) => job.exception),
          error == null ? isEmpty : [contains(error)],
        );
      });
    });
  }

  for (final (how, release) in [
    ('fails', () => Future<void>.error(StateError('no database'))),
    ('is not answered', () => Completer<void>().future),
  ]) {
    test('when the release of a job whose handler still runs $how, its process '
        'is told: the reservation does not outlast it', () async {
      await boot('memory');
      await app!.run(() async {
        var told = 0;
        final processor = Queue.manager.processor
          ..onHandlerLeft = (() => const Duration(minutes: 2))
          ..onStillReserved = () => told++;
        await Queue.push(const Lingering());
        final queued = await Queue.connection().pop('default');
        await expectLater(
          processor.process(_ReleaseQueue(release), queued!),
          throwsA(anything),
        );
        expect(told, 1);
      });
    });
  }

  for (final tries in [1, 3]) {
    test('a job whose application shuts down under it stays reserved: the '
        'closed pools do not fail it (tries $tries)', () async {
      final folder = await Directory.systemTemp.createTemp('daravel_queue_');
      addTearDown(() async {
        // Windows deletes no file that is open.
        await app?.shutdown();
        app = null;
        await folder.delete(recursive: true);
      });
      final env = {'DB_DATABASE': '${folder.path}/db.sqlite'};
      await boot('database', env: env);
      Querying.started = Completer<void>();
      Querying.goOn = Completer<void>();
      final first = app!;
      final worked = first.run(() async {
        await Queue.push(const Querying());
        final queued = await Queue.connection().pop('default');
        return Queue.manager.processor.process(
          Queue.connection(),
          queued!,
          tries: tries,
        );
      });
      final outcome = expectLater(
        worked,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('the application has shut down'),
          ),
        ),
      );
      await Querying.started.future;
      await first.shutdown();
      Querying.goOn.complete();
      await outcome;
      await boot('database', env: env);
      await app!.run(() async {
        final row = (await DB.table('jobs').get()).single;
        expect(row['reserved_at'], isNotNull);
        expect(row['attempts'], 1);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    });
  }

  test('worker honours max-jobs, delay and restart signals', () async {
    await boot('memory');
    await app!.run(() async {
      await Queue.bulk([for (var i = 0; i < 3; i++) Greet('j$i')]);
      await Queue.later(const Duration(hours: 1), const Greet('later'));
      final worker = QueueWorker(Queue.manager);
      expect(await worker.run(const WorkerOptions(maxJobs: 2)), 0);
      expect(worker.processed, 2);
      expect(await Queue.size(), 2);

      final restarting = QueueWorker(Queue.manager);
      final run = restarting.run(
        const WorkerOptions(sleep: Duration(milliseconds: 20)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await Queue.manager.restart();
      expect(await run, 1);
      expect(await Queue.size(), 1, reason: 'the delayed job stays');

      final fake = Queue.fake();
      await Queue.dispatch(const Greet('faked')).onQueue('x');
      fake.assertPushed<Greet>((g) => g.name == 'faked');
      fake.assertPushedOn<Greet>('x');
      fake.assertNotPushed<Slow>();
      expect(() => fake.assertNotPushed<Greet>(), throwsStateError);
      expect(() => fake.assertNothingPushed(), throwsStateError);
      Queue.restore();
    });
  });
}
