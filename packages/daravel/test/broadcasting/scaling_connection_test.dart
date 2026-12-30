import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;
import 'package:test/test.dart';

const _tables = [
  'broadcast_messages',
  'broadcast_members',
  'broadcast_servers',
  'broadcast_cache',
];

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('scaling_connection_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<Application> application(
    Map<String, String> env, {
    BroadcastAppProvider? apps,
  }) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_CHANNEL': 'null',
          'REVERB_SCALING_ENABLED': 'true',
          'REVERB_SCALING_POLL': '20ms',
          ...env,
        })
        .withDatabaseConnection(
          'relay',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/relay.sqlite',
          ),
        )
        .withBroadcasting(apps: apps)
        .withMigrations(const [CreateBroadcastingTables()])
        .create();
    await app.boot();
    return app;
  }

  Future<void> within(
    Map<String, String> env,
    Future<void> Function(MemoryHandler logs) body,
  ) async {
    final app = await application({
      'REVERB_APP_ID': 'app',
      'REVERB_APP_KEY': 'key',
      'REVERB_APP_SECRET': 'secret',
      ...env,
    });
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

  const second = {'REVERB_SCALING_CONNECTION': 'relay'};

  test('the migration makes the tables on REVERB_SCALING_CONNECTION, where '
      'the frames go, and takes them back there', () async {
    await within(second, (logs) async {
      await App.make<Migrator>().run();
      expect(await tablesOn('relay'), _tables);
      expect(await tablesOn(null), isEmpty);
      await Broadcast.send('posted', ['news'], const {'id': 1});
      expect(
        await DB.table('broadcast_messages', connection: 'relay').count(),
        1,
      );
      // It empties the default connection only, and runs the migration again.
      await App.make<Migrator>().fresh();
      expect(await tablesOn('relay'), _tables);
      await DB.table('broadcast_messages', connection: 'relay').delete();
      await App.make<Migrator>().rollback();
      expect(await tablesOn('relay'), isEmpty);
    });
  });

  test('a rollback there lets nobody write between its look and the '
      'drop', () async {
    await within(second, (logs) async {
      await App.make<Migrator>().run();
      final other = sqlite3.open('${dir.path}/relay.sqlite');
      addTearDown(other.close);
      final refused = <int>[];
      DB.listen((query) {
        if (query.sql == 'SELECT 1 FROM "broadcast_cache" LIMIT 1') {
          try {
            other.execute(
              'INSERT INTO broadcast_cache (channel, frame, expires_at) '
              "VALUES ('late', 'x', 1)",
            );
          } on SqliteException catch (error) {
            refused.add(error.resultCode);
          }
        }
      });
      await App.make<Migrator>().rollback();
      expect(refused, [5], reason: 'SQLITE_BUSY, or the row would be lost');
      expect(await tablesOn('relay'), isEmpty);
    });
  });

  test('tables an earlier release made on the default connection stay, and '
      'the log says what to run', () async {
    await within(const {}, (_) => App.make<Migrator>().run());
    await within(second, (logs) async {
      expect(await App.make<Migrator>().run(), isEmpty);
      final manager = App.make<DatabaseManager>();
      final errors = <Object>[];
      final relay = DatabaseBroadcastRelay(
        manager,
        state: DatabaseChannelState(manager, server: 'a', connection: 'relay'),
        connection: 'relay',
        onError: errors.add,
      );
      await relay.start((_, _) {});
      await relay.close();
      final said = '${errors.first}';
      expect(said, contains('connection [relay]'));
      final sql = RegExp('`(delete from migrations [^`]*)`').firstMatch(said);
      expect(sql, isNotNull, reason: said);

      await DB.statement(sql![1]!);
      await App.make<Migrator>().run();
      expect(await tablesOn(null), _tables);
      expect(await tablesOn('relay'), _tables);
    });
  });

  test('an unknown REVERB_SCALING_DRIVER stops the boot also when the applications '
      'come from a provider alone', () async {
    await expectLater(
      application(
        {'REVERB_SCALING_DRIVER': 'rediss'},
        apps: ListAppProvider(const [
          BroadcastApp(id: 'one', key: 'one', secret: 'secret'),
        ]),
      ),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('REVERB_SCALING_DRIVER=rediss'),
        ),
      ),
    );
  });
}
