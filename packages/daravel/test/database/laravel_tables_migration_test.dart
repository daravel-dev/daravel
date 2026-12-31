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
