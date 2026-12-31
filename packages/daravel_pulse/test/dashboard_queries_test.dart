import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// How often one load of the page asks the database, for each of its ranges:
/// a dashboard that warns of repeated queries does not repeat its own.
/// SQLite always; PostgreSQL and MySQL or MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`.
void main() {
  group('sqlite', _tests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => _tests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => _tests(databaseUrl: mysql), tags: 'integration');
  }
}

void _tests({String? databaseUrl}) {
  late Directory dir;
  late Application app;

  /// Makes the tables of Pulse anew.
  Future<void> remake() => app.run(() async {
    final schema = await Schema.builder();
    for (final table in CreatePulseTables.tables) {
      await schema.dropIfExists(table);
    }
    if (await schema.hasTable('migrations')) {
      await DB
          .table('migrations')
          .where('migration', const CreatePulseTables().name)
          .delete();
    }
    await App.make<Migrator>().run();
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_pulse_page_');
    Pulse.auth((_) => true);
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          if (databaseUrl == null)
            'DB_DATABASE': '${dir.path}/app.sqlite'
          else
            'DB_URL': databaseUrl,
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          if (databaseUrl == null) 'PULSE_STORAGE_ALLOW_SQLITE': 'true',
          // It records nothing of its own meanwhile.
          'PULSE_SLOW_QUERIES_THRESHOLD': '600000',
          'PULSE_POOL_WAIT_THRESHOLD': '600000',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withPulse()
        .withMigrations(const [CreatePulseTables()])
        .create();
    await app.boot();
    await remake();
  });
  tearDown(() async {
    Pulse.auth(null);
    await app.shutdown();
    Container.setRoot(null);
    dir.deleteSync(recursive: true);
  });

  test('this file leaves the migrations of others alone', () async {
    // A name that is nobody's, also on a server that others use.
    final other =
        'daravel_pulse_test_${pid}_${DateTime.now().microsecondsSinceEpoch}';
    addTearDown(
      () => app.run(
        () => DB.table('migrations').where('migration', other).delete(),
      ),
    );
    await app.run(
      () => DB.table('migrations').insert({'migration': other, 'batch': 1}),
    );
    await remake();
    await app.run(
      () async => expect(
        await DB.table('migrations').where('migration', other).count(),
        1,
      ),
    );
  });

  /// What one load of the page asks, but for the first write, which also
  /// removes old rows (once a minute). It is waited for here: the page would
  /// go on after two seconds, and a slow one would end in the load counted.
  Future<List<String>> asked(String period) async {
    final statements = <String>[];
    Future<void> load() async {
      final response = await app.handle(
        Request.fake(path: '/pulse/api/stats?period=$period'),
      );
      expect(response.status, 200);
    }

    Clock.fake(DateTime.now());
    addTearDown(Clock.restore);
    final recorder = app.container.make<PulseRecorder>();
    await app.run(() => App.make<PulseStorage>().store(recorder.takeChanges()));
    app.container.make<DatabaseManager>().listen(
      (QueryExecuted query) =>
          statements.add(QueryTally.fingerprint(query.sql)),
    );
    await load();
    return statements;
  }

  for (final period in PulseSnapshot.windows.keys) {
    test('the page over $period asks five queries, none of them '
        'twice', () async {
      final statements = await asked(period);
      // This isolate's row (is it there, and its numbers), then the workers,
      // the minutes and the groups of every card.
      expect(statements, hasLength(5), reason: statements.join('\n'));
      expect(statements.toSet(), hasLength(5), reason: statements.join('\n'));
    });
  }

  test('what had no place in its ten minutes is counted on the page', () async {
    Clock.fake(DateTime.utc(2026, 12, 29, 12, 5));
    addTearDown(Clock.restore);
    final recorder = app.container.make<PulseRecorder>();
    for (var i = 0; i < recorder.maxGroups + 10; i++) {
      recorder.recordQuery('select $i', 'pgsql', const Duration(seconds: 2));
    }
    final response = await app.handle(Request.fake(path: '/pulse/api/stats'));
    final page = jsonDecode(await response.bodyText()) as Map<String, Object?>;
    expect(page['left_out'], {'slow_queries': 10});
    // The page falls back on this isolate when it cannot read the storage.
    final stored = await app.run(
      () => App.make<PulseStorage>().reports(
        from: Clock.now().subtract(const Duration(hours: 1)),
      ),
    );
    final snapshot = PulseSnapshot.build(
      stored,
      window: const Duration(hours: 1),
      now: Clock.now(),
    );
    expect(snapshot['left_out'], {'slow_queries': 10});
  });

  test('nor does the count of what one card left out take from '
      'another', () async {
    Clock.fake(DateTime.utc(2026, 12, 29, 12, 5));
    addTearDown(Clock.restore);
    final recorder = PulseRecorder(worker: 'w0');
    for (var i = 0; i < recorder.maxGroups + 10; i++) {
      recorder.recordJob('job-$i', 'default', const Duration(seconds: 2));
    }
    await app.run(() async {
      final storage = App.make<PulseStorage>();
      await storage.store(recorder.takeChanges());
      Clock.travel(const Duration(minutes: 10));
      for (var i = 0; i < recorder.maxGroups + 1; i++) {
        recorder.recordQuery('select $i', 'pgsql', const Duration(seconds: 2));
      }
      await storage.store(recorder.takeChanges());
      // The same from many other isolates.
      final row = (await DB
          .table('daravel_pulse_entries')
          .where('kind', 'like', 'left_out%')
          .orderBy('id', 'desc')
          .first())!;
      const cap = DatabasePulseStorage.maxEntriesPerKind;
      for (var i = 0; i < cap; i += 500) {
        await DB.table('daravel_pulse_entries').insert([
          for (var n = i; n < i + 500; n++)
            {
              'instance': 'web-$n#1',
              'bucket_at': row['bucket_at'],
              'kind': row['kind'],
              'data': row['data'],
            },
        ]);
      }
      final snapshot = PulseSnapshot.build(
        await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 1)),
        ),
        window: const Duration(hours: 1),
        now: Clock.now(),
      );
      expect(snapshot['left_out'], {'jobs': 10, 'slow_queries': cap});
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a card with more entries than are read takes none from '
      'another', () async {
    await app.run(() async {
      final now = Clock.now().millisecondsSinceEpoch;
      final width = PulseRecorder.bucket.inMilliseconds;
      final newest = now - now % width;
      Map<String, Object?> row(String kind, int at, int i) => {
        'instance': 'web-1#1',
        'bucket_at': at,
        'kind': kind,
        'data': jsonEncode({'key': '$kind$i', 'count': 1, 'last_at': at}),
      };
      const cap = DatabasePulseStorage.maxEntriesPerKind;
      final rows = [
        for (final kind in PulseRecorder.kinds)
          if (kind != 'queries') row(kind, newest - 5 * width, 0),
        for (var i = 0; i < cap + 500; i++) row('queries', newest, i),
      ];
      for (var i = 0; i < rows.length; i += 500) {
        await DB
            .table('daravel_pulse_entries')
            .insert(rows.sublist(i, (i + 500).clamp(0, rows.length)));
      }
      final reports = await App.make<PulseStorage>().reports(
        from: Clock.now().subtract(const Duration(hours: 24)),
      );
      int read(String kind) => [
        for (final report in reports)
          for (final bucket in report['buckets']! as List<Object?>)
            ...((bucket! as Map<String, Object?>)[kind] as List<Object?>?) ??
                const <Object?>[],
      ].length;
      expect(
        {for (final kind in PulseRecorder.kinds) kind: read(kind)},
        {
          for (final kind in PulseRecorder.kinds)
            kind: kind == 'queries' ? cap : 1,
        },
      );
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}
