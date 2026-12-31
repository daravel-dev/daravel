// failed_jobs shared with a Laravel application: `queue:retry` on one side
// takes the jobs of both (bench/interop/laravel_tables.sh asks a real one).
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _ran = [];

final class _Plain extends Job {
  const _Plain();

  @override
  String get jobName => 'plain';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => _ran.add('plain');
}

/// What Laravel 12 stores for a job without `$tries` and `$timeout`.
String _laravel(
  String uuid, {
  int? retryUntil,
  int? createdAt,
  int? attempts,
}) => jsonEncode({
  'uuid': uuid,
  'displayName': r'App\Jobs\SendInvoice',
  'job': r'Illuminate\Queue\CallQueuedHandler@call',
  'maxTries': null,
  'maxExceptions': null,
  'failOnTimeout': false,
  'backoff': '5,10',
  'timeout': null,
  'retryUntil': retryUntil,
  'data': {
    'commandName': r'App\Jobs\SendInvoice',
    'command': 'O:20:"App\\Jobs\\SendInvoice":0:{}',
    'batchId': 'b1',
  },
  'createdAt': ?createdAt,
  'attempts': ?attempts,
  'illuminate:log:context': {
    'data': {'tenant': 's:1:"7";'},
    'hidden': <Object?>[],
  },
  'delay': null,
}).replaceAll('/', r'\/');

void main() {
  late Directory base;
  late Application app;

  setUp(() async {
    _ran.clear();
    base = Directory.systemTemp.createTempSync('daravel_laravel_failed');
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'database',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateCacheTable(), CreateJobsTable()])
        .withJobs([JobDefinition('plain', (_) => const _Plain())])
        .withRouting(web: (_) {})
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<void> fail(String payload, {String connection = 'database'}) =>
      DB.table('failed_jobs').insert({
        'uuid': (jsonDecode(payload) as Map)['uuid'],
        'connection': connection,
        'queue': 'default',
        'payload': payload,
        'exception': 'RuntimeException',
      });

  Future<List<Object?>> payloads(String table) async => [
    for (final row in await DB.table(table).orderBy('id').get()) row['payload'],
  ];

  QueueManager manager() => App.make<QueueManager>();

  test('a job of Laravel goes back as Laravel wrote it', () async {
    await app.run(() async {
      final payload = _laravel('l1', createdAt: 1000);
      await fail(payload);
      expect((await manager().retryFailed('l1'))?.uuid, 'l1');
      expect(await payloads('jobs'), [payload]);
      expect(await payloads('failed_jobs'), isEmpty);
    });
  });

  test('its attempts and its retry window start again', () async {
    await app.run(() async {
      Clock.fake(DateTime.utc(2026, 12, 31));
      addTearDown(Clock.restore);
      final now = DateTime.utc(2026, 12, 31).millisecondsSinceEpoch ~/ 1000;
      await fail(
        _laravel('l1', createdAt: 1000, retryUntil: 1600, attempts: 3),
      );
      // Before Laravel 12 nothing says when the window began.
      await fail(_laravel('l2', retryUntil: 1600));
      expect((await manager().retryAllFailed()).retried, ['l1', 'l2']);
      final [first, second] = [
        for (final payload in await payloads('jobs'))
          jsonDecode(payload! as String) as Map<String, Object?>,
      ];
      expect(first['retryUntil'], now + 600);
      expect(first['attempts'], 0);
      expect(first['daravel:retryWindow'], 600);
      const changed = {'retryUntil', 'attempts', 'daravel:retryWindow'};
      expect(
        {...first}..removeWhere((k, _) => changed.contains(k)),
        {...second, 'uuid': 'l1', 'createdAt': 1000}..remove('retryUntil'),
      );
      expect(second['retryUntil'], 1600);
    });
  });

  test('a second retry gives the window of the first', () async {
    await app.run(() async {
      addTearDown(Clock.restore);
      Clock.fake(DateTime.utc(2026, 12, 31));
      await fail(_laravel('l1', createdAt: 1000, retryUntil: 1600));
      await manager().retryFailed('l1');
      final [first] = await payloads('jobs');
      await DB.table('jobs').delete();

      Clock.fake(DateTime.utc(2027));
      await fail(first! as String);
      await manager().retryFailed('l1');
      final [second] = await payloads('jobs');
      final job = jsonDecode(second! as String) as Map<String, Object?>;
      expect(
        job['retryUntil'],
        DateTime.utc(2027).millisecondsSinceEpoch ~/ 1000 + 600,
      );
      expect(job['createdAt'], 1000);
    });
  });

  test('one that this application has no table of Laravel for stays, and the '
      'others are retried', () async {
    await app.run(() async {
      await fail(_laravel('l1'), connection: 'memory');
      await fail(_laravel('l2'), connection: 'sqs');
      await fail(
        jsonEncode({'uuid': 'd1', 'job': 'plain', 'data': <String, Object?>{}}),
      );
      final result = await manager().retryAllFailed();
      expect(result.retried, ['d1']);
      expect([for (final job in result.skipped) job.uuid], ['l1', 'l2']);
      expect(await payloads('failed_jobs'), hasLength(2));
      await expectLater(
        manager().retryFailed('l1'),
        throwsA(isA<ForeignJobException>()),
      );
    });
  });

  test('one whose connection is not in the configuration any more stays, and '
      'the others are retried', () async {
    await app.run(() async {
      String own(String uuid) => jsonEncode({
        'uuid': uuid,
        'job': 'plain',
        'data': <String, Object?>{},
      });
      await fail(own('d1'), connection: 'renamed');
      await fail(own('d2'));
      final result = await manager().retryAllFailed();
      expect(result.retried, ['d2']);
      expect(result.skipped.single.uuid, 'd1');
      expect(result.skipped.single.reason, contains('renamed'));
      expect(await payloads('jobs'), hasLength(1));
      expect(await payloads('failed_jobs'), [own('d1')]);
    });
  });

  test("a job without data runs after Laravel's queue:retry, which writes its "
      '{} as []', () async {
    await app.run(() async {
      await Queue.push(const _Plain());
      final [payload] = await payloads('jobs');
      expect(payload, contains('"data":{}'));
      await DB.table('jobs').update({
        'payload': '$payload'.replaceAll('"data":{}', '"data":[]'),
      });
      await QueueWorker(manager())
          .run(const WorkerOptions(stopWhenEmpty: true));
      expect(_ran, ['plain']);
      expect(await payloads('failed_jobs'), isEmpty);
    });
  });
}
