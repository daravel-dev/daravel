import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// SQLite always; PostgreSQL and MySQL / MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`, in databases made for each test and dropped after.
void main() {
  for (final (name, url) in [
    ('sqlite', null),
    ('pgsql', Platform.environment['DARAVEL_TEST_PG']),
    ('mysql', Platform.environment['DARAVEL_TEST_MYSQL']),
  ]) {
    if (name == 'sqlite' || (url != null && url.isNotEmpty)) {
      group(name, () => _tests(url));
    }
  }
}

const _drivers = <String, DatabaseDriverFactory>{
  'mysql': MySqlDriver.fromConfig,
  'mariadb': MySqlDriver.fromConfig,
};

const _tables = [
  'daravel_pulse_entries',
  'daravel_pulse_leases',
  'daravel_pulse_minutes',
  'daravel_pulse_workers',
];

ConnectionConfig _connection(String spec) => connectionFromSpec(
  spec,
  const DatabaseConfig(defaultConnection: 'none', connections: {}),
  basePath: '/',
);

/// [body] with a manager of the database [spec] alone.
Future<T> _at<T>(
  String spec,
  Future<T> Function(DatabaseManager db) body,
) async {
  final db = DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'at',
      connections: {'at': _connection(spec)},
    ),
    drivers: _drivers,
  );
  try {
    return await body(db);
  } finally {
    await db.closeAll();
  }
}

/// The tables but the `migrations` ledger.
Future<List<String>> _tablesOf(DatabaseManager db, [String? connection]) async {
  final tables = await SchemaBuilder(await db.executor(connection)).getTables();
  return tables.where((table) => table != 'migrations').toList()..sort();
}

Future<void> _seed(DatabaseManager db, [String? connection]) =>
    db.table('daravel_pulse_minutes', connection: connection).insert({
      'instance': 'web-1',
      // One that Pulse does not remove as old.
      'minute': DateTime.now().millisecondsSinceEpoch ~/ 60000,
      'requests': 2,
      'errors': 0,
      'slow': 0,
      'micros': 3,
    });

void _tests(String? url) {
  late Directory dir;
  late String main;
  late String pulse;
  var made = 0;

  Future<String> database() async {
    final name = 'daravel_pulse_${pid}_${made++}';
    if (url == null) {
      return 'sqlite:${dir.path}/$name.sqlite';
    }
    await _at(url, (db) => db.unprepared('CREATE DATABASE $name'));
    addTearDown(() => _at(url, (db) => db.unprepared('DROP DATABASE $name')));
    return Uri.parse(url).replace(path: '/$name').toString();
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('pulse_tools_');
    addTearDown(() => dir.deleteSync(recursive: true));
    main = await database();
    pulse = await database();
  });

  /// How an application names the connection of the tables.
  const bySetting = ('pulse', CreatePulseTables());
  const byArgument = ('', CreatePulseTables(connection: 'pulse'));

  Application Function() app(
    (String setting, CreatePulseTables migration) how,
  ) =>
      () => Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'main',
            'LOG_CHANNEL': 'null',
            'PULSE_STORAGE_DRIVER': 'database',
            'PULSE_STORAGE_ALLOW_SQLITE': 'true',
            'PULSE_DB_CONNECTION': how.$1,
          })
          .withLogLevel(LogLevel.warning)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
          .withDatabaseConnection('main', (_) => _connection(main))
          .withDatabaseConnection('pulse', (_) => _connection(pulse))
          .withPulse()
          .withMigrations([how.$2])
          .create();

  Future<T> within<T>(
    Application Function() createApp,
    Future<T> Function(DatabaseManager db) body,
  ) async {
    final app = createApp();
    await app.boot();
    try {
      return await app.run(() => body(App.make<DatabaseManager>()));
    } finally {
      await app.shutdown();
    }
  }

  Future<(int, String)> run(Command<int> command, List<String> args) async {
    // ignore: close_sinks (the zone's, never opened)
    final out = _Capture();
    final runner = CommandRunner<int>('dartisan', 'test')..addCommand(command);
    final code = await IOOverrides.runZoned<Future<int?>>(
      () => runner.run([command.name, ...args]),
      stdout: () => out,
      stderr: () => out,
    );
    return (code ?? 0, '${out.text}');
  }

  for (final (name, how) in [
    ('PULSE_DB_CONNECTION', bySetting),
    ('CreatePulseTables(connection:)', byArgument),
  ]) {
    group(name, () {
      test('db:transfer from the connection of the tables: made on the '
          'target, and the rows arrive', () async {
        await within(app(how), (db) async {
          await App.make<Migrator>().run();
          expect(await _tablesOf(db, 'pulse'), _tables);
          expect(await _tablesOf(db), isEmpty);
          await _seed(db, 'pulse');
        });
        final target = await database();
        final (code, out) = await run(DbTransferCommand(app(how)), [
          '--from=pulse',
          '--to=$target',
        ]);
        expect(code, 0, reason: out);
        expect(await _at(target, _tablesOf), _tables, reason: out);
        for (final side in [pulse, target]) {
          expect(
            await _at(side, (db) => db.table('daravel_pulse_minutes').count()),
            1,
            reason: out,
          );
        }
      });

      test(
        'db:transfer makes nothing on a connection it was not given',
        () async {
          // Nobody has made a table there: the source is empty, and is there.
          expect(await _at(main, _tablesOf), isEmpty);
          final target = await database();
          final (code, out) = await run(DbTransferCommand(app(how)), [
            '--from=main',
            '--to=$target',
          ]);
          expect(code, 0, reason: out);
          expect(await _at(pulse, _tablesOf), isEmpty);
          expect(await _at(target, _tablesOf), _tables);
        },
      );

      test('schema:diff compares the tables on their connection, and names '
          'them on the default one', () async {
        await within(app(how), (_) => App.make<Migrator>().run());
        final (there, said) = await run(SchemaDiffCommand(app(how)), [
          '--connection=pulse',
        ]);
        expect(there, 0, reason: said);
        final (code, out) = await run(SchemaDiffCommand(app(how)), []);
        expect(code, 0, reason: out);
        expect(
          out,
          contains('daravel_pulse_minutes: on the connection [pulse] ($name)'),
        );
        await _at(
          pulse,
          (db) => db.unprepared('DROP TABLE daravel_pulse_minutes'),
        );
        final (missing, told) = await run(SchemaDiffCommand(app(how)), [
          '--connection=pulse',
        ]);
        expect(missing, 1, reason: told);
        expect(told, contains('daravel_pulse_minutes'));
      });
    });
  }

  test('schema:diff works when PULSE_DB_CONNECTION names the default '
      'connection', () async {
    const how = ('main', CreatePulseTables());
    await within(app(how), (_) => App.make<Migrator>().run());
    final (code, out) = await run(SchemaDiffCommand(app(how)), []);
    expect(code, 0, reason: out);
    expect(out, contains("matches the migrations' schema"));
  });

  if (url != null) {
    test('schema:diff of an SQLite default connection, with Pulse on a '
        'server', () async {
      main = 'sqlite:${dir.path}/main.sqlite';
      Application createApp() => Application.configure(basePath: dir.path)
          .withEnv(const {
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'main',
            'LOG_CHANNEL': 'null',
            'PULSE_STORAGE_DRIVER': 'database',
            'PULSE_DB_CONNECTION': 'pulse',
          })
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
          .withDatabaseConnection('main', (_) => _connection(main))
          .withDatabaseConnection('pulse', (_) => _connection(pulse))
          .withPulse()
          .withMigrations(const [CreatePulseTables()])
          .create();
      await within(createApp, (_) => App.make<Migrator>().run());
      final (code, out) = await run(SchemaDiffCommand(createApp), []);
      expect(code, 0, reason: out);
    });
  }

  test(
    'a PULSE_DB_CONNECTION that is not configured is still refused',
    () async {
      final refused = app(('typo', const CreatePulseTables()))();
      await expectLater(
        refused.boot(),
        throwsA(
          isA<ConfigException>().having(
            (e) => '$e',
            'text',
            contains('[typo]'),
          ),
        ),
      );
      await refused.shutdown();
    },
  );

  test('a rollback leaves a table with rows on another connection, and drops '
      'the empty ones', () async {
    await within(app(bySetting), (db) async {
      final logs = Log.spy();
      final migrator = App.make<Migrator>();
      await migrator.run();
      await _seed(db, 'pulse');
      await migrator.rollback();
      expect(await _tablesOf(db, 'pulse'), ['daravel_pulse_minutes']);
      expect(
        await db.table('daravel_pulse_minutes', connection: 'pulse').count(),
        1,
      );
      final said = logs.records.single.message;
      expect(
        said,
        contains('[daravel_pulse_minutes] on the connection [pulse]'),
      );
      expect(said, contains('DROP TABLE'));

      logs.records.clear();
      await migrator.run();
      expect(await _tablesOf(db, 'pulse'), _tables);
      await db.table('daravel_pulse_minutes', connection: 'pulse').delete();
      await migrator.rollback();
      expect(await _tablesOf(db, 'pulse'), isEmpty);
      expect(logs.records, isEmpty);
    });
  });

  test('on the default connection a rollback drops the tables with their '
      'rows', () async {
    await within(app(('', const CreatePulseTables())), (db) async {
      await App.make<Migrator>().run();
      await _seed(db);
      await App.make<Migrator>().rollback();
      expect(await _tablesOf(db), isEmpty);
    });
  });
}

final class _Capture implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  Encoding encoding = utf8;

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
