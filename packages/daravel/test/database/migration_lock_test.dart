import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'support/test_databases.dart';

/// Two releases that migrate at once: the second waits for the first and
/// finds nothing pending. On a SQLite file here, and on PostgreSQL when
/// `DARAVEL_TEST_PG` is set (`postgres_migration_lock_test.dart` has what is
/// PostgreSQL's own; package:daravel_mysql tests its driver).
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  late String ownUrl;

  for (final database in ['sqlite', if (pg != null && pg.isNotEmpty) 'pgsql']) {
    group(database, () {
      late Directory base;

      /// A release of its own: its own manager, with its own connections.
      DatabaseManager release([Map<String, Object?> options = const {}]) {
        final ConnectionConfig connection;
        if (database == 'sqlite') {
          connection = ConnectionConfig(
            driver: 'sqlite',
            database: p.join(base.path, 'app.sqlite'),
            options: options,
          );
        } else {
          final uri = Uri.parse(ownUrl);
          final user = uri.userInfo.split(':');
          connection = ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.substring(1),
            host: uri.host,
            port: uri.port,
            username: user.first,
            password: user.last,
            // The migrations have one connection: the lock takes none of it.
            options: {'pool': 1, ...options},
          );
        }
        final db = DatabaseManager(
          DatabaseConfig(
            defaultConnection: database,
            connections: {database: connection},
          ),
        );
        addTearDown(db.closeAll);
        return db;
      }

      // Every test drops all tables: not those of the files beside it.
      if (database == 'pgsql') {
        setUpAll(() async {
          ownUrl = await ownPostgresDatabase(pg!, 'migration_lock');
        });
      }

      setUp(() async {
        base = Directory.systemTemp.createTempSync('daravel_migration_lock');
        addTearDown(() => deleteTempDirectory(base));
        await SchemaBuilder(await release().executor()).dropAllTables();
      });

      Future<List<String>> tables(DatabaseManager db) async =>
          (await SchemaBuilder(await db.executor()).getTables())..sort();

      test('two runs at once migrate once', () async {
        final log = <String>[];
        final migrations = [_Slow('a', log), _Slow('b', log)];
        final ran = await Future.wait([
          Migrator(release(), migrations).run(),
          Migrator(release(), migrations).run(),
        ]);
        expect(
          ran,
          unorderedEquals([
            ['a', 'b'],
            <String>[],
          ]),
        );
        expect(log, ['a up', 'b up']);
      });

      test('a run waits for a rollback, a reset and a fresh', () async {
        for (final undo in <Future<List<String>> Function(Migrator migrator)>[
          (migrator) => migrator.rollback(),
          (migrator) => migrator.reset(),
          (migrator) => migrator.fresh(),
        ]) {
          final log = <String>[];
          final migrations = [_Slow('a', log)];
          await Migrator(release(), migrations).fresh();
          log.clear();
          final undoing = undo(Migrator(release(), migrations));
          await _until(() => log.isNotEmpty);
          await Migrator(release(), migrations).run();
          await undoing;
          // Down and up again, or dropped and up again: one at a time, and
          // the table is there at the end.
          expect(log.where((line) => line == 'a up'), hasLength(1));
          expect(await tables(release()), ['a', 'migrations']);
        }
      });

      test(
        'a migration without a transaction is behind the lock too',
        () async {
          final log = <String>[];
          final migrations = [_Slow('a', log, withinTransaction: false)];
          await Future.wait([
            Migrator(release(), migrations).run(),
            Migrator(release(), migrations).run(),
          ]);
          expect(log, ['a up']);
        },
      );

      test('the lock is free again after a migration failed', () async {
        final db = release();
        await expectLater(
          Migrator(db, [const _Broken()]).run(),
          throwsA(isA<StateError>()),
        );
        final log = <String>[];
        expect(await Migrator(db, [_Slow('a', log)]).run(), ['a']);
      });

      test(
        'the wait is bounded by DB_MIGRATION_LOCK_TIMEOUT, and says so',
        () async {
          final gate = Completer<void>();
          final log = <String>[];
          final holding = Migrator(release(), [
            _Slow('a', log, until: gate.future),
          ]).run();
          await _until(() => log.isNotEmpty);

          for (final (option, atLeast) in [('0', 0), ('1', 900)]) {
            final watch = Stopwatch()..start();
            await expectLater(
              Migrator(release({'migration_lock_timeout': option}), [
                _Slow('a', log),
              ]).run(),
              throwsA(
                isA<MigrationLockException>().having(
                  (e) => e.message,
                  'message',
                  contains('DB_MIGRATION_LOCK_TIMEOUT'),
                ),
              ),
            );
            // And no longer than it says; the ten seconds are for a busy
            // machine, which needs its time to connect.
            expect(
              watch.elapsedMilliseconds,
              inInclusiveRange(atLeast, atLeast + 10000),
            );
          }
          expect(log, ['a up'], reason: 'nothing of the refused runs ran');
          gate.complete();
          await holding;
        },
      );

      test('a migration recorded meanwhile is left out, and named', () async {
        final db = release();
        final log = <String>[];
        final skipped = <String>[];
        // What a process that lost its lock does, in the place of one.
        final migrator = Migrator(db, [
          _Records(db, 'b'),
          _Slow('b', log),
          _Slow('c', log),
        ]);
        Future<List<String>> locked(Future<List<String>> Function() work) =>
            migrator.locked(work, onSkipped: skipped.add);
        expect(await locked(migrator.run), ['records', 'c']);
        expect(skipped, ['b']);
        expect(log, ['c up']);

        // Back: `records` comes first here, and takes the row of `b` away.
        log.clear();
        skipped.clear();
        await db.table('migrations').where('migration', 'records').delete();
        await db.table('migrations').insert({
          'migration': 'records',
          'batch': 1,
        });
        expect(await locked(migrator.reset), ['records', 'c']);
        expect(skipped, ['b']);
        expect(log, ['c down']);
      });

      test('off takes no lock', () async {
        final gate = Completer<void>();
        final db = release();
        final held = Completer<void>();
        final holding = Migrator(db, const []).locked(() {
          held.complete();
          return gate.future;
        });
        await held.future;
        final off = release({'migration_lock_timeout': 'off'});
        expect(await Migrator(off, [_Slow('a', [])]).run(), ['a']);
        gate.complete();
        await holding;
      });

      test('locked holds one lock for several steps, and says once that it '
          'waits', () async {
        final log = <String>[];
        final migrations = [_Slow('a', log)];
        await Migrator(release(), migrations).run();
        log.clear();
        final first = Migrator(release(), migrations);
        final refreshing = first.locked(() async {
          await first.reset();
          return first.run();
        });
        await _until(() => log.isNotEmpty);
        var waits = 0;
        final second = Migrator(release(), migrations);
        final ran = await second.locked(second.run, onWait: () => waits++);
        expect(ran, isEmpty);
        expect(waits, 1);
        expect(await refreshing, ['a']);
        expect(log, ['a down', 'a up']);
      });
    }, tags: database == 'pgsql' ? 'integration' : null);
  }

  test('a killed process leaves no lock behind', () async {
    final base = Directory.systemTemp.createTempSync('daravel_migration_kill');
    addTearDown(() => deleteTempDirectory(base));
    final path = p.join(base.path, 'app.sqlite');
    // Not `dart run`, which takes the SQLite library from the tests beside
    // this one (#1002).
    final process = await Process.start(Platform.resolvedExecutable, [
      p.join('test', 'database', 'support', 'migration_lock_holder.dart'),
      path,
    ]);
    addTearDown(process.kill);
    unawaited(process.stderr.drain<void>());
    // It compiles Daravel first: on a busy machine that took three minutes.
    // One that ends instead is told at once.
    await process.stdout
        .transform(const SystemEncoding().decoder)
        .firstWhere((text) => text.contains('held'))
        .timeout(const Duration(minutes: 8));

    DatabaseManager db(String wait) {
      final manager = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: path,
              options: {'migration_lock_timeout': wait},
            ),
          },
        ),
      );
      addTearDown(manager.closeAll);
      return manager;
    }

    await expectLater(
      Migrator(db('0'), const []).run(),
      throwsA(isA<MigrationLockException>()),
    );
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    expect(await Migrator(db('5'), [_Slow('a', [])]).run(), ['a']);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('an in-memory database has nobody to wait for', () async {
    DatabaseManager memory() {
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      addTearDown(db.closeAll);
      return db;
    }

    final gate = Completer<void>();
    final held = Migrator(memory(), const []).locked(() => gate.future);
    expect(await Migrator(memory(), [_Slow('a', [])]).run(), ['a']);
    gate.complete();
    await held;
  });

  DatabaseManager sqlite(String path) {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(
            driver: 'sqlite',
            database: path,
            options: const {'migration_lock_timeout': '0'},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    return db;
  }

  test('a database named by a file: URI is locked when it is a file', () async {
    // SQLite as Daravel bundles it reads no URI: it is the file's name.
    final path = 'file:lock_uri_$pid.sqlite';
    addTearDown(() {
      for (final file in Directory.current.listSync()) {
        if (p.basename(file.path).startsWith(path)) {
          file.deleteSync();
        }
      }
    });
    final gate = Completer<void>();
    final entered = Completer<void>();
    final held = Migrator(sqlite(path), const []).locked(() {
      entered.complete();
      return gate.future;
    });
    await entered.future;
    await expectLater(
      Migrator(sqlite(path), const []).run(),
      throwsA(isA<MigrationLockException>()),
    );
    gate.complete();
    await held;
    expect(File('$path-migrate').lengthSync(), 0);
    expect(File('$path-migrate-journal').existsSync(), isFalse);
  }, testOn: '!windows');

  test('a lock file that cannot be written is named', () async {
    final base = Directory.systemTemp.createTempSync('daravel_lock_file');
    addTearDown(() => deleteTempDirectory(base));
    final path = p.join(base.path, 'app.sqlite');
    // As a directory this user may not write to, for root too.
    Directory('$path-migrate').createSync();
    await expectLater(
      Migrator(sqlite(path), const []).run(),
      throwsA(
        isA<DaravelException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('app.sqlite-migrate'),
            contains('DB_MIGRATION_LOCK_TIMEOUT=off'),
          ),
        ),
      ),
    );
  });

  test('a lock file of another user is no lock, and says so', () async {
    final base = Directory.systemTemp.createTempSync('daravel_lock_user');
    addTearDown(() => deleteTempDirectory(base));
    final path = p.join(base.path, 'app.sqlite');
    final lock = File('$path-migrate')..createSync();
    Process.runSync('chmod', ['444', lock.path]);
    try {
      lock.openSync(mode: FileMode.append).closeSync();
      markTestSkipped('this user (root) may write to every file');
      return;
    } on FileSystemException {
      // As meant.
    }
    // SQLite opens it for reading only, and there every BEGIN EXCLUSIVE
    // succeeds.
    await expectLater(
      Migrator(sqlite(path), const []).run(),
      throwsA(
        isA<DaravelException>().having(
          (e) => e.message,
          'message',
          contains('app.sqlite-migrate'),
        ),
      ),
    );
  }, testOn: '!windows');

  test('a setting that is no number is refused by name', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(
            driver: 'sqlite',
            database: ':memory:',
            options: {'migration_lock_timeout': 'soon'},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    await expectLater(
      Migrator(db, const []).run(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(contains('DB_MIGRATION_LOCK_TIMEOUT'), contains('soon')),
        ),
      ),
    );
  });
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within 10s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Creates and drops the table [name], slowly enough for a second run to
/// come in between; [log] says what ran.
final class _Slow extends Migration {
  const _Slow(this.name, this.log, {this.withinTransaction = true, this.until});

  @override
  final String name;
  final List<String> log;
  final Future<void>? until;

  @override
  final bool withinTransaction;

  Future<void> _work() =>
      until ?? Future<void>.delayed(const Duration(milliseconds: 200));

  @override
  Future<void> up(SchemaBuilder schema) async {
    log.add('$name up');
    await _work();
    await schema.create(name, (t) => t.id());
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    log.add('$name down');
    await _work();
    await schema.dropIfExists(name);
  }
}

/// Records the migration [other] as run, and its `down` as not run.
final class _Records extends Migration {
  const _Records(this.db, this.other);

  final DatabaseManager db;
  final String other;

  @override
  String get name => 'records';

  @override
  Future<void> up(SchemaBuilder schema) =>
      db.table('migrations').insert({'migration': other, 'batch': 1});

  @override
  Future<void> down(SchemaBuilder schema) =>
      db.table('migrations').where('migration', other).delete();
}

final class _Broken extends Migration {
  const _Broken();

  @override
  String get name => 'broken';

  @override
  Future<void> up(SchemaBuilder schema) => throw StateError('broken');

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
