import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// A file database shared by every isolate of this test process.
String _database() =>
    '${Directory.systemTemp.path}/daravel_pulse_embedded_$pid.sqlite';

/// Asks one row at a time, then fails.
final class _Lookups extends Job {
  const _Lookups();

  @override
  String get jobName => 'lookups';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    for (var i = 0; i < 6; i++) {
      await DB.table('jobs').where('id', -i).first();
    }
    throw StateError('boom');
  }
}

/// Top-level, so it can be sent to the embedded isolates.
Application _app() =>
    _served = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': _database(),
          'QUEUE_CONNECTION': 'database',
          'PULSE_SLOW_QUERIES_THRESHOLD': '0',
          'PULSE_PUBLISH_SECONDS': '1',
        })
        .withLogLevel(LogLevel.emergency)
        .withPulse()
        .withMigrations(const [CreateJobsTable()])
        .withJobs([JobDefinition('lookups', (_) => const _Lookups())])
        .create();

Application? _served;

/// A server with one isolate runs its embedded workers in isolates of their
/// own: what they saw is on the page of the server.
void main() {
  test('the page of a server with one isolate shows what its embedded queue '
      'worker recorded', () async {
    addTearDown(() {
      Pulse.auth(null);
      for (final end in const ['', '-wal', '-shm']) {
        final file = File('${_database()}$end');
        if (file.existsSync()) {
          file.deleteSync();
        }
      }
    });
    final setup = _app();
    await setup.boot();
    await setup.run(() async {
      await App.make<Migrator>().run();
      await Queue.push(const _Lookups());
    });
    await setup.shutdown();
    _served = null;

    Pulse.auth((_) => true);
    final served = Application.serveWith(
      _app,
      isolates: 1,
      port: 0,
      embedQueue: true,
    );
    addTearDown(() async {
      await _served?.shutdown();
      await served.timeout(const Duration(seconds: 30), onTimeout: () => -1);
    });

    Future<Map<String, Object?>> page() async {
      final response = await _served!.handle(
        Request.fake(path: '/pulse/api/stats?period=1h'),
      );
      return jsonDecode(await response.bodyText()) as Map<String, Object?>;
    }

    List<Map<String, Object?>> rows(Map<String, Object?> page, String card) =>
        (page[card]! as List<Object?>).cast<Map<String, Object?>>();

    final until = DateTime.now().add(const Duration(seconds: 25));
    var shown = <String, Object?>{};
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_served?.engine?.port == null) {
        continue;
      }
      shown = await page();
      if (rows(shown, 'query_storms').isNotEmpty) {
        break;
      }
    }
    expect(rows(shown, 'workers'), hasLength(2));
    expect(rows(shown, 'jobs').single['job'], 'lookups');
    expect(rows(shown, 'jobs').single['failed'], 1);
    expect(rows(shown, 'query_storms').single['route'], 'lookups');
    expect(rows(shown, 'exceptions').single['message'], contains('boom'));
    expect([
      for (final query in rows(shown, 'slow_queries')) '${query['sql']}',
    ], contains(contains('"jobs"')));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
