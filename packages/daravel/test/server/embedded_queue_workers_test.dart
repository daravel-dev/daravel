import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A file database shared by every isolate of this test process.
String databasePath() =>
    p.join(Directory.systemTemp.path, 'daravel_queue_workers_$pid.sqlite');

final class CreateMarksTable extends Migration {
  const CreateMarksTable();

  @override
  String get name => '2026_10_24_000001_create_marks_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('marks', (table) {
    table.id();
    table.string('label');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('marks');
}

/// Marks [label] on [queue].
final class Mark extends Job {
  const Mark(this.label, this.onQueue);

  final String label;
  final String onQueue;

  @override
  String get jobName => 'mark';

  @override
  String? get queue => onQueue;

  @override
  Map<String, Object?> toJson() => {'label': label, 'queue': onQueue};

  @override
  Future<void> handle(JobContext ctx) =>
      DB.table('marks').insert({'label': label});
}

/// A long job on [onQueue]: marks `<label>:started`, holds its worker until
/// a `release` mark is there (or 25 s), then marks `<label>:done`.
final class Hold extends Job {
  const Hold(this.label, this.onQueue);

  final String label;
  final String onQueue;

  @override
  String get jobName => 'hold';

  @override
  String? get queue => onQueue;

  @override
  Duration get timeout => const Duration(seconds: 60);

  @override
  Map<String, Object?> toJson() => {'label': label, 'queue': onQueue};

  @override
  Future<void> handle(JobContext ctx) async {
    await DB.table('marks').insert({'label': '$label:started'});
    final until = DateTime.now().add(const Duration(seconds: 25));
    while (DateTime.now().isBefore(until) &&
        await DB.table('marks').where('label', 'release').count() == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await DB.table('marks').insert({'label': '$label:done'});
  }
}

/// Marks `crash` and ends its worker's isolate with no word to the server:
/// a crash.
final class Crash extends Job {
  const Crash(this.onQueue);

  final String onQueue;

  @override
  String get jobName => 'crash';

  @override
  String? get queue => onQueue;

  @override
  Map<String, Object?> toJson() => {'queue': onQueue};

  @override
  Future<void> handle(JobContext ctx) async {
    await DB.table('marks').insert({'label': 'crash'});
    Isolate.exit();
  }
}

/// Top-level, so it can be sent to the embedded isolates.
Application queueApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': databasePath(),
          'QUEUE_CONNECTION': 'database',
        })
        .withLogLevel(LogLevel.warning)
        .withMigrations(const [CreateJobsTable(), CreateMarksTable()])
        .withJobs([
          JobDefinition(
            'mark',
            (json) => Mark(json['label']! as String, json['queue']! as String),
          ),
          JobDefinition(
            'hold',
            (json) => Hold(json['label']! as String, json['queue']! as String),
          ),
          JobDefinition('crash', (json) => Crash(json['queue']! as String)),
        ])
        .create();

/// The last application [servedApp] built in this isolate: the one
/// `serveWith` serves, so the test can stop it.
Application? servedProbe;

/// [queueApp] with the groups of `SERVER_EMBED_QUEUE_WORKERS`, for
/// `serveWith`.
Application servedApp() =>
    servedProbe = queueApp()
      ..overrideEnv({'SERVER_EMBED_QUEUE_WORKERS': 'fast;slow'});

Future<T> withApp<T>(Future<T> Function() body) async {
  final app = queueApp();
  await app.boot();
  try {
    return await app.run(body);
  } finally {
    await app.shutdown();
  }
}

Future<List<String>> labels() => withApp(
  () async => [
    for (final row in await DB.table('marks').orderBy('id').get())
      row['label']! as String,
  ],
);

Future<void> dispatch(List<Job> jobs) => withApp(() async {
  for (final job in jobs) {
    await Queue.dispatch(job);
  }
});

Future<void> waitFor(bool Function(List<String>) done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!done(await labels())) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out; marks: ${await labels()}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  group('EmbeddedQueueWorkers.parse', () {
    test('groups by ;, queues by , and *N workers', () {
      final groups = EmbeddedQueueWorkers.parse(
        ' webhooks , messages ; media*2 ;; ',
      );
      expect(
        [for (final g in groups) g.queues],
        [
          ['webhooks', 'messages'],
          ['media'],
        ],
      );
      expect([for (final g in groups) g.processes], [1, 2]);
      expect(groups.join(';'), 'webhooks,messages;media*2');
      expect(
        EmbeddedQueueWorkers.parse(groups.join(';')).join(';'),
        groups.join(';'),
      );
      expect(EmbeddedQueueWorkers.parse(''), isEmpty);
      expect(EmbeddedQueueWorkers.parse(' ; '), isEmpty);
      expect(EmbeddedQueueWorkers.parse('media * 3').single.processes, 3);
    });

    test('a group without a queue or a bad count is refused, naming the '
        'variable', () {
      for (final value in [
        '*2',
        ',;media',
        'media*0',
        'media*65',
        'media*two',
        'media*',
        'media*+2',
        'media*0x10',
        'media*1e1',
        'media*-1',
        'media*2.0',
        'a*b*2',
      ]) {
        expect(
          () => EmbeddedQueueWorkers.parse(value),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.name,
              'name',
              'SERVER_EMBED_QUEUE_WORKERS',
            ),
          ),
          reason: value,
        );
      }
      expect(() => EmbeddedQueueWorkers(const []), throwsArgumentError);
      expect(
        () => EmbeddedQueueWorkers(const ['a'], processes: 0),
        throwsArgumentError,
      );
    });
  });

  group('the isolate budget counts each worker', () {
    Env env(Map<String, String> values) => Env.fromMap(values);

    test('ServeOptions', () {
      final options = ServeOptions.fromEnv(
        env({
          'SERVER_EMBED_QUEUE': 'true',
          'SERVER_EMBED_SCHEDULER': 'true',
          'SERVER_EMBED_QUEUE_WORKERS': 'webhooks,messages;media*2',
        }),
      );
      expect(options.embedQueueWorkers.join(';'), 'webhooks,messages;media*2');
      expect(options.embeddedQueueIsolates, 3);
      expect(options.embeddedIsolates, 4);
      // Without the queue role its workers do not run.
      expect(
        ServeOptions.fromEnv(env({'SERVER_EMBED_QUEUE_WORKERS': 'media*2'}))
            .embeddedIsolates,
        0,
      );
      // One worker on SERVER_EMBED_QUEUES, as before.
      expect(
        ServeOptions.fromEnv(env({'SERVER_EMBED_QUEUE': 'true'}))
            .embeddedIsolates,
        1,
      );
      expect(
        () => ServeOptions.fromEnv(
          env({'SERVER_EMBED_QUEUE_WORKERS': 'media*0'}),
        ),
        throwsArgumentError,
      );
    });

    test('HashConfig, which sizes HASH_CONCURRENCY from it', () {
      expect(
        HashConfig.fromEnv(
          env({
            'SERVER_EMBED_QUEUE': 'true',
            'SERVER_EMBED_QUEUE_WORKERS': 'fast;slow*3',
          }),
        ).embeddedIsolates,
        4,
      );
      expect(
        HashConfig.fromEnv(env({'SERVER_EMBED_QUEUE_WORKERS': 'fast;slow*3'}))
            .embeddedIsolates,
        0,
      );
      // A value serve refuses counts as the one worker here.
      expect(
        HashConfig.fromEnv(
          env({
            'SERVER_EMBED_QUEUE': 'true',
            'SERVER_EMBED_QUEUE_WORKERS': 'slow*0',
          }),
        ).embeddedIsolates,
        1,
      );
    });
  });

  group('workers', () {
    void deleteDatabase() {
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('${databasePath()}$suffix');
        if (file.existsSync()) {
          file.deleteSync();
        }
      }
    }

    tearDownAll(deleteDatabase);

    setUp(() async {
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('${databasePath()}$suffix');
        if (file.existsSync()) {
          file.deleteSync();
        }
      }
      final app = queueApp();
      await app.boot();
      await app.run(() => app.container.make<Migrator>().run());
      await app.shutdown();
    });

    test(
      'a long job on a queue of its own does not hold back the others; two '
      'workers on a queue run two of its jobs at once; all stop together',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final embedded = EmbeddedWorkers(
          queueApp,
          roles: const [EmbeddedRole.queue],
          queueWorkers: EmbeddedQueueWorkers.parse('fast;slow;media*2'),
          logger: Logger(minimumLevel: .warning),
        );
        await embedded.start();
        addTearDown(() => embedded.stop(timeout: const Duration(seconds: 20)));

        await dispatch(const [Hold('slow', 'slow')]);
        await waitFor((marks) => marks.contains('slow:started'));
        // The slow job holds its worker; the fast queue's job runs anyway.
        await dispatch(const [Mark('fast', 'fast')]);
        await waitFor((marks) => marks.contains('fast'));
        expect(await labels(), isNot(contains('slow:done')));

        // Two workers on media: both jobs are under way at once.
        await dispatch(const [Hold('m1', 'media'), Hold('m2', 'media')]);
        await waitFor(
          (marks) =>
              marks.contains('m1:started') && marks.contains('m2:started'),
        );
        expect(await labels(), isNot(contains('m1:done')));

        await withApp(() => DB.table('marks').insert({'label': 'release'}));
        await waitFor(
          (marks) =>
              marks.contains('slow:done') &&
              marks.contains('m1:done') &&
              marks.contains('m2:done'),
        );

        final stopwatch = Stopwatch()..start();
        await embedded.stop(timeout: const Duration(seconds: 20));
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 15)));
      },
    );

    test(
      'a worker that crashes comes back alone, on its own queues; the '
      'others run on',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final log = MemoryHandler();
        final embedded = EmbeddedWorkers(
          queueApp,
          roles: const [EmbeddedRole.queue],
          queueWorkers: EmbeddedQueueWorkers.parse('fast;crashy,spare;slow'),
          logger: Logger(handlers: [log]),
          crashDelay: (_) => Duration.zero,
        );
        await embedded.start();
        addTearDown(() => embedded.stop(timeout: const Duration(seconds: 20)));
        List<String> started(String name) => [
          for (final record in log.matching(
            LogLevel.info,
            'Embedded $name isolate started',
          ))
            record.message,
        ];
        expect(started('queue:2'), [
          'Embedded queue:2 isolate started (queues: crashy,spare).',
        ]);

        // A sibling busy with a long job the whole time.
        await dispatch(const [Hold('slow', 'slow')]);
        await waitFor((marks) => marks.contains('slow:started'));
        await dispatch(const [Crash('crashy')]);
        await waitFor((marks) => marks.contains('crash'));
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (started('queue:2').length < 2) {
          if (DateTime.now().isAfter(deadline)) {
            fail('queue:2 did not come back: ${log.records}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(log.matching(LogLevel.error, 'crashed').map((r) => r.message), [
          'Embedded queue:2 isolate crashed; starting it again in 0s.',
        ]);
        // Back with the same queues; the others were never started again.
        expect(started('queue:2'), [
          'Embedded queue:2 isolate started (queues: crashy,spare).',
          'Embedded queue:2 isolate started (queues: crashy,spare).',
        ]);
        expect(started('queue:1'), hasLength(1));
        expect(started('queue:3'), hasLength(1));
        await dispatch(const [Mark('spare', 'spare'), Mark('fast', 'fast')]);
        await waitFor(
          (marks) => marks.contains('spare') && marks.contains('fast'),
        );
        // The sibling's long job was never cut short.
        expect(await labels(), isNot(contains('slow:done')));
        await withApp(() => DB.table('marks').insert({'label': 'release'}));
        await waitFor((marks) => marks.contains('slow:done'));
      },
    );

    test(
      'stop has one budget for every worker: two stuck in long jobs are '
      'killed when it runs out, not one budget after the other',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final log = MemoryHandler();
        final embedded = EmbeddedWorkers(
          queueApp,
          roles: const [EmbeddedRole.queue],
          queueWorkers: EmbeddedQueueWorkers.parse('a;b;c'),
          logger: Logger(handlers: [log]),
        );
        await embedded.start();
        await dispatch(const [Hold('a', 'a'), Hold('b', 'b')]);
        await waitFor(
          (marks) => marks.contains('a:started') && marks.contains('b:started'),
        );
        // Long enough to tell one budget from two when the timer is seconds
        // late: the suites beside this one, in the same process, can put it
        // behind a later one (see late_timer_test.dart).
        final stopwatch = Stopwatch()..start();
        await embedded.stop(timeout: const Duration(seconds: 8));
        final elapsed = stopwatch.elapsed;
        expect(
          elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 7900)),
        );
        expect(elapsed, lessThan(const Duration(milliseconds: 15500)));
        final killed = [
          for (final record in log.matching(
            LogLevel.warning,
            'did not stop in time',
          ))
            record.message,
        ]..sort();
        expect(killed, [
          'Embedded queue:1 isolate did not stop in time; killing it.',
          'Embedded queue:2 isolate did not stop in time; killing it.',
        ]);
        // Neither job finished: both were cut off by the kill.
        final marks = await labels();
        expect(marks, isNot(contains('a:done')));
        expect(marks, isNot(contains('b:done')));
      },
    );

    test(
      'with one worker, the long job holds back every queue (what '
      'SERVER_EMBED_QUEUE_WORKERS is for)',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final embedded = EmbeddedWorkers(
          queueApp,
          roles: const [EmbeddedRole.queue],
          logger: Logger(minimumLevel: .warning),
          environment: const {'SERVER_EMBED_QUEUES': 'slow,fast'},
        );
        await embedded.start();
        addTearDown(() => embedded.stop(timeout: const Duration(seconds: 20)));
        await dispatch(const [Hold('slow', 'slow')]);
        await waitFor((marks) => marks.contains('slow:started'));
        await dispatch(const [Mark('fast', 'fast')]);
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(await labels(), isNot(contains('fast')));
        await withApp(() => DB.table('marks').insert({'label': 'release'}));
        await waitFor((marks) => marks.contains('fast'));
      },
    );

    test(
      'serveWith runs the workers of SERVER_EMBED_QUEUE_WORKERS',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final served = Application.serveWith(
          servedApp,
          isolates: 1,
          port: 0,
          embedQueue: true,
        );
        // A failure below still stops the server and its workers, so no
        // isolate outlives the test or holds the database file open.
        var stopped = false;
        addTearDown(() async {
          if (!stopped) {
            await servedProbe?.shutdown();
            await served.timeout(
              const Duration(seconds: 30),
              onTimeout: () => -1,
            );
          }
        });
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (servedProbe?.engine?.port == null) {
          if (DateTime.now().isAfter(deadline)) {
            fail('the server did not start');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await dispatch(const [Hold('slow', 'slow')]);
        await waitFor((marks) => marks.contains('slow:started'));
        await dispatch(const [Mark('fast', 'fast')]);
        await waitFor((marks) => marks.contains('fast'));
        await withApp(() => DB.table('marks').insert({'label': 'release'}));
        await waitFor((marks) => marks.contains('slow:done'));
        await servedProbe!.shutdown();
        stopped = true;
        expect(await served, 0);
      },
    );
  });
}
