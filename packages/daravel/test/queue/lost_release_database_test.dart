@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/store_server.dart';

/// Outlives its timeout and a `retry_after` of a second, on a database that
/// goes away while it runs.
final class Outlasting extends Job {
  const Outlasting({this.failOnTimeout = false, this.maxExceptions});

  factory Outlasting.fromJson(Map<String, Object?> json) => Outlasting(
    failOnTimeout: json['fail']! as bool,
    maxExceptions: json['exceptions'] as int?,
  );

  /// Cuts the database off, for a second.
  static late void Function() outage;
  static int running = 0;
  static int most = 0;

  @override
  String get jobName => 'outlasting';
  @override
  int get tries => 3;
  @override
  Duration get timeout => const Duration(milliseconds: 100);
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
    if (++running > most) {
      most = running;
    }
    outage();
    await Future<void>.delayed(const Duration(seconds: 5));
    running--;
  }
}

/// A worker whose database goes away before it can give a job back, on
/// PostgreSQL. `test/queue/queue_test.dart` refuses single writes on SQLite.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('lost release (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  group(
    'PostgreSQL',
    () => lostReleaseDatabaseTests(StoreServer.postgres(url, 'lost_release')),
  );
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void lostReleaseDatabaseTests(StoreServer server) {
  server.prepare(migrations: const [CreateCacheTable(), CreateJobsTable()]);

  for (final (what, job) in [
    ('released', const Outlasting()),
    ('counted (maxExceptions)', const Outlasting(maxExceptions: 2)),
    ('failed (failOnTimeout)', const Outlasting(failOnTimeout: true)),
  ]) {
    test('a job past its timeout that cannot be $what stops the worker for a '
        'restart: no try runs beside the first', () async {
      final proxy = await server.proxy();
      final app = await server.boot(
        proxy: proxy,
        env: const {'QUEUE_CONNECTION': 'database', 'QUEUE_RETRY_AFTER': '1s'},
        build: (builder) => builder.withJobs([
          JobDefinition('outlasting', Outlasting.fromJson),
        ]),
      );
      Outlasting.running = Outlasting.most = 0;
      Outlasting.outage = () {
        proxy.away();
        Timer(const Duration(seconds: 1), proxy.back);
      };
      await app.run(() async {
        await Queue.push(job);
        final code = await QueueWorker(Queue.manager).run(
          const WorkerOptions(
            sleep: Duration(milliseconds: 100),
            maxTime: Duration(seconds: 4),
          ),
        );
        expect(Outlasting.most, 1, reason: 'no try beside the first');
        expect(code, 1, reason: 'a restart, as after a release');
      });
      // For the next worker, once the database is back.
      final other = await server.boot();
      final row = (await other.run(() => DB.table('jobs').get())).single;
      expect(row['reserved_at'], isNotNull);
      expect(row['attempts'], 1);
      expect(await other.run(() => DB.table('failed_jobs').count()), 0);
    });
  }
}
