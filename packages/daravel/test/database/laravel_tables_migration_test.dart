// `dartisan migrate` on the database of a Laravel application: up to
// Laravel 10 its migrations of these tables have other names than Daravel's.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;
  const migrations = [CreateCacheTable(), CreateJobsTable()];
  const tables = ['cache', 'cache_locks', 'jobs', 'job_batches', 'failed_jobs'];

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  Future<List<String>> found() async => [
    for (final table in tables)
      if (await schema.hasTable(table)) table,
  ];

  test('the tables that are there are kept, the others are made', () async {
    // Laravel 10 with queue:table; it makes failed_jobs by itself.
    await schema.create('jobs', (table) {
      table.id();
      table.string('queue').index();
      table.longText('payload');
    });
    await db.table('jobs').insert({'queue': 'default', 'payload': '{}'});
    await schema.create('failed_jobs', (table) => table.id());

    expect(await Migrator(db, migrations).run(), hasLength(2));

    expect(await found(), tables);
    expect(await db.table('jobs').count(), 1);
  });

  test(
    'a rollback leaves the empty ones that a migration of Laravel made',
    () async {
      final migrator = Migrator(db, migrations);
      await migrator.install();
      for (final table in ['jobs', 'failed_jobs', 'cache', 'cache_locks']) {
        await schema.create(table, (table) => table.id());
      }
      for (final made in ['jobs', 'failed_jobs', 'cache']) {
        await db.table('migrations').insert({
          'migration': '2019_08_19_000000_create_${made}_table',
          'batch': 1,
        });
      }
      await migrator.run();

      expect(await migrator.rollback(), hasLength(2));

      // Laravel does not make them again: its migrations are recorded. Its
      // migration of `jobs` may be the one that makes `job_batches` as well.
      expect(await found(), tables);
    },
  );

  test("a rollback leaves the three of Laravel's one migration of jobs, under "
      'another date', () async {
    final migrator = Migrator(db, migrations);
    await migrator.install();
    for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
      await schema.create(table, (table) => table.id());
    }
    await db.table('migrations').insert({
      'migration': '2025_01_01_000000_create_jobs_table',
      'batch': 1,
    });
    await migrator.run();

    expect(await migrator.rollback(), hasLength(2));

    expect(await found(), ['jobs', 'job_batches', 'failed_jobs']);
  });

  test('a rollback leaves the empty notifications that a migration of Laravel '
      'made', () async {
    final migrator = Migrator(db, const [CreateNotificationsTable()]);
    await migrator.install();
    await schema.create('notifications', (table) => table.uuid('id').primary());
    await db.table('migrations').insert({
      'migration': '2024_05_06_000000_create_notifications_table',
      'batch': 1,
    });
    await migrator.run();

    expect(await migrator.rollback(), hasLength(1));

    expect(await schema.hasTable('notifications'), isTrue);
  });

  test('a rollback takes them although other tables have their names in '
      'theirs', () async {
    final migrator = Migrator(db, migrations);
    await migrator.install();
    for (final other in ['print_jobs', 'jobs_archive', 'cache_hits']) {
      await db.table('migrations').insert({
        'migration': '2025_01_01_000000_create_${other}_table',
        'batch': 1,
      });
    }
    await migrator.run();
    expect(await found(), tables);

    await migrator.rollback();
    expect(await found(), isEmpty);
  });

  for (final made in [
    // Pennant publishes its migration under the date of that day since
    // Laravel 11, and under this very name before.
    '2025_01_01_000000_create_features_table',
    const CreateFeaturesTable().name,
  ]) {
    test('the features that $made of Pennant made are kept', () async {
      final migrator = Migrator(db, const [CreateFeaturesTable()]);
      await migrator.install();
      await const CreateFeaturesTable().up(schema);
      await db.table('migrations').insert({'migration': made, 'batch': 1});
      await db.table('features').insert({
        'name': 'new-api',
        'scope': 'App\\Models\\User|1',
        'value': 'true',
      });

      await migrator.run();
      expect(await db.table('features').count(), 1);

      expect(await migrator.rollback(), hasLength(1));
      expect(await db.table('features').count(), 1);
      expect(await migrator.run(), hasLength(1));
    });
  }

  test('migrate names the uuid that failed_jobs has only since Laravel 8, and '
      'what it gives to add it works', () async {
    await schema.create('failed_jobs', (table) {
      table.id();
      table.text('connection');
      table.text('queue');
      table.longText('payload');
      table.longText('exception');
      table.timestamp('failed_at').useCurrent();
    });
    await db.table('failed_jobs').insert({
      'connection': 'redis',
      'queue': 'default',
      'payload': '{}',
      'exception': 'e',
    });
    final told = <String>[];
    Future<void> migrate() => IOOverrides.runZoned(
      Migrator(db, migrations).run,
      stderr: () => _Told(told),
    );

    await migrate();

    expect(told.single, allOf(contains('[failed_jobs]'), contains('[uuid]')));
    // The row that is there has none, so the column takes NULL.
    for (final statement in told.single.split('run: ').last.split('; ')) {
      await (await db.executor()).execute(statement);
    }
    told.clear();
    await migrate();
    expect(told, isEmpty);
    expect(await db.table('failed_jobs').whereNull('uuid').count(), 1);
  });

  test("a failed job of Laravel's driver `database`, which writes no uuid, is "
      'named by its row id', () async {
    await Migrator(db, migrations).run();
    await schema.table('failed_jobs', (table) {
      table.string('uuid').nullable().change();
    });
    await db.table('failed_jobs').insert({
      'connection': 'redis',
      'queue': 'default',
      'payload': '{}',
      'exception': 'e',
    });
    final failed = DatabaseFailedJobProvider(db);

    final job = (await failed.all()).single;

    expect(job.uuid, '1');
    expect((await failed.find(job.uuid))?.id, 1);
  });

  test('migrate names what each of them lacks, and how to add it', () async {
    for (final sql in [
      'CREATE TABLE cache (key TEXT PRIMARY KEY, expiration INTEGER)',
      'CREATE TABLE cache_locks (key TEXT PRIMARY KEY, expiration INTEGER)',
      'CREATE TABLE jobs (id INTEGER PRIMARY KEY, queue TEXT, payload TEXT, '
          'attempts INTEGER, available_at INTEGER, created_at INTEGER)',
      // No batch is made here: only what pruning reads is asked for.
      'CREATE TABLE job_batches (id TEXT PRIMARY KEY, created_at INTEGER, '
          'finished_at INTEGER)',
    ]) {
      await db.statement(sql);
    }
    final told = <String>[];
    Future<void> migrate() => IOOverrides.runZoned(
      Migrator(db, migrations).run,
      stderr: () => _Told(told),
    );

    await migrate();

    expect(
      [
        for (final line in told)
          RegExp(r'\[(\w+)\] was made without (.*?), which')
              .firstMatch(line)
              ?.group(0),
      ],
      [
        for (final (table, column) in [
          ('cache', 'value'),
          ('cache_locks', 'owner'),
          ('jobs', 'reserved_at'),
          ('job_batches', 'cancelled_at'),
        ])
          '[$table] was made without [$column], which',
      ],
    );
    for (final line in told.toList()) {
      await db.statement(line.split('run: ').last);
    }
    told.clear();
    await migrate();
    expect(told, isEmpty);
  });

  test('a rollback leaves those with rows', () async {
    final migrator = Migrator(db, migrations);
    await migrator.run();
    await db.table('cache').insert({'key': 'k', 'value': '1', 'expiration': 1});
    await db.table('failed_jobs').insert({
      'uuid': 'u',
      'connection': 'database',
      'queue': 'default',
      'payload': '{}',
      'exception': 'e',
    });

    await migrator.rollback();
    expect(await found(), ['cache', 'failed_jobs']);

    await migrator.run();
    expect(await found(), tables);
    await db.table('cache').delete();
    await db.table('failed_jobs').delete();
    await migrator.rollback();
    expect(await found(), isEmpty);
  });
}

/// A standard error that keeps its lines.
final class _Told implements Stdout {
  _Told(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
