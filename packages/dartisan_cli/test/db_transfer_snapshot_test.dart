import 'dart:async';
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
  drivers: {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
    'sqlite': (name, config) {
      final driver = _Sqlite(SqliteDriver.fromConfig(name, config));
      _opened.add(driver);
      return driver;
    },
  },
);

/// The connections of this isolate to SQLite, as they were opened.
final List<_Sqlite> _opened = <_Sqlite>[];

/// A connection to SQLite that can be [lose]d.
final class _Sqlite implements DatabaseDriver {
  _Sqlite(this._driver);

  final SqliteDriver _driver;
  var _isLost = false;

  /// What a query waits for.
  Future<void>? pause;

  /// Ends the transaction, as SQLite does on some errors; [close] fails.
  Future<void> lose() async {
    await _driver.execute('ROLLBACK');
    _isLost = true;
  }

  @override
  Future<void> close() async {
    await _driver.close();
    if (_isLost) {
      throw StateError('lost');
    }
  }

  @override
  SqlDialect get dialect => _driver.dialect;

  @override
  String get name => _driver.name;

  @override
  bool get isConnected => _driver.isConnected;

  @override
  Future<void> connect() => _driver.connect();

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    await pause;
    return _driver.select(sql, bindings);
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _driver.execute(sql, bindings);

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _driver.insertGetId(sql, bindings);

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _driver.transaction(body);
}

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

/// What a network does to a transfer that is almost over: waits for the file
/// `go`, ends the connection that has read the orders, and makes `done`.
Future<void> _cut((String, String) start) async {
  final (url, folder) = start;
  while (!File(p.join(folder, 'go')).existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  final db = _manager(url);
  final ended = await db.select(
    'SELECT pg_terminate_backend(pid) AS ended FROM pg_stat_activity '
    'WHERE datname = current_database() AND pid <> pg_backend_pid() '
    "AND state = 'idle in transaction' AND query LIKE '%snap_orders%'",
  );
  await db.closeAll();
  File(p.join(folder, 'new')).writeAsStringSync('${ended.length}');
  File(p.join(folder, 'new')).renameSync(p.join(folder, 'done'));
}

/// Waits for the file `go`, empties the orders, which gives them a table made
/// anew, and says with the file `done` how that went. On PostgreSQL it gives up
/// when that has to wait.
Future<void> _empty((String, String) start) async {
  final (url, folder) = start;
  while (!File(p.join(folder, 'go')).existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  final db = _manager(url);
  var said = 'emptied';
  try {
    if (url.startsWith('postgres')) {
      await db.transaction(() async {
        await db.statement("SET LOCAL lock_timeout = '300ms'");
        await db.statement('TRUNCATE TABLE snap_orders');
      });
    } else {
      await db.statement('TRUNCATE TABLE snap_orders');
    }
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

  /// A source at [from] with a customer and an order, and an empty target.
  Future<(DatabaseManager, DatabaseManager)> databases(String from) async {
    final source = _manager(from);
    final target = _manager('sqlite:${p.join(dir.path, 'target.sqlite')}');
    Future<void> clean() async {
      final schema = SchemaBuilder(await source.executor());
      await _migrations.single.down(schema);
      // Its own row only: a shared test database has migrations of others.
      if (await schema.hasTable('migrations')) {
        await source
            .table('migrations')
            .where('migration', _migrations.single.name)
            .delete();
      }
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
    return (source, target);
  }

  /// Lets the other isolate begin, and waits for what it says.
  String other() {
    File(p.join(dir.path, 'go')).createSync();
    final done = File(p.join(dir.path, 'done'));
    final waited = Stopwatch()..start();
    while (!done.existsSync()) {
      if (waited.elapsed > const Duration(seconds: 30)) {
        throw StateError('the other isolate has not ended');
      }
      sleep(const Duration(milliseconds: 5));
    }
    return done.readAsStringSync();
  }

  /// Copies what is at [from] with the command and [environment], else with
  /// `DatabaseTransfer`, and has another process write between two tables.
  Future<void> copiesOneMoment(
    String from, {
    Map<String, String>? environment,
  }) async {
    final (source, target) = await databases(from);
    await Isolate.spawn(_shop, (from, dir.path));
    void onLine(String line) {
      // The customers are copied, and the orders are next.
      if (line.trim().startsWith('snap_customers')) {
        expect(other(), 'written');
      }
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

  test('a dry run beside it reads for itself', () async {
    final (source, target) = await databases(
      'sqlite:${p.join(dir.path, 'source.sqlite')}',
    );
    await source.table('snap_orders').insert([
      for (var id = 2; id <= 5; id++) {'id': id, 'customer_id': 1},
    ]);
    DatabaseTransfer? transfer;
    final customers = Completer<void>();
    final late = customers.future.then((_) async {
      await source.table('snap_customers').insert({'id': 2, 'name': 'Late'});
      await source.table('snap_orders').insert({'id': 6, 'customer_id': 2});
      return transfer!.run(dryRun: true);
    });
    transfer = DatabaseTransfer(
      source: source,
      target: target,
      migrations: _migrations,
      chunk: 1, // The orders are not read at once.
      log: (line) {
        if (line.startsWith('snap_customers')) {
          // The connection that reads waits until the other run has ended.
          _opened.last.pause = late;
          customers.complete();
        }
      },
    );
    expect((await transfer.run()).rows, {
      'snap_customers': 1,
      'snap_orders': 5,
    });
    expect((await late).rows, containsPair('snap_orders', 6));
  });

  // A program hands over the manager that all of it uses.
  for (final (name, settings) in [
    ('a file', const <String>[]),
    ('a file without WAL', ['journal_mode = DELETE']),
    ('a file without WAL, by the callback itself', ['journal_mode = DELETE']),
    (
      'a file that no other connection may open',
      ['journal_mode = DELETE', 'locking_mode = EXCLUSIVE'],
    ),
    ('a database in memory', const <String>[]),
  ]) {
    test('what the program writes to its own source meanwhile is kept: '
        '$name', () async {
      final (source, target) = await databases(
        name.contains('memory')
            ? 'sqlite::memory:'
            : 'sqlite:${p.join(dir.path, 'source.sqlite')}',
      );
      for (final setting in settings) {
        await source.select('PRAGMA $setting');
      }
      Future<Object?> mode() async =>
          (await source.select('PRAGMA journal_mode')).first.values.first;
      final before = await mode();
      // Takes the lock that the setting asks for.
      await source.table('snap_orders').update({'customer_id': 1});
      // One copy that fails after the write, and one that ends.
      for (final id in [2, 3]) {
        Future<void>? written;
        final bind = name.endsWith('itself')
            ? (void Function() write) => write
            : Zone.current.bindCallback<void>;
        final write = bind(() {
          written = source
              .table('snap_customers')
              .insert({'id': id, 'name': 'Late'})
              .then(
                (_) => source.table('snap_orders').insert({
                  'id': id,
                  'customer_id': id,
                }),
              );
        });
        final copy = DatabaseTransfer(
          source: source,
          target: target,
          migrations: _migrations,
          log: (line) {
            if (line.startsWith('snap_customers')) {
              write();
            } else if (id == 2 && line.startsWith('snap_orders')) {
              throw StateError('enough');
            }
          },
        ).run();
        if (id == 2) {
          await expectLater(copy, throwsStateError);
          await written;
        } else {
          expect((await copy).rows, {'snap_customers': 2, 'snap_orders': 2});
          await written;
        }
        for (final table in ['snap_customers', 'snap_orders']) {
          expect(await source.table(table).orderBy('id').pluck('id'), [
            for (var n = 1; n <= id; n++) n,
          ]);
        }
      }
      expect(await mode(), before);
    });
  }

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

  group('a copy that is done stays done when the source is lost', () {
    test('SQLite', () async {
      final (source, target) = await databases(
        'sqlite:${p.join(dir.path, 'source.sqlite')}',
      );
      Future<void>? ended;
      final report = await DatabaseTransfer(
        source: source,
        target: target,
        migrations: _migrations,
        log: (line) {
          if (line.startsWith('snap_orders')) {
            ended = _opened.last.lose(); // The connection that reads.
          }
        },
      ).run();
      await ended;
      expect(report.rows, {'snap_customers': 1, 'snap_orders': 1});
      expect(await target.table('snap_orders').count(), 1);
    });

    final pg = Platform.environment['DARAVEL_TEST_PG'] ?? '';
    test('PostgreSQL', () async {
      final (source, target) = await databases(pg);
      await Isolate.spawn(_cut, (pg, dir.path));
      final report = await DatabaseTransfer(
        source: source,
        target: target,
        migrations: _migrations,
        log: (line) {
          if (line.startsWith('snap_orders')) {
            expect(other(), '1');
          }
        },
      ).run();
      expect(report.rows, {'snap_customers': 1, 'snap_orders': 1});
      expect(await target.table('snap_orders').count(), 1);
    }, skip: pg.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
  });

  final pg = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  test('a copy that is done is no failure when the source is lost in a '
      'transaction of the caller', () async {
    final (source, target) = await databases(pg);
    await Isolate.spawn(_cut, (pg, dir.path));
    TransferReport? report;
    await expectLater(
      source.transaction(() async {
        report = await DatabaseTransfer(
          source: source,
          target: target,
          migrations: _migrations,
          log: (line) {
            if (line.startsWith('snap_orders')) {
              expect(other(), '1');
            }
          },
        ).run();
      }),
      throwsA(anything), // Its own end, with the connection.
    );
    expect(report?.rows, {'snap_customers': 1, 'snap_orders': 1});
    expect(await target.table('snap_orders').count(), 1);
  }, skip: pg.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('PostgreSQL, whose TRUNCATE of a table that is still to be copied '
      'waits', () async {
    final (source, target) = await databases(pg);
    await Isolate.spawn(_empty, (pg, dir.path));
    String? said;
    final report = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: _migrations,
      log: (line) {
        if (line.startsWith('snap_customers')) {
          said = other();
        }
      },
    ).run();
    expect(report.rows, {'snap_customers': 1, 'snap_orders': 1});
    expect(said, contains('lock timeout'));
  }, skip: pg.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  test('MySQL/MariaDB, where such a TRUNCATE ends the copy', () async {
    final (source, target) = await databases(mysql);
    await Isolate.spawn(_empty, (mysql, dir.path));
    String? said;
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: _migrations,
        log: (line) {
          if (line.startsWith('snap_customers')) {
            said = other();
          }
        },
      ).run(),
      throwsA(
        isA<QueryException>().having(
          (error) => error.message,
          'message',
          contains('1412'),
        ),
      ),
    );
    expect(said, 'emptied');
    expect(await target.table('snap_customers').count(), 0);
  }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);

  test('a SQLite file without WAL, whose writers wait, is told', () async {
    final (source, target) = await databases(
      'sqlite:${p.join(dir.path, 'source.sqlite')}',
    );
    Future<List<String>> lines() async {
      final lines = <String>[];
      await DatabaseTransfer(
        source: source,
        target: target,
        migrations: _migrations,
        truncate: true,
        log: lines.add,
      ).run();
      return lines;
    }

    expect(await lines(), hasLength(2));
    // As on a file system that has no memory to share.
    await source.select('PRAGMA journal_mode = DELETE');
    expect(await lines(), [contains('WAL'), anything, anything]);
  });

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
