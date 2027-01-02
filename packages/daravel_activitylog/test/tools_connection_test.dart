import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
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

void _tests(String? url) {
  late Directory dir;
  late String main;
  late String audit;
  var made = 0;

  Future<String> database() async {
    final name = 'daravel_audit_${pid}_${made++}';
    if (url == null) {
      return 'sqlite:${dir.path}/$name.sqlite';
    }
    await _at(url, (db) => db.unprepared('CREATE DATABASE $name'));
    addTearDown(() => _at(url, (db) => db.unprepared('DROP DATABASE $name')));
    return Uri.parse(url).replace(path: '/$name').toString();
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('activitylog_tools_');
    addTearDown(() => dir.deleteSync(recursive: true));
    main = await database();
    audit = await database();
  });

  Application createApp() => Application.configure(basePath: dir.path)
      .withEnv(const {
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'main',
        'LOG_CHANNEL': 'null',
        'ACTIVITY_LOGGER_DB_CONNECTION': 'audit',
      })
      .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
      .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
      .withDatabaseConnection('main', (_) => _connection(main))
      .withDatabaseConnection('audit', (_) => _connection(audit))
      .withActivityLog()
      .withMigrations(const [CreateActivityLogTable()])
      .create();

  Future<T> within<T>(Future<T> Function() body) async {
    final app = createApp();
    await app.boot();
    try {
      return await app.run(body);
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

  Future<List<String>> tables(DatabaseManager db) async =>
      SchemaBuilder(await db.executor()).getTables();

  test('db:transfer --from the connection of the log: the table is made on '
      'the target and the activities arrive', () async {
    await within(() async {
      await App.make<Migrator>().run();
      for (var i = 0; i < 3; i++) {
        await activity().withProperties({'n': i}).log('line $i');
      }
    });
    final target = await database();
    final (code, out) = await run(DbTransferCommand(createApp), [
      '--from=audit',
      '--to=$target',
    ]);
    expect(code, 0, reason: out);
    for (final side in [audit, target]) {
      expect(
        await _at(side, (db) => db.table('activity_log').count()),
        3,
        reason: out,
      );
    }
    expect(
      await _at(
        target,
        (db) => db.table('activity_log').orderBy('id').pluck('description'),
      ),
      ['line 0', 'line 1', 'line 2'],
    );
  });

  test(
    'db:transfer from another connection makes nothing on that of the log',
    () async {
      // Nobody has made a table there: the source is empty, and is there.
      expect(await _at(main, tables), isEmpty);
      final target = await database();
      final (code, out) = await run(DbTransferCommand(createApp), [
        '--from=main',
        '--to=$target',
      ]);
      expect(code, 0, reason: out);
      expect(await _at(audit, tables), isEmpty);
      expect(await _at(target, tables), contains('activity_log'));
    },
  );

  test('up again keeps the activities, a rollback leaves the table while it '
      'has some, and drops it when it is empty', () async {
    await within(() async {
      final logs = Log.spy();
      final db = App.make<DatabaseManager>();
      final migrator = App.make<Migrator>();
      Future<bool> there() async =>
          SchemaBuilder(await db.executor('audit')).hasTable('activity_log');
      await migrator.run();
      await activity().log('hello');
      await db.table('migrations').delete();
      expect(await migrator.run(), hasLength(1));
      expect(await Activity.query().count(), 1);

      expect(await migrator.reset(), hasLength(1));
      expect(await there(), isTrue);
      expect(await Activity.query().count(), 1);
      final said = logs.records.single.message;
      expect(said, contains('[activity_log] on the connection [audit]'));
      final quote = db.dialectOf('audit').isMySqlFamily ? '`' : '"';
      expect(said, contains('DROP TABLE ${quote}activity_log$quote'));

      logs.records.clear();
      await migrator.run();
      await Activity.query().delete();
      await migrator.rollback();
      expect(await there(), isFalse);
      expect(logs.records, isEmpty);
      expect(await _at(main, tables), ['migrations']);
    });
  });

  test('the log says how to make the table only when it is missing', () async {
    Future<String> said(String sql) async {
      final app = createApp();
      await app.boot();
      try {
        return await app.run(() async {
          final logs = Log.spy();
          await App.make<Migrator>().run();
          await App.make<DatabaseManager>().unprepared(sql, 'audit');
          await expectLater(
            activity().log('hello'),
            throwsA(isA<QueryException>()),
          );
          return logs.records.map((r) => r.message).join('\n');
        });
      } finally {
        await app.shutdown();
      }
    }

    // As Spatie v5 has the table.
    expect(
      await said('ALTER TABLE activity_log DROP COLUMN batch_uuid'),
      isNot(contains('migrat')),
    );
    if (url == null) {
      await _at(
        audit,
        (db) => db.unprepared('ALTER TABLE activity_log ADD batch_uuid text'),
      );
      expect(
        await said(
          'CREATE TRIGGER t AFTER INSERT ON activity_log '
          'BEGIN INSERT INTO gone VALUES (1); END',
        ),
        isNot(contains('migrat')),
      );
    }
    expect(
      await said('DROP TABLE activity_log'),
      allOf(
        contains('[activity_log] is missing on the connection [audit]'),
        contains('`delete from migrations'),
      ),
    );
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
