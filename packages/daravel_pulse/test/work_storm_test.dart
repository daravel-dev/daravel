import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Looks up [times] rows one by one, then fails when [fails].
final class _Lookups extends Job {
  const _Lookups(this.times, {this.fails = false});

  final int times;
  final bool fails;

  @override
  String get jobName => 'lookups';

  @override
  int get tries => 2;

  @override
  List<Duration> get backoff => const [Duration.zero];

  @override
  Map<String, Object?> toJson() => {'times': times, 'fails': fails};

  @override
  Future<void> handle(JobContext ctx) async {
    await _repeat(times);
    if (fails) {
      throw StateError('boom');
    }
  }
}

/// Finds its data invalid.
final class _Refused extends Job {
  const _Refused();

  @override
  String get jobName => 'refused';

  @override
  int get tries => 2;

  @override
  List<Duration> get backoff => const [Duration.zero];

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async =>
      throw ValidationException.withMessages({
        'email': ['Taken.'],
      });
}

/// Leaves lookups behind that start once [_go] completes.
final class _LeavesWork extends Job {
  const _LeavesWork();

  static late Completer<void> _go;
  static late Future<void> left;

  @override
  String get jobName => 'leaves-work';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    await _repeat(1);
    left = _go.future.then((_) => _repeat(8));
  }
}

Future<void> _repeat(int count) async {
  for (var i = 0; i < count; i++) {
    await DB.table('rows').where('id', i).first();
  }
}

/// The N+1 card for work that is no request: a job, a scheduled task, a scope
/// the application names.
void main() {
  late Directory base;
  late Application app;
  QueryTally? seen;
  int? measured;

  Future<void> work() =>
      QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true, sleep: Duration.zero));

  Future<Application> boot({
    Map<String, String> env = const {},
    void Function(Schedule schedule)? schedule,
  }) async {
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'database',
          'PULSE_N_PLUS_ONE_THRESHOLD': '5',
          'PULSE_QUERY_STORM_THRESHOLD': '20',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withPulse()
        .withMigrations(const [CreatePulseTables()])
        .withJobs([
          JobDefinition(
            'lookups',
            (json) =>
                _Lookups(json['times']! as int, fails: json['fails']! as bool),
          ),
          JobDefinition('refused', (_) => const _Refused()),
          JobDefinition('leaves-work', (_) => const _LeavesWork()),
        ])
        .withSchedule(
          schedule ??
              (schedule) {
                schedule
                    .call(() => _repeat(6))
                    .everyMinute()
                    .named('nightly-report');
              },
        )
        .withRouting(
          web: (router) {
            router.get('/many', (_) async {
              await _repeat(6);
              return 'ok';
            });
            // A worker until its queue is empty, inside a request.
            router.get('/drain', (_) async {
              await work();
              return 'ok';
            });
            router.get('/measured', (_) async {
              final tally = QueryTally();
              await tally.run(
                () => Queue.push(const _Lookups(3), connection: 'sync'),
              );
              measured = tally.total;
              return 'ok';
            });
            router.get('/tally', (_) async {
              seen = QueryTally.current;
              await _repeat(3);
              return 'ok';
            });
            router.get('/fails', (_) async {
              await Queue.push(
                const _Lookups(1, fails: true),
                connection: 'sync',
              );
              return 'ok';
            });
            // Three lookups of its own, and jobs that run at once.
            router.get('/pushes/{jobs}/{times}', (Request request) async {
              await _repeat(3);
              for (var i = 0; i < request.param<int>('jobs'); i++) {
                await Queue.push(
                  _Lookups(request.param<int>('times')),
                  connection: 'sync',
                );
              }
              return 'ok';
            });
          },
        )
        .create();
    await app.boot();
    await app.run(() async {
      await DB.statement('CREATE TABLE rows (id INTEGER PRIMARY KEY)');
      await const CreateJobsTable().up(await Schema.builder());
    });
    return app;
  }

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_work_storm');
    app = await boot();
  });

  tearDown(() async {
    Clock.restore();
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  List<Map<String, Object?>> storms([Iterable<Map<String, Object?>>? reports]) {
    final snapshot = PulseSnapshot.build(
      reports ?? [app.container.make<PulseRecorder>().report()],
      window: const Duration(hours: 1),
      now: Clock.now(),
    );
    return (snapshot['query_storms']! as List<Object?>)
        .cast<Map<String, Object?>>();
  }

  /// The card's rows as `JOB lookups 6/6 x1`: the repeats, the queries, and
  /// how many units.
  List<String> rows() => [
    for (final storm in storms())
      '${storm['method']} ${storm['route']} '
          '${storm['repeats']}/${storm['queries']} x${storm['count']}',
  ];

  group('a job', () {
    test('that a worker runs is listed by its name, and the worker is not, '
        'however much it asks its queue', () async {
      await app.run(() async {
        for (var i = 0; i < 8; i++) {
          await Queue.push(const _Lookups(6));
        }
        await work();
      });
      expect(rows(), ['JOB lookups 6/6 x8']);
      expect(storms().single['sql'], contains('FROM "rows"'));
    });

    test('of an embedded worker too, whose own scope has the name of a '
        "job's", () async {
      await app.container.runScoped('job', (_) async {
        for (var i = 0; i < 8; i++) {
          await Queue.push(const _Lookups(6));
        }
        await work();
      });
      expect(rows(), ['JOB lookups 6/6 x8']);
    });

    test(
      'below the thresholds is not listed, and each is counted apart',
      () async {
        await app.run(() async {
          await Queue.push(const _Lookups(4));
          await Queue.push(const _Lookups(4));
          await work();
        });
        expect(rows(), isEmpty);
      },
    );

    test('that fails is listed, each attempt', () async {
      await app.run(() async {
        await Queue.push(const _Lookups(6, fails: true));
        await work();
      });
      expect(rows(), ['JOB lookups 6/6 x2']);
    });

    test('that leaves work behind: its late queries run, and count for '
        'nobody', () async {
      _LeavesWork._go = Completer<void>();
      await app.run(() async {
        await Queue.push(const _LeavesWork());
        await work();
        _LeavesWork._go.complete();
        await _LeavesWork.left;
      });
      expect(rows(), isEmpty);
    });
  });

  group('the exception of a job', () {
    List<Map<String, Object?>> exceptions() =>
        (PulseSnapshot.build(
                  [app.container.make<PulseRecorder>().report()],
                  window: const Duration(hours: 1),
                  now: Clock.now(),
                )['exceptions']!
                as List<Object?>)
            .cast<Map<String, Object?>>();

    test('that a worker runs is on the card, once for each attempt', () async {
      await app.run(() async {
        await Queue.push(const _Lookups(1, fails: true));
        await work();
      });
      expect(exceptions().single, containsPair('message', 'Bad state: boom'));
      expect(exceptions().single, containsPair('count', 2));
      expect(exceptions().single['location'], contains('work_storm_test.dart'));
    });

    test('is on the card also when a request would answer it with a '
        '4xx', () async {
      await app.run(() async {
        await Queue.push(const _Refused());
        await work();
      });
      expect(exceptions().single, containsPair('count', 2));
      expect(exceptions().single['class'], 'ValidationException');
    });

    test('of the sync driver is there too, once: the request that ran it '
        'does not see it', () async {
      final response = await app.handle(Request.fake(path: '/fails'));
      expect(response.status, 200);
      expect(exceptions().single, containsPair('count', 1));
    });
  });

  group('a scheduled task', () {
    test('is listed by its name', () async {
      await app.run(() => app.scheduler().run());
      expect(rows(), ['TASK nightly-report 6/6 x1']);
    });

    test('that is a command is listed by the application that schedules it: '
        'the command has one of its own, which ends before the task', () async {
      await app.shutdown();
      app = await boot(
        schedule: (schedule) => schedule.command('reports:send').everyMinute(),
      );
      await app.run(
        () => app
            .scheduler(
              commandRunner: (command, args) async {
                final own = await boot();
                await own.run(() => _repeat(6));
                await own.shutdown();
                return 0;
              },
            )
            .run(),
      );
      final storm = storms().single;
      expect(storm['method'], 'TASK');
      expect(storm['route'], 'reports:send');
      expect(storm['repeats'], 6);
    });

    test('that runs a worker until its queue is empty is not listed for what '
        'the worker asks its queue', () async {
      await app.shutdown();
      app = await boot(
        schedule: (schedule) =>
            schedule.call(work).everyMinute().named('queue:work'),
      );
      await app.run(() async {
        for (var i = 0; i < 8; i++) {
          await Queue.push(const _Lookups(1));
        }
        await app.scheduler().run();
        expect(await Queue.connection().size('default'), 0);
      });
      expect(rows(), isEmpty);
    });
  });

  group('a scope of the application', () {
    test('is listed by its name', () async {
      await app.run(() => _repeat(6), scope: 'poll');
      await app.container.runScoped('import', (_) => _repeat(7));
      expect(
        rows(),
        unorderedEquals(['SCOPE poll 6/6 x1', 'SCOPE import 7/7 x1']),
      );
    });

    test('that throws is listed too', () async {
      await expectLater(
        app.run(() async {
          await _repeat(6);
          throw StateError('boom');
        }, scope: 'poll'),
        throwsStateError,
      );
      expect(rows(), ['SCOPE poll 6/6 x1']);
    });

    test('around a worker is not listed, whatever its name', () async {
      await app.run(() async {
        for (var i = 0; i < 8; i++) {
          await Queue.push(const _Lookups(6));
        }
      });
      await app.run(work, scope: 'my-worker');
      expect(rows(), ['JOB lookups 6/6 x8']);
    });

    test('around a scheduler is not listed for its small tasks', () async {
      await app.shutdown();
      final ran = [Completer<void>(), Completer<void>()];
      app = await boot(
        schedule: (schedule) {
          for (final (i, done) in ran.indexed) {
            schedule
                .call(() async {
                  await _repeat(3);
                  if (!done.isCompleted) done.complete();
                })
                .everyMinute()
                .named('small-$i');
          }
        },
      );
      await app.run(() async {
        final scheduler = app.scheduler();
        final working = scheduler.work(tick: const Duration(milliseconds: 5));
        await Future.wait([for (final done in ran) done.future]);
        scheduler.stop();
        await working;
      }, scope: 'my-scheduler');
      expect(rows(), isEmpty);
    });

    test(
      'open for longer than an hour is no turn of anything: not listed',
      () async {
        Clock.fake(DateTime.utc(2026, 12, 29, 12));
        await app.run(() async {
          for (var hour = 0; hour < 5; hour++) {
            await _repeat(6);
            Clock.travel(const Duration(minutes: 40));
          }
        }, scope: 'my-worker');
        expect(rows(), isEmpty);
      },
    );
  });

  test('a command that loops is not listed, its named turns are', () async {
    await app.run(() async {
      for (var turn = 0; turn < 3; turn++) {
        await _repeat(9);
        await app.run(() => _repeat(6), scope: 'poll');
      }
    });
    expect(rows(), ['SCOPE poll 6/6 x3']);
  });

  group('one unit inside another', () {
    test('a sync job in a request: what is listed for the job does not count '
        'for the request', () async {
      await TestClient(app).get('/pushes/1/7');
      expect(rows(), ['JOB lookups 7/7 x1']);
    });

    test('jobs too small to be listed count for the request that ran them, '
        'as before', () async {
      await TestClient(app).get('/pushes/2/2');
      expect(rows(), ['GET /pushes/{jobs}/{times} 7/7 x1']);
    });

    test('a scope of the framework inside a job counts for the job', () async {
      await app.container.runScoped('turn', (_) async {
        await _repeat(3);
        await app.run(() => _repeat(3));
      });
      expect(rows(), ['SCOPE turn 6/6 x1']);
    });
  });

  group('PULSE_WORK_QUERY_THRESHOLD', () {
    Future<void> set(String queries) async {
      await app.shutdown();
      app = await boot(env: {'PULSE_WORK_QUERY_THRESHOLD': queries});
    }

    test('lists a job, a task and a scope from that many queries on, '
        'repeated or not', () async {
      await set('7');
      await app.run(() async {
        await Queue.push(const _Lookups(6));
        await Queue.push(const _Lookups(7));
        await work();
        await app.scheduler().run(); // six
      });
      await app.run(() => _repeat(6), scope: 'small');
      await app.run(() async {
        for (var i = 0; i < 7; i++) {
          await DB.select('SELECT $i AS "c$i"');
        }
      }, scope: 'different');
      expect(
        rows(),
        unorderedEquals(['JOB lookups 7/7 x1', 'SCOPE different 1/7 x1']),
      );
    });

    test('leaves requests to the thresholds of theirs', () async {
      await set('100');
      await TestClient(app).get('/many');
      await TestClient(app).get('/pushes/1/30');
      expect(
        rows(),
        unorderedEquals([
          'GET /many 6/6 x1',
          'GET /pushes/{jobs}/{times} 33/33 x1',
        ]),
        reason: 'a job below its own counts for the request that ran it',
      );
    });
  });

  group('a scope open for longer than an hour, inside a unit', () {
    /// Runs [turns] in a scope inside the task, with a query of its own.
    Future<void> task(Future<void> Function(int turn) turns) async {
      Clock.fake(DateTime.utc(2026, 12, 29, 12));
      await app.shutdown();
      app = await boot(
        schedule: (schedule) => schedule
            .call(() async {
              await _repeat(1);
              await app.run(() async {
                for (var turn = 0; turn < 6; turn++) {
                  await turns(turn);
                  Clock.travel(const Duration(minutes: 20));
                }
              }, scope: 'import');
            })
            .everyMinute()
            .named('nightly'),
      );
      await app.run(() => app.scheduler().run());
    }

    test('is no turn, so its queries are those of the unit', () async {
      await task((_) => _repeat(1));
      expect(rows(), ['TASK nightly 7/7 x1']);
    });

    test('and so are those of the small units in it', () async {
      await task((_) => app.run(() => _repeat(1), scope: 'row'));
      expect(rows(), ['TASK nightly 7/7 x1']);
    });

    test('also when it asks its first query after the hour', () async {
      await task((turn) => _repeat(turn == 5 ? 6 : 0));
      expect(rows(), ['TASK nightly 7/7 x1']);
    });

    test('also when it asks nothing after the hour', () async {
      await task((turn) => _repeat(turn == 0 ? 6 : 0));
      expect(rows(), ['TASK nightly 7/7 x1']);
    });
  });

  group('a worker inside other work', () {
    test('that a request runs: neither its small jobs nor what it asks its '
        'queue count for the request', () async {
      await app.run(() async {
        for (var i = 0; i < 8; i++) {
          await Queue.push(const _Lookups(1));
        }
      });
      await TestClient(app).get('/drain');
      await app.run(
        () async => expect(await Queue.connection().size('default'), 0),
      );
      expect(rows(), isEmpty);
    });

    test('takes nothing from the work beside it in the same scope', () async {
      final looping = Completer<void>();
      await app.run(() async {
        // ignore: invalid_use_of_internal_member (what a worker runs in)
        final loop = Scope.loop(() async {
          await _repeat(7);
          await looping.future;
        });
        await _repeat(6);
        looping.complete();
        await loop;
      }, scope: 'poll');
      expect(rows(), ['SCOPE poll 6/6 x1']);
    });
  });

  for (final (own, others) in const [('10', '3'), ('3', '10')]) {
    test('a command in a task is judged by the thresholds of the application '
        'that schedules it ($own), not by its own ($others)', () async {
      await app.shutdown();
      app = await boot(
        env: {'PULSE_N_PLUS_ONE_THRESHOLD': own},
        schedule: (schedule) => schedule.command('reports:send').everyMinute(),
      );
      await app.run(
        () => app
            .scheduler(
              commandRunner: (command, args) async {
                final command = await boot(
                  env: {'PULSE_N_PLUS_ONE_THRESHOLD': others},
                );
                await command.run(() => _repeat(6));
                await command.shutdown();
                return 0;
              },
            )
            .run(),
      );
      expect(storms(), hasLength(own == '3' ? 1 : 0));
    });
  }

  group('a tally that the application starts', () {
    Future<int> counted(Future<void> Function() body) async {
      final tally = QueryTally();
      await tally.run(body);
      return tally.total;
    }

    test('counts the queries of a command', () async {
      expect(await app.run(() => counted(() => _repeat(5))), 5);
    });

    test('counts those of a named scope and of a job, which are listed '
        'as well', () async {
      await app.run(
        () async => expect(await counted(() => _repeat(6)), 6),
        scope: 'import',
      );
      await app.run(
        () async => expect(
          await counted(
            () => Queue.push(const _Lookups(7), connection: 'sync'),
          ),
          7,
        ),
      );
      expect(
        rows(),
        unorderedEquals(['SCOPE import 6/6 x1', 'JOB lookups 7/7 x1']),
      );
    });

    test('around a worker counts what the worker asks too', () async {
      await app.run(() async {
        await Queue.push(const _Lookups(2));
        expect(await counted(work), greaterThan(2));
      });
    });

    test('in a request counts once what a small job hands on', () async {
      await TestClient(app).get('/measured');
      expect(measured, 3);
    });
  });

  test(
    'a unit that ended keeps no statements, whoever keeps its zone',
    () async {
      await TestClient(app).get('/tally');
      expect(seen!.worst, isNull);
    },
  );

  test('a tally keeps a bounded number of statements, and counts every '
      'query', () {
    // Values written into the SQL: a new text each time.
    final tally = QueryTally();
    for (var i = 0; i < 2000; i++) {
      tally.add('SELECT $i', Duration.zero);
    }
    for (var i = 0; i < 9; i++) {
      tally.add('SELECT one more', Duration.zero);
    }
    tally.add('SELECT 0', Duration.zero);
    expect(tally.total, 2010);
    expect(tally.worst, ('SELECT 0', 2), reason: 'no room for one more');
  });

  group('the card', () {
    PulseRecorder recorder() => PulseRecorder(worker: 'w0');
    void storm(PulseRecorder recorder, String method, String name, int ms) =>
        recorder.recordStorm(
          method: method,
          route: name,
          statement: 'SELECT 1',
          count: 6,
          total: 6,
          duration: Duration(milliseconds: ms),
        );
    List<String> named(PulseRecorder recorder) => [
      for (final storm in storms([recorder.report()]))
        '${storm['method']} ${storm['route']}',
    ];

    test('has ten places for requests and ten for the rest, the slowest '
        'first', () {
      final it = recorder();
      for (var i = 0; i < 12; i++) {
        storm(it, 'JOB', 'job-$i', 10000 + i);
        storm(it, 'GET', '/$i', 10 + i);
      }
      storm(it, 'TASK', 'nightly', 20000);
      storm(it, 'SCOPE', 'poll', 15000);
      final shown = named(it);
      expect(shown, hasLength(20));
      expect(shown.take(3), ['TASK nightly', 'SCOPE poll', 'JOB job-11']);
      expect(shown.where((row) => row.startsWith('GET')), hasLength(10));
      expect(shown.last, 'GET /2');
    });

    test('keeps room for a request whatever the jobs of the ten minutes '
        'were', () {
      final it = recorder();
      for (var i = 0; i < it.maxGroups * 2; i++) {
        storm(it, 'JOB', 'job-$i', 10000);
      }
      storm(it, 'GET', '/late', 1);
      expect(named(it), contains('GET /late'));
    });
  });

  test('the database storage keeps a row of each kind', () async {
    final stored = await boot(
      env: {
        'DB_DATABASE': '${base.path}/app.sqlite',
        'PULSE_STORAGE_DRIVER': 'database',
        'PULSE_STORAGE_ALLOW_SQLITE': 'true',
      },
    );
    addTearDown(stored.shutdown);
    await stored.run(
      () async => const CreatePulseTables().up(await Schema.builder()),
    );
    await TestClient(stored).get('/many');
    await stored.run(() async {
      await Queue.push(const _Lookups(6));
      await work();
      await stored.scheduler().run();
    });
    await stored.run(() => _repeat(6), scope: 'poll');
    // A row of a request as a server of 1.36 on the same tables writes it.
    await stored.run(
      () => DB.table('daravel_pulse_entries').insert({
        'instance': 'old-server/main#1',
        'bucket_at': Clock.now().millisecondsSinceEpoch ~/ 600000 * 600000,
        'kind': 'storms',
        'data': jsonEncode({
          'key': 'of-1.36',
          'count': 1,
          'failed': 0,
          'max_ms': 2.5,
          'total_ms': 2.5,
          'last_at': Clock.now().millisecondsSinceEpoch,
          'method': 'GET',
          'route': '/old',
          'sql': 'SELECT 1',
          'repeats': 9,
          'queries': 9,
        }),
      }),
    );
    final reports = await Pulse.reports(stored.container);
    expect(
      [for (final row in storms(reports)) '${row['method']} ${row['route']}'],
      unorderedEquals([
        'GET /many',
        'GET /old',
        'JOB lookups',
        'TASK nightly-report',
        'SCOPE poll',
      ]),
    );
    // The kinds a server of 1.36 reads hold only what it knows.
    final kinds = {
      for (final row in await stored.run(
        () => DB.table('daravel_pulse_entries').get(),
      ))
        if (jsonDecode('${row['data']}') case {
          'method': final String method,
          'repeats': _,
        })
          method: row['kind'],
    };
    expect(kinds, {
      'GET': 'storms',
      'JOB': 'work_storms',
      'TASK': 'work_storms',
      'SCOPE': 'work_storms',
    });
  });
}
