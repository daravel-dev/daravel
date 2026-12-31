import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _CreateTables extends Migration {
  const _CreateTables();
  @override
  String get name => '2027_01_01_000000_create_snap_tables';
  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('snap_customers', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('snap_orders', (t) {
      t.id();
      t.foreignId('customer_id').constrained('snap_customers');
      t.json('lines').nullable();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('snap_orders');
    await schema.dropIfExists('snap_customers');
  }
}

const List<Migration> _migrations = [_CreateTables()];

DatabaseManager _manager(String url) => DatabaseManager(
  DatabaseConfig(
    defaultConnection: 'main',
    connections: {
      'main': connectionFromSpec(
        url,
        const DatabaseConfig(defaultConnection: 'x', connections: {}),
        basePath: '.',
      ),
    },
  ),
  drivers: const {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
  },
);

/// Tells each line that a command prints.
final class _Lines implements Stdout {
  _Lines(this.onLine);

  final void Function(String line) onLine;

  @override
  void writeln([Object? object = '']) => onLine('$object');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What another process does: waits for the file `go`, adds a customer with an
/// order, and says with the file `done` how that went.
Future<void> _shop((String, String) start) async {
  final (url, folder) = start;
  while (!File(p.join(folder, 'go')).existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  final db = _manager(url);
  var said = 'written';
  try {
    await db.table('snap_customers').insert({'id': 2, 'name': 'Late'});
    await db.table('snap_orders').insert({'id': 2, 'customer_id': 2});
  } on Object catch (error) {
    said = '$error';
  } finally {
    await db.closeAll();
  }
  File(p.join(folder, 'new')).writeAsStringSync(said);
  File(p.join(folder, 'new')).renameSync(p.join(folder, 'done'));
}

/// The application goes on writing to the source of a transfer: all tables
/// are read as they were at one moment.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_snap_'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// Copies what is at [from] with the command and [environment], else with
  /// `DatabaseTransfer`, and has another process write between two tables.
  Future<void> copiesOneMoment(
    String from, {
    Map<String, String>? environment,
  }) async {
    final source = _manager(from);
    final target = _manager('sqlite:${p.join(dir.path, 'target.sqlite')}');
    Future<void> clean() async {
      final schema = SchemaBuilder(await source.executor());
      await _migrations.single.down(schema);
      await schema.dropIfExists('migrations');
    }

    addTearDown(() async {
      await clean();
      await source.closeAll();
      await target.closeAll();
    });
    await clean();
    await Migrator(source, _migrations).run();
    await source.table('snap_customers').insert({'id': 1, 'name': 'Ana'});
    await source.table('snap_orders').insert({
      'id': 1,
      'customer_id': 1,
      'lines': '[1]',
    });
    await Isolate.spawn(_shop, (from, dir.path));
    void onLine(String line) {
      // The customers are copied, and the orders are next.
      if (!line.trim().startsWith('snap_customers')) {
        return;
      }
      File(p.join(dir.path, 'go')).createSync();
      final done = File(p.join(dir.path, 'done'));
      final waited = Stopwatch()..start();
      while (!done.existsSync()) {
        if (waited.elapsed > const Duration(seconds: 30)) {
          throw StateError('the application could not write');
        }
        sleep(const Duration(milliseconds: 5));
      }
      expect(done.readAsStringSync(), 'written');
    }

    if (environment == null) {
      final report = await DatabaseTransfer(
        source: source,
        target: target,
        migrations: _migrations,
        log: onLine,
      ).run();
      expect(report.rows, {'snap_customers': 1, 'snap_orders': 1});
    } else {
      final code = await IOOverrides.runZoned(
        () =>
            DartisanRunner(
              () =>
                  Application.configure(basePath: dir.path)
                      .withEnv({'APP_ENV': 'local', ...environment})
                      .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
                      .withMigrations(_migrations)
                      .create(),
            ).run([
              'db:transfer',
              '--from=mysql',
              '--to=sqlite:${p.join(dir.path, 'target.sqlite')}',
            ]),
        stdout: () => _Lines(onLine),
      );
      expect(code, 0);
    }
    expect(File(p.join(dir.path, 'done')).existsSync(), isTrue);
    expect(await target.table('snap_customers').count(), 1);
    expect(await target.table('snap_orders').count(), 1);
    // And it is over: the source is read, and written, as before.
    expect(await source.table('snap_orders').count(), 2);
    await source.table('snap_customers').insert({'id': 3, 'name': 'After'});
  }

  test('SQLite, whose writers do not wait', () async {
    await copiesOneMoment('sqlite:${p.join(dir.path, 'source.sqlite')}');
  });

  for (final (name, variable) in [
    ('PostgreSQL', 'DARAVEL_TEST_PG'),
    ('MySQL/MariaDB', 'DARAVEL_TEST_MYSQL'),
  ]) {
    final url = Platform.environment[variable] ?? '';
    test(
      name,
      () => copiesOneMoment(url),
      skip: url.isEmpty ? '$variable not set' : false,
    );
  }

  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  test(
    'the command, with a MySQL/MariaDB connection of another isolation',
    () => copiesOneMoment(
      mysql,
      environment: {
        'DB_CONNECTION': 'mysql',
        'DB_URL': mysql,
        'DB_ISOLATION_LEVEL': 'READ COMMITTED',
      },
    ),
    skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false,
  );
}
