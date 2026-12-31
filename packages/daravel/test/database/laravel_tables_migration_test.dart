// `dartisan migrate` on the database of a Laravel application: up to
// Laravel 10 its migrations of these tables have other names than Daravel's.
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
