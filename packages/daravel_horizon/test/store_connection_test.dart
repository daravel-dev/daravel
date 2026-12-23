import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _tables = [
  'horizon_jobs',
  'horizon_job_counts',
  'horizon_job_tags',
  'horizon_monitored_tags',
  'horizon_snapshots',
];

/// An application with a second connection, `horizon`; top-level, as
/// `withHorizon` needs.
Application storeApp([Map<String, String> env = const {}]) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'QUEUE_CONNECTION': 'database',
          'HORIZON_ALLOW_SQLITE': 'true',
          'HORIZON_STORE': 'database',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withLogLevel(LogLevel.warning)
        .withDatabaseConnection(
          'horizon',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: env.string('SECOND_DATABASE'),
          ),
        )
        .withMigrations(const [CreateJobsTable(), CreateHorizonTables()])
        .withHorizon(createApp: storeApp)
        .create();

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('horizon_store_connection_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> within(
    Map<String, String> env,
    Future<void> Function(MemoryHandler logs) body,
  ) async {
    final app = storeApp({
      'DB_DATABASE': p.join(dir.path, 'db.sqlite'),
      'SECOND_DATABASE': p.join(dir.path, 'horizon.sqlite'),
      ...env,
    });
    await app.boot();
    try {
      await app.run(() async => body(Log.spy()));
    } finally {
      await app.shutdown();
    }
  }

  Future<List<String>> tablesOn(String? connection) async {
    final schema = SchemaBuilder(
      await App.make<DatabaseManager>().executor(connection),
    );
    return [
      for (final table in _tables)
        if (await schema.hasTable(table)) table,
    ];
  }

  Future<void> record() async {
    final store = App.make<HorizonStore>() as DatabaseHorizonStore;
    await store.record(
      RecordedJob(
        uuid: 'one',
        name: 'SendReport',
        queue: 'default',
        status: 'completed',
        at: Clock.now().millisecondsSinceEpoch,
      ),
    );
    await store.flush();
  }

  const second = {'HORIZON_STORE_CONNECTION': 'horizon'};

  test('the migration makes the tables on HORIZON_STORE_CONNECTION, where the '
      'store writes, and takes them back there', () async {
    await within(second, (logs) async {
      await App.make<Migrator>().run();
      expect(await tablesOn('horizon'), _tables);
      expect(await tablesOn(null), isEmpty);
      await record();
      expect(await App.make<HorizonStore>().recent('completed'), hasLength(1));
      // It empties the default connection only, and runs the migration again.
      await App.make<Migrator>().fresh();
      expect(await tablesOn('horizon'), _tables);
      for (final table in _tables) {
        await DB.table(table, connection: 'horizon').delete();
      }
      await App.make<Migrator>().rollback();
      expect(await tablesOn('horizon'), isEmpty);
    });
  });

  test('tables an earlier release made on the default connection stay, and '
      'the log says what to run', () async {
    await within(const {}, (_) => App.make<Migrator>().run());
    await within(second, (logs) async {
      expect(await App.make<Migrator>().run(), isEmpty);
      await record();
      final said = logs.records.map((r) => r.message).join('\n');
      expect(said, contains('connection [horizon]'));
      expect(said, contains('dartisan migrate'));
      final sql = RegExp('`(delete from migrations [^`]*)`').firstMatch(said);
      expect(sql, isNotNull, reason: said);
      expect(await tablesOn(null), _tables);

      await DB.statement(sql![1]!);
      await App.make<Migrator>().run();
      expect(await tablesOn('horizon'), _tables);
      expect(await tablesOn(null), _tables);
      await record();
      expect(await App.make<HorizonStore>().recent('completed'), hasLength(1));
    });
  });

  test('HORIZON_STORE_CONNECTION of a store other than database is no '
      'database connection', () async {
    await within(
      {
        'HORIZON_STORE': 'process',
        'HORIZON_STORE_CONNECTION': 'a_redis_connection',
      },
      (logs) async {
        await App.make<Migrator>().run();
        expect(await tablesOn(null), _tables);
      },
    );
  });

  test(
    'without an application the migration runs on the schema it is given',
    () async {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/plain.sqlite',
            ),
          },
        ),
      );
      addTearDown(db.closeAll);
      final schema = SchemaBuilder(await db.executor());
      await const CreateHorizonTables().up(schema);
      expect(await schema.hasTable('horizon_jobs'), isTrue);
      await const CreateHorizonTables().down(schema);
      expect(await schema.hasTable('horizon_jobs'), isFalse);
    },
  );

  test('HORIZON_STORE_CONNECTION= is the default connection, and '
      'HORIZON_NAME= the default name', () async {
    await within({'HORIZON_STORE_CONNECTION': '', 'HORIZON_NAME': ''}, (
      logs,
    ) async {
      await App.make<Migrator>().run();
      expect(await tablesOn(null), _tables);
      await record();
      expect(await App.make<HorizonStore>().recent('completed'), hasLength(1));
      expect(
        App.make<ConfigRepository>().section<HorizonConfig>().name,
        isNull,
      );
    });
  });
}
