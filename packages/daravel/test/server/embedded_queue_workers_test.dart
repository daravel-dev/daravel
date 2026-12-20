import 'dart:io';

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
        expect(await served, 0);
      },
    );
  });
}
