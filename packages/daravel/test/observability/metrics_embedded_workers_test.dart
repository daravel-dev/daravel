import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `/metrics` of a server with one isolate shows what its embedded workers
/// count too: they publish to its coordinator, as under a supervisor.
String _database() =>
    p.join(Directory.systemTemp.path, 'daravel_embedded_metrics_$pid.sqlite');

final class _Counted extends Job {
  const _Counted();

  @override
  String get jobName => 'counted';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// The last application [_served] built in this isolate: the server's.
Application? _server;

/// Top-level, so it can be sent to the embedded isolates.
Application _served() =>
    _server = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': _database(),
          'QUEUE_CONNECTION': 'database',
          'METRICS_ENABLED': 'true',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateJobsTable()])
        .withJobs([JobDefinition('counted', (_) => const _Counted())])
        .withRouting(api: (router) {})
        .withEmbeddedWorker('demo', (app, control) async {
          app.container
              .make<AppMetrics>()
              .registry
              .counter('demo_total', 'Counted by the embedded worker.')
              .inc();
          await control.stopping;
          return 0;
        })
        .create();

void _deleteDatabase() {
  for (final suffix in ['', '-wal', '-shm']) {
    final file = File('${_database()}$suffix');
    if (file.existsSync()) file.deleteSync();
  }
}

void main() {
  test(
    'a server of one isolate shows what a worker of its own and the queue '
    'worker counted',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      _deleteDatabase();
      addTearDown(_deleteDatabase);
      final app = _served();
      await app.boot();
      await app.run(() async {
        await app.container.make<Migrator>().run();
        await Queue.dispatch(const _Counted());
      });
      await app.shutdown();
      _server = null;

      final served = Application.serveWith(
        _served,
        isolates: 1,
        port: 0,
        embedQueue: true,
        embedWorkers: const ['demo'],
      );
      // Once, by whoever asks first: the end of the test, or, after a scrape
      // that failed, the tear-down, before the database is deleted.
      late final stopped = _server!.shutdown().then((_) => served);
      addTearDown(() => stopped);
      final watch = Stopwatch()..start();
      const limit = Duration(seconds: 30);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<String> scrape(int port) async {
        final request = await client.get('127.0.0.1', port, '/metrics');
        return utf8.decodeStream(await request.close());
      }

      var text = '';
      // A worker publishes once a second.
      while (!text.contains('demo_total 1') ||
          !text.contains('queue_jobs_total{status="processed"} 1')) {
        if (watch.elapsed > limit) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final port = _server?.engine?.port;
        if (port == null) continue;
        text = await scrape(port).timeout(limit - watch.elapsed);
      }
      expect(await stopped, 0);

      expect(text, contains('\ndemo_total 1\n'));
      expect(text, contains('\nqueue_jobs_total{status="processed"} 1\n'));
      expect(text, contains('\ncoordinator_messages_total '));
    },
  );

  group('with a coordinator in this isolate,', () {
    late Coordinator coordinator;
    late AppMetrics metrics;

    void start(Coordinator it) {
      coordinator = it;
      addTearDown(it.close);
      metrics = AppMetrics(
        MetricsRegistry(),
        channel: LocalCoordinatorChannel(it),
      );
    }

    /// What the embedded worker [worker] publishes.
    Future<void> publish(String worker, int jobs, {double rss = 1e14}) async {
      final registry = MetricsRegistry();
      registry.counter('queue_jobs_total', 'Jobs.').inc({
        'status': 'processed',
      }, jobs.toDouble());
      registry.gauge('process_resident_memory_bytes', 'Memory.').set(rss);
      registry.gauge('db_pool_waiting', 'Waiting.').set(1, {'worker': worker});
      await coordinator.handle(MetricsService.serviceName, 'publish', {
        'worker': worker,
        'snapshot': jsonEncode(registry.snapshot()),
      });
    }

    String line(String text, String name) => text
        .split('\n')
        .singleWhere((line) => line.startsWith(name))
        .split(' ')
        .last;

    test('the workers are added to the server\'s own, and the memory of the '
        'process is no sum', () async {
      start(createStandardCoordinator());
      metrics.jobs.inc({'status': 'processed'}, 2);
      await publish('daravel-queue', 3);
      await publish('daravel-demo', 4);
      final text = await metrics.render();
      expect(line(text, 'queue_jobs_total{status="processed"}'), '9');
      expect(line(text, 'db_pool_waiting{worker="daravel-queue"}'), '1');
      expect(line(text, 'db_pool_waiting{worker="daravel-demo"}'), '1');
      expect(
        double.parse(line(text, 'process_resident_memory_bytes')),
        allOf(isPositive, lessThan(1e14)),
      );
      // What is added is not kept: the next scrape says the same.
      expect(
        line(await metrics.render(), 'queue_jobs_total{status="processed"}'),
        '9',
      );
    });

    test('a worker that was started again counts anew', () async {
      start(createStandardCoordinator());
      await publish('daravel-queue', 5);
      await publish('daravel-queue', 1);
      expect(
        line(await metrics.render(), 'queue_jobs_total{status="processed"}'),
        '1',
      );
    });

    test('a histogram of a worker with other buckets than the server\'s of '
        'that name', () async {
      start(createStandardCoordinator());
      metrics.registry.histogram('took', 'T.', buckets: [1, 2, 4]).observe(3);
      for (final (worker, buckets) in [
        ('daravel-fewer', [2.0]),
        ('daravel-more', [0.5, 1.0, 2.0, 3.0, 4.0, 8.0]),
        ('daravel-others', [1.5, 3.0]),
      ]) {
        final registry = MetricsRegistry();
        registry.histogram('took', 'T.', buckets: buckets)
          ..observe(0.4)
          ..observe(1.2);
        await coordinator.handle(MetricsService.serviceName, 'publish', {
          'worker': worker,
          'snapshot': jsonEncode(registry.snapshot()),
        });
      }
      final text = await metrics.render();
      // What a worker does not say of a bound is not made up: at 1 only the
      // second one knows of its 0.4.
      expect(line(text, 'took_bucket{le="1"}'), '1');
      expect(line(text, 'took_bucket{le="2"}'), '6');
      expect(line(text, 'took_bucket{le="4"}'), '7');
      expect(line(text, 'took_bucket{le="+Inf"}'), '7');
      expect(line(text, 'took_count'), '7');
    });

    test('a name that is a gauge here and a histogram there: the first stays, '
        'and the rest is shown', () async {
      start(createStandardCoordinator());
      final warned = <String>[];
      metrics.onWarning = warned.add;
      metrics.registry.gauge('work', 'W.').set(5);
      final registry = MetricsRegistry();
      registry.histogram('work', 'W.', buckets: [1, 2]).observe(1.5);
      registry.counter('done_total', 'D.').inc();
      await coordinator.handle(MetricsService.serviceName, 'publish', {
        'worker': 'daravel-demo',
        'snapshot': jsonEncode(registry.snapshot()),
      });
      for (var i = 0; i < 2; i++) {
        final text = await metrics.render();
        expect(line(text, 'work'), '5');
        expect(text, isNot(contains('work_')));
        expect(line(text, 'done_total'), '1');
      }
      expect(warned.single, contains('[work]'));
    });

    test('and no service for metrics on it: the server\'s own', () async {
      start(Coordinator());
      metrics.jobs.inc({'status': 'processed'}, 2);
      final text = await metrics.render();
      expect(line(text, 'queue_jobs_total{status="processed"}'), '2');
      expect(text, contains('coordinator_messages_total'));
    });
  });
}
