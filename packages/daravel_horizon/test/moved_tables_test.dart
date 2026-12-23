import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

import 'support/servers.dart';

/// The tables of the three migrations that follow a setting's connection
/// (the fourth, the activity log's, is tested in its package).
const _horizon = [
  'horizon_job_counts',
  'horizon_job_tags',
  'horizon_jobs',
  'horizon_monitored_tags',
  'horizon_snapshots',
];
const _broadcasting = [
  'broadcast_cache',
  'broadcast_members',
  'broadcast_messages',
  'broadcast_servers',
];
const _tables = [..._broadcasting, ..._horizon, 'sessions'];

Map<String, String> _env = const {};
String _main = '';
String _second = '';

/// An application whose default connection is `main`, with one more,
/// `second`; top-level, as `withHorizon` needs.
Application createApp() => Application.configure(basePath: _env['BASE']!)
    .withEnv({
      'APP_ENV': 'testing',
      'APP_KEY': 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
      'DB_CONNECTION': 'main',
      'LOG_CHANNEL': 'null',
      'HORIZON_STORE': 'database',
      'HORIZON_ALLOW_SQLITE': 'true',
      'SESSION_DRIVER': 'database',
      'REVERB_SCALING_ENABLED': 'true',
      'REVERB_APP_ID': 'app',
      'REVERB_APP_KEY': 'key',
      'REVERB_APP_SECRET': 'secret',
      ..._env,
    })
    .withLogLevel(LogLevel.warning)
    .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
    .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
    .withDatabaseConnection('main', (_) => TestServer.connection(_main))
    .withDatabaseConnection('second', (_) => TestServer.connection(_second))
    .withBroadcasting()
    .withSession()
    .withMigrations(const [
      CreateBroadcastingTables(),
      CreateHorizonTables(),
      CreateSessionsTable(),
    ])
    .withHorizon(createApp: createApp)
    .create();

Map<String, String> _onto(String connection) => {
  'HORIZON_STORE_CONNECTION': connection,
  'SESSION_CONNECTION': connection,
  'REVERB_SCALING_CONNECTION': connection,
};

void main() {
  for (final server in TestServer.all) {
    group(server.name, () => _tests(server));
  }
}

void _tests(TestServer server) {
  late Directory dir;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('moved_tables_');
    addTearDown(() => dir.deleteSync(recursive: true));
    _env = {'BASE': dir.path, ..._onto('second')};
    _main = await server.database(dir);
    _second = await server.database(dir);
  });

  Future<T> within<T>(Future<T> Function(MemoryHandler logs) body) async {
    final app = createApp();
    await app.boot();
    try {
      return await app.run(() async => body(Log.spy()));
    } finally {
      await app.shutdown();
    }
  }

  /// The tables on [connection] but the `migrations` ledger.
  Future<List<String>> tablesOn(
    DatabaseManager db, [
    String? connection,
  ]) async {
    final tables = await SchemaBuilder(await db.executor(connection))
        .getTables();
    return tables.where((t) => t != 'migrations').toList()..sort();
  }

  /// One row in a table of each of the three migrations.
  Future<void> seed(DatabaseManager db, [String? connection]) async {
    await db.table('horizon_monitored_tags', connection: connection).insert({
      'tag': 'invoice:1',
    });
    await db.table('broadcast_servers', connection: connection).insert({
      'server': 'one',
      'seen_at': 1,
    });
    await db.table('sessions', connection: connection).insert([
      for (final id in ['a', 'b'])
        {'id': id, 'payload': 'x', 'last_activity': 1},
    ]);
  }

  /// How many rows [seed] left.
  Future<List<int>> counts(DatabaseManager db, [String? connection]) async => [
    for (final table in [
      'horizon_monitored_tags',
      'broadcast_servers',
      'sessions',
    ])
      await db.table(table, connection: connection).count(),
  ];

  /// [body] with a manager of the database [spec] alone.
  Future<T> at<T>(
    String spec,
    Future<T> Function(DatabaseManager db) body,
  ) async {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'at',
        connections: {'at': TestServer.connection(spec)},
      ),
      drivers: const {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    try {
      return await body(db);
    } finally {
      await db.closeAll();
    }
  }

  test('db:transfer from the connection of the tables: made on the target, '
      'and every row arrives', () async {
    await within((_) async {
      await App.make<Migrator>().run();
      await seed(App.make<DatabaseManager>(), 'second');
    });
    final target = await server.database(dir);
    final (code, out) = await runCommand(DbTransferCommand(createApp), [
      '--from=second',
      '--to=$target',
    ]);
    expect(code, 0, reason: out);
    expect(await at(target, tablesOn), _tables, reason: out);
    expect(await at(target, counts), [1, 1, 2], reason: out);
    expect(await at(_second, counts), [1, 1, 2]);
    // Nothing is left for a `migrate` there.
    expect(await at(target, (db) => db.table('migrations').count()), 3);
  });

  test(
    'db:transfer creates nothing on a connection it was not given',
    () async {
      final target = await server.database(dir);
      final (code, out) = await runCommand(DbTransferCommand(createApp), [
        '--from=main',
        '--to=$target',
      ]);
      expect(code, 0, reason: out);
      expect(await at(target, tablesOn), _tables, reason: out);
      expect(await at(_main, tablesOn), isEmpty);
      expect(await at(_second, tablesOn), isEmpty);
    },
  );

  test('a migrator of another database makes the table there, in its '
      'transaction', () async {
    final other = await server.database(dir);
    await within((_) async {
      await at(other, (db) async {
        final transactions = <TransactionEvent>[];
        db.listenTransactions(transactions.add);
        final migrator = Migrator(db, const [CreateSessionsTable()]);
        await migrator.run();
        expect(await tablesOn(db), ['sessions']);
        expect(transactions, isNotEmpty);
        await migrator.rollback();
        expect(await tablesOn(db), isEmpty);
        // As a tool or a test calls it, with a schema and no migrator.
        await const CreateSessionsTable().up(
          SchemaBuilder(await db.executor()),
        );
        expect(await tablesOn(db), ['sessions']);
      });
      expect(await tablesOn(App.make<DatabaseManager>(), 'second'), isEmpty);
    });
  });
}
