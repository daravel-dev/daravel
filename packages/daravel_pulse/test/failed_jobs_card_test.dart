import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:daravel_pulse/src/failed_jobs.dart';
import 'package:test/test.dart';

/// What the card of the failed jobs reads: the page asks every few seconds,
/// and `failed_jobs` can hold a great many, each with its payload and trace.
void main() {
  late Directory dir;
  late Application app;
  final now = DateTime.utc(2026, 12, 29, 12, 5);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_pulse_failed_');
    Clock.fake(now);
    Pulse.auth((_) => true);
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_LEVEL': 'emergency',
          'QUEUE_CONNECTION': 'database',
        })
        .withPulse()
        .withMigrations(const [CreateJobsTable()])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    Pulse.auth(null);
    Clock.restore();
    await app.shutdown();
    Container.setRoot(null);
    dir.deleteSync(recursive: true);
  });

  /// Failed jobs with the ids of [ids], the time of each by its [age].
  Future<void> fail(Iterable<int> ids, Duration Function(int id) age) =>
      app.run(() async {
        final rows = [
          for (final id in ids)
            {
              'id': id,
              'uuid': 'uuid-$id',
              'connection': 'database',
              'queue': 'default',
              'payload': jsonEncode({'displayName': 'job-$id'}),
              'exception': 'StateError: $id\n#0 main',
              'failed_at': now.subtract(age(id)),
            },
        ];
        for (var i = 0; i < rows.length; i += 100) {
          await DB
              .table('failed_jobs')
              .insert(rows.sublist(i, (i + 100).clamp(0, rows.length)));
        }
      });

  Future<Map<String, Object?>> card() async {
    final response = await app.handle(Request.fake(path: '/pulse/api/stats'));
    final page = jsonDecode(await response.bodyText()) as Map<String, Object?>;
    return page['failed_jobs']! as Map<String, Object?>;
  }

  List<Object?> names(Map<String, Object?> card) => [
    for (final job in card['recent']! as List<Object?>) (job! as Map)['job'],
  ];

  test('the page does not read all of them', () async {
    await fail(Iterable.generate(700, (i) => i + 1), (_) => Duration.zero);
    final statements = <String>[];
    app.container.make<DatabaseManager>().listen((QueryExecuted query) {
      if (query.sql.contains('failed_jobs')) {
        statements.add(query.sql.toLowerCase());
      }
    });
    final shown = await card();
    expect(shown, containsPair('count', 500));
    expect(shown, containsPair('more', true));
    expect(names(shown), [
      'job-700',
      'job-699',
      'job-698',
      'job-697',
      'job-696',
    ]);
    for (final statement in statements.where((sql) => sql.contains('*)'))) {
      expect(statement, contains('count('));
    }
    expect(
      statements.where((sql) => sql.startsWith('select *')),
      everyElement(contains(' limit ')),
    );
  });

  test('nor does a count go on past what the card says', () async {
    await fail([
      ..._ids(1500),
      for (var id = 1000001; id < 1000006; id++) id,
    ], (_) => Duration.zero);
    final counts = <String>[];
    app.container.make<DatabaseManager>().listen((QueryExecuted query) {
      final sql = query.sql.toLowerCase();
      if (sql.contains('failed_jobs') && sql.contains('count(')) {
        counts.add(sql);
      }
    });
    final shown = await card();
    expect(shown, containsPair('count', 500));
    expect(shown, containsPair('more', true));
    expect(counts, isNotEmpty);
    expect(counts, everyElement(contains(' limit ')));
  });

  test('those of the period are counted, the newest shown', () async {
    await fail(
      Iterable.generate(300, (i) => i + 1),
      (id) => Duration(minutes: id > 290 ? 300 - id : 120),
    );
    final shown = await card();
    expect(shown, containsPair('count', 10));
    expect(shown, containsPair('more', false));
    expect(names(shown), [
      'job-300',
      'job-299',
      'job-298',
      'job-297',
      'job-296',
    ]);
  });

  group('a store that can page', () {
    /// The jobs with the ids of [ids], those from [first] on in the period.
    Future<(_Pages, Map<String, Object?>)> read(
      Iterable<int> ids, {
      int first = 0,
    }) async {
      final store = _Pages([
        for (final id in ids)
          _failed(id, now.subtract(Duration(hours: id < first ? 2 : 0))),
      ]);
      final shown = await FailedJobsCard.read(
        store,
        from: now.subtract(const Duration(hours: 1)),
      );
      return (store, shown);
    }

    for (final (what, ids, first, count) in <(String, Iterable<int>, int, int)>[
      ('none', const [], 0, 0),
      ('one', const [7], 0, 1),
      ('none in the period', _ids(5000), 6000, 0),
      ('exactly as many as are counted', _ids(500), 0, 500),
      ('one more', _ids(501), 0, 501),
      ('a great many', _ids(100000), 0, 501),
      ('a great many before the period', _ids(100000), 99900, 101),
      ('the period begins between two reads', _ids(3000), 2664, 337),
      ('ids three apart', _ids(400).map((id) => id * 3), 0, 400),
      ('a few old ones far below', [..._ids(20), 1 << 40], 0, 21),
      ('many far below', [..._ids(5000), 1 << 40], 0, 501),
      ('ids as high as they go', const [1, 0x7fffffffffffffff], 0, 2),
    ]) {
      test('is counted right: $what', () async {
        final (store, shown) = await read(ids, first: first);
        expect(shown['count'], count > 500 ? 500 : count);
        expect(shown['more'], count > 500);
        final newest = [
          for (final id in ids.toList().reversed.take(5))
            if (id >= first) 'job-$id',
        ];
        expect(names(shown), newest);
        expect(store.payloads, lessThanOrEqualTo(170));
        // The search for a gap of a million million ids takes its steps.
        final gap = ids.isNotEmpty && ids.last >= 1 << 40;
        expect(store.queries, lessThanOrEqualTo(gap ? 60 : 25));
      });
    }
  });

  test('a store that cannot is read whole', () async {
    final shown = await FailedJobsCard.read(
      _Whole([for (final id in _ids(700).toList().reversed) _failed(id, now)]),
      from: now.subtract(const Duration(hours: 1)),
    );
    expect(shown, containsPair('count', 700));
    expect(shown, containsPair('more', false));
    expect(names(shown), hasLength(5));
  });
}

Iterable<int> _ids(int count) => Iterable.generate(count, (i) => i + 1);

FailedJob _failed(int id, DateTime at) => FailedJob(
  id: id,
  uuid: 'uuid-$id',
  connection: 'database',
  queue: 'default',
  payload: '{"displayName":"job-$id"}',
  exception: 'StateError: $id\n#0 main',
  failedAt: at,
);

base class _Whole implements FailedJobProvider {
  _Whole(this.jobs);

  final List<FailedJob> jobs;

  @override
  Future<List<FailedJob>> all() async => jobs;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Counts what is asked of it; its [jobs] are by id.
final class _Pages extends _Whole implements FailedJobPages {
  _Pages(super.jobs);

  int queries = 0;
  int payloads = 0;

  Iterable<FailedJob> _between(int after, int upTo) {
    if (after < 0 || after >= upTo) {
      throw RangeError('no range: $after to $upTo');
    }
    return jobs.where(
      (job) => (job.id as int) > after && (job.id as int) <= upTo,
    );
  }

  @override
  Future<List<FailedJob>> all() => throw StateError('read whole');

  @override
  Future<int?> lastId({String? queue}) async {
    queries++;
    return jobs.isEmpty ? null : jobs.last.id as int;
  }

  @override
  Future<List<FailedJob>> page({
    required int after,
    required int upTo,
    int limit = 500,
    String? queue,
  }) async {
    queries++;
    final page = _between(after, upTo).take(limit).toList();
    payloads += page.length;
    return page;
  }

  @override
  Future<int> countBetween({
    required int after,
    required int upTo,
    String? queue,
  }) async {
    queries++;
    return _between(after, upTo).length;
  }
}
