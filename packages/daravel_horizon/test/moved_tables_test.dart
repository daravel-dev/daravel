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

/// Another database, `third`: a copy of the default one, say.
String _third = '';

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
    .withDatabaseConnection('third', (_) => TestServer.connection(_third))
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
    _third = await server.database(dir);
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
      // Nobody has made a table there: the source is empty, and is there.
      expect(await at(_main, tablesOn), isEmpty);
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

  test('up makes the tables, and again changes nothing in them', () async {
    await within((_) async {
      final db = App.make<DatabaseManager>();
      await App.make<Migrator>().run();
      expect(await tablesOn(db, 'second'), _tables);
      expect(await tablesOn(db), isEmpty);
      await seed(db, 'second');
      // As after an earlier release, whose ledger row is deleted by hand.
      await db.table('migrations').delete();
      expect(await App.make<Migrator>().run(), hasLength(3));
      expect(await tablesOn(db, 'second'), _tables);
      expect(await counts(db, 'second'), [1, 1, 2]);
    });
  });

  test('a rollback drops the empty tables on their connection', () async {
    await within((logs) async {
      final db = App.make<DatabaseManager>();
      await App.make<Migrator>().run();
      await App.make<Migrator>().rollback();
      expect(await tablesOn(db, 'second'), isEmpty);
      expect(logs.records, isEmpty);
      // One already gone is no failure either.
      await App.make<Migrator>().run();
      await db.unprepared('DROP TABLE sessions', 'second');
      await App.make<Migrator>().rollback();
      expect(await tablesOn(db, 'second'), isEmpty);
    });
  });

  test('a rollback leaves an empty table that another application has '
      'recorded there under the same name', () async {
    await within((logs) async {
      final db = App.make<DatabaseManager>();
      await at(_second, (other) async {
        await Migrator(other, const [
          CreateBroadcastingTables(),
          CreateHorizonTables(),
          CreateSessionsTable(),
        ]).run();
      });
      await App.make<Migrator>().run();
      await App.make<Migrator>().rollback();
      // Also where the name of the migration does not tell those of its tables.
      expect(await tablesOn(db, 'second'), _tables);
    });
  });

  test('a rollback drops the empty tables on a second connection to the '
      'database of the migrations', () async {
    _second = _main;
    await within((logs) async {
      final db = App.make<DatabaseManager>();
      await App.make<Migrator>().run();
      expect(await tablesOn(db), _tables);
      await App.make<Migrator>().rollback();
      expect(await tablesOn(db), isEmpty);
    });
  });

  test('a rollback leaves a table with rows on another connection, and the '
      'log says how to drop it', () async {
    const kept = ['broadcast_servers', 'horizon_monitored_tags', 'sessions'];
    await within((logs) async {
      final db = App.make<DatabaseManager>();
      final migrator = App.make<Migrator>();
      await migrator.run();
      await seed(db, 'second');
      expect(await migrator.reset(), hasLength(3));
      expect(await tablesOn(db, 'second'), kept);
      expect(await counts(db, 'second'), [1, 1, 2]);
      expect(await db.table('migrations').count(), 0);
      final said = [for (final record in logs.records) record.message];
      expect(said, hasLength(3));
      final quote = server.name.startsWith('M') ? '`' : '"';
      for (final table in kept) {
        final line = said.singleWhere((text) => text.contains('[$table]'));
        expect(line, contains('connection [second]'));
        expect(line, contains('DROP TABLE $quote$table$quote'));
      }

      // `migrate` after it makes the others again, and the rows are there.
      await migrator.run();
      expect(await tablesOn(db, 'second'), _tables);
      expect(await counts(db, 'second'), [1, 1, 2]);

      // The statement of the log does it.
      logs.records.clear();
      await migrator.reset();
      for (final record in logs.records) {
        final sql = RegExp('DROP TABLE [^ ]+( CASCADE)?')
            .firstMatch(record.message)![0]!;
        await db.unprepared(sql, 'second');
      }
      expect(await tablesOn(db, 'second'), isEmpty);
    });
  });

  test('on the default connection a rollback drops the tables with their '
      'rows, but for the sessions, which may be of Laravel', () async {
    _env = {..._env, ..._onto('')};
    await within((logs) async {
      final db = App.make<DatabaseManager>();
      await App.make<Migrator>().run();
      await seed(db);
      await App.make<Migrator>().rollback();
      expect(await tablesOn(db), ['sessions']);
      expect(await db.table('sessions').count(), 2);
      expect(logs.records, isEmpty);
    });
  });

  group('the log says how to make a table that is missing', () {
    /// What is said when each of the three is used after [sql] on `second`.
    Future<({String horizon, String session, String relay})> said({
      required String horizon,
      required String session,
      required String relay,
    }) => within((logs) async {
      await App.make<Migrator>().run();
      final db = App.make<DatabaseManager>();
      for (final sql in [horizon, session, relay]) {
        await db.unprepared(sql, 'second');
      }
      String logged() {
        final text = logs.records.map((r) => r.message).join('\n');
        logs.records.clear();
        return text;
      }

      final store = App.make<HorizonStore>() as DatabaseHorizonStore;
      await store.record(
        const RecordedJob(
          uuid: 'one',
          name: 'SendReport',
          queue: 'default',
          status: 'completed',
          at: 1,
        ),
      );
      await store.flush();
      final ofHorizon = logged();
      await expectLater(
        App.make<SessionManager>().handler.read('one'),
        throwsA(isA<QueryException>()),
      );
      final ofSession = logged();
      final relaying = DatabaseBroadcastRelay(
        db,
        state: DatabaseChannelState(db, server: 'a', connection: 'second'),
        connection: 'second',
      );
      // It does not start without its place among the messages, and says why.
      Object? refused;
      try {
        await relaying.start((_, _) {});
      } on Object catch (error) {
        refused = error;
      }
      await relaying.close();
      return (horizon: ofHorizon, session: ofSession, relay: '$refused');
    });

    test('and nothing of the kind for a column', () async {
      final texts = await said(
        horizon: 'ALTER TABLE horizon_jobs RENAME COLUMN record TO renamed',
        session: 'ALTER TABLE sessions RENAME COLUMN id TO renamed',
        relay: 'ALTER TABLE broadcast_messages RENAME COLUMN id TO renamed',
      );
      expect(texts.horizon, contains('Horizon dropped 1 record(s)'));
      expect(texts.relay, contains('broadcast_messages'));
      for (final text in [texts.horizon, texts.session, texts.relay]) {
        expect(text, isNot(contains('delete from migrations')));
        expect(text, isNot(contains('dartisan migrate')));
      }
    });

    if (server.name == 'SQLite') {
      test('nor for a table that a view or a trigger misses', () async {
        final texts = await said(
          horizon:
              'CREATE TRIGGER t AFTER INSERT ON horizon_jobs '
              'BEGIN INSERT INTO gone VALUES (1); END',
          session:
              'DROP TABLE sessions; '
              'CREATE VIEW sessions AS SELECT * FROM gone',
          relay:
              'DROP TABLE broadcast_messages; '
              'CREATE VIEW broadcast_messages AS SELECT * FROM gone',
        );
        expect(texts.horizon, contains('no such table: main.gone'));
        expect(texts.relay, contains('no such table: main.gone'));
        for (final text in [texts.horizon, texts.session, texts.relay]) {
          expect(text, isNot(contains('delete from migrations')));
        }
      });
    }

    test(
      'nor for a schema',
      () => within((_) async {
        final db = App.make<DatabaseManager>();
        final error = await db
            .select('SELECT * FROM gone.horizon_jobs', const [], 'second')
            .then<Object?>((_) => null, onError: (Object error) => error);
        expect(error, isA<QueryException>());
        for (final table in ['horizon_jobs', 'gone.horizon_jobs']) {
          expect(
            // ignore: invalid_use_of_internal_member (the framework's own)
            db.missingTable(error, [table]),
            isNull,
          );
        }
      }),
    );

    test('by its name', () async {
      final texts = await said(
        horizon: 'DROP TABLE horizon_jobs',
        session: 'DROP TABLE sessions',
        relay: 'DROP TABLE broadcast_messages',
      );
      for (final (text, table, migration) in [
        (texts.horizon, 'horizon_jobs', const CreateHorizonTables().name),
        (texts.session, 'sessions', const CreateSessionsTable().name),
        (
          texts.relay,
          'broadcast_messages',
          const CreateBroadcastingTables().name,
        ),
      ]) {
        expect(text, contains('[$table] is missing on the connection'));
        expect(
          text,
          contains("`delete from migrations where migration = '$migration'`"),
        );
      }
    });
  });

  group('schema:diff', () {
    Future<(int, String)> diff([List<String> args = const []]) =>
        runCommand(SchemaDiffCommand(createApp), args);

    test('the settings name the default connection: the same schema', () async {
      _env = {..._env, ..._onto('main')};
      await within((_) => App.make<Migrator>().run());
      final (code, out) = await diff();
      expect(code, 0, reason: out);
      expect(out, contains("matches the migrations' schema"));
      await at(_main, (db) => db.statement('DROP TABLE sessions'));
      final (missing, said) = await diff();
      expect(missing, 1, reason: said);
      expect(said, contains('sessions'));
    });

    test('the settings name another connection: its tables are compared '
        'there, and named, not missed, on the default one', () async {
      await within((_) => App.make<Migrator>().run());
      final (code, out) = await diff();
      expect(code, 0, reason: out);
      expect(
        out,
        contains('sessions: on the connection [second] (SESSION_CONNECTION)'),
      );
      final (there, said) = await diff(['--connection=second']);
      expect(there, 0, reason: said);
      expect(said, isNot(contains('on the connection')));
      await at(_second, (db) => db.statement('DROP TABLE sessions'));
      final (missing, told) = await diff(['--connection=second']);
      expect(missing, 1, reason: told);
      expect(told, contains('sessions'));
      // Only read: the command made nothing on either.
      expect(await at(_main, tablesOn), isEmpty);
      expect(await at(_second, tablesOn), isNot(contains('sessions')));
    });

    /// `third` with every table but [without].
    Future<void> copy({String? without}) => within(
      (_) => at(_third, (db) async {
        await Migrator(db, App.make<Migrator>().migrations).run();
        if (without != null) {
          await db.statement('DROP TABLE $without');
        }
      }),
    );

    test('a setting that names the default connection counts as none: a table '
        'missing in the database of a URL is a difference', () async {
      _env = {..._env, ..._onto('main')};
      await within((_) => App.make<Migrator>().run());
      await copy();
      for (final url in [_main, _third]) {
        final (code, out) = await diff(['--connection=$url']);
        expect(code, 0, reason: out);
      }
      for (final url in [_main, _third]) {
        await at(url, (db) => db.statement('DROP TABLE sessions'));
        final (code, out) = await diff(['--connection=$url']);
        expect(code, 1, reason: out);
        expect(out, contains('1 difference(s)'));
        expect(out, isNot(contains('on the connection')));
      }
    });

    test('a setting that names another connection: only the default one, by '
        'its name, is right not to have the table', () async {
      await within((_) => App.make<Migrator>().run());
      // The default connection has none of the tables.
      for (final args in [
        <String>[],
        ['--connection=main'],
      ]) {
        final (code, out) = await diff(args);
        expect(code, 0, reason: out);
        expect(
          out,
          contains(
            'sessions: on the connection [second] (SESSION_CONNECTION), not '
            'counted here. To compare it there: --connection=second '
            '--tables=sessions',
          ),
        );
      }
      await copy(without: 'sessions');
      for (final connection in [_third, 'third']) {
        final (code, out) = await diff(['--connection=$connection']);
        expect(code, 1, reason: out);
        expect(out, contains('1 difference(s)'));
        expect(
          out,
          contains(
            'sessions: missing here; SESSION_CONNECTION puts it on the '
            'connection [second]. To compare it there: --connection=second '
            '--tables=sessions',
          ),
        );
        expect(out, isNot(contains('horizon_jobs:')));
      }
      // The database of the default connection, by its URL.
      final (code, out) = await diff([
        '--connection=$_main',
        '--tables=sessions',
      ]);
      expect(code, 1, reason: out);
      expect(out, contains('sessions: missing here; SESSION_CONNECTION'));
      // What the line says to run.
      final (there, said) = await diff([
        '--connection=second',
        '--tables=sessions',
      ]);
      expect(there, 0, reason: said);
    });

    if (server.name != 'SQLite') {
      test('the same server under another host name', () async {
        String other(String url) {
          final uri = Uri.parse(url);
          expect(uri.host, anyOf('127.0.0.1', 'localhost'));
          return uri
              .replace(
                host: uri.host == 'localhost' ? '127.0.0.1' : 'localhost',
              )
              .toString();
        }

        await within((_) => App.make<Migrator>().run());
        final (code, out) = await diff(['--connection=${other(_second)}']);
        expect(code, 0, reason: out);
        await at(_second, (db) => db.statement('DROP TABLE sessions'));
        final (missing, said) = await diff(['--connection=${other(_second)}']);
        expect(missing, 1, reason: said);
        // It is the database of that connection.
        expect(said, isNot(contains('puts it on')));

        // The default connection, which the settings name.
        _env = {..._env, ..._onto('main')};
        await within((_) async {
          await App.make<DatabaseManager>().table('migrations').delete();
          await App.make<Migrator>().run();
        });
        final (same, told) = await diff(['--connection=${other(_main)}']);
        expect(same, 0, reason: told);
        await at(_main, (db) => db.statement('DROP TABLE sessions'));
        final (lacks, line) = await diff(['--connection=${other(_main)}']);
        expect(lacks, 1, reason: line);
        expect(line, isNot(contains('on the connection')));
      });
    }
  });
}
