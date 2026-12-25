import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Opens a fresh [DatabaseManager] for one test.
typedef DatabaseOpener = DatabaseManager Function();

/// Runs [body] on SQLite in memory and, when `DARAVEL_TEST_PG` is set, on
/// PostgreSQL (tagged `integration`, as CI's PostgreSQL job selects).
/// `daravel_mysql/test/orm_matrix_test.dart` runs the same suites on MySQL
/// and MariaDB.
void forEachDatabase(void Function(DatabaseOpener open) body) {
  group('sqlite', () => body(sqliteInMemory));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () => body(() => postgresFromUrl(url)), tags: 'integration');
  }
}

DatabaseManager sqliteInMemory() => DatabaseManager(
  const DatabaseConfig(
    defaultConnection: 'sqlite',
    connections: {
      'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    },
  ),
);

/// `postgres://user:password@host:port/database`.
DatabaseManager postgresFromUrl(String url, {int pool = 2, String? client}) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'pgsql',
      connections: {
        'pgsql': ConnectionConfig(
          driver: 'pgsql',
          database: uri.path.replaceFirst('/', ''),
          host: uri.host,
          port: uri.hasPort ? uri.port : 5432,
          username: user.first,
          password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          options: {'pool': pool, 'sslmode': 'disable', 'client': ?client},
        ),
      },
    ),
  );
}

/// Makes an empty database [name] beside the one of [url], for a test file
/// that drops every table or looks at the whole database, which the files
/// run at the same time use too. Returns its URL; it is dropped after the
/// file's tests. Call it in `setUpAll`.
Future<String> ownPostgresDatabase(String url, String name) async {
  final database = 'daravel_test_$name';
  Future<void> admin(List<String> statements) async {
    final db = postgresFromUrl(url);
    try {
      for (final sql in statements) {
        await db.unprepared(sql);
      }
    } finally {
      await db.closeAll();
    }
  }

  final drop = 'DROP DATABASE IF EXISTS $database WITH (FORCE)';
  await admin([drop, 'CREATE DATABASE $database']);
  addTearDown(() => admin([drop]));
  return Uri.parse(url).replace(path: '/$database').toString();
}

/// Holds [tables] of [db] for one test file's use until the function it
/// returns is called: test files run at once share one PostgreSQL
/// database, and two that drop and create the same table at the same time
/// fail (#808). Nothing to hold on SQLite in memory.
///
/// On PostgreSQL each table name is held by a transaction of a connection
/// of its own, with an advisory lock; names are taken in sorted order. A
/// test file runs in an isolate of its own, and the holds are counted per
/// isolate: a name this isolate holds already (a `freshSchema` in `setUp`
/// and another in the test or a teardown) is not locked again, and its
/// lock ends when the last hold of it is released. The locks keep other
/// test files out, not this one.
Future<Future<void> Function()> holdTables(
  DatabaseManager db,
  List<String> tables,
) async {
  if (db.dialectOf() != SqlDialect.postgres || tables.isEmpty) {
    return () async {};
  }
  final names = [...tables.toSet()]..sort();
  final taken = <_TableHold>[];
  try {
    for (final name in names) {
      final hold = _held[name] ??= _TableHold(name, db.config);
      hold.count++;
      taken.add(hold);
      await hold.locked;
    }
  } catch (_) {
    for (final hold in taken) {
      await hold.leave();
    }
    rethrow;
  }
  var released = false;
  return () async {
    if (released) {
      return;
    }
    released = true;
    for (final hold in taken.reversed) {
      await hold.leave();
    }
  };
}

/// The table names this isolate holds ([holdTables]).
final Map<String, _TableHold> _held = <String, _TableHold>{};

/// One table name held by this isolate: an advisory lock in a transaction
/// of a connection of its own, while [count] is above 0.
final class _TableHold {
  _TableHold(this.name, DatabaseConfig config)
    : _holder = DatabaseManager(config) {
    _holding = _holder.transaction<void>(() async {
      await _holder.select(
        "SELECT pg_advisory_xact_lock(hashtext('daravel test table ' || ?))",
        [name],
      );
      _locked.complete();
      await _release.future;
    });
    // A failure before the lock is held is the callers'.
    locked = Future.any([_locked.future, _holding]);
  }

  final String name;
  final DatabaseManager _holder;
  final Completer<void> _locked = Completer<void>();
  final Completer<void> _release = Completer<void>();
  late final Future<void> _holding;

  /// Completes once the lock is held.
  late final Future<void> locked;

  int count = 0;

  /// Drops one hold; the last one ends the transaction and the lock.
  Future<void> leave() async {
    if (--count > 0) {
      return;
    }
    if (identical(_held[name], this)) {
      _held.remove(name);
    }
    if (!_release.isCompleted) {
      _release.complete();
    }
    try {
      await _holding;
    } on Object {
      // Failed before it held the lock: nothing to end.
    } finally {
      await _holder.closeAll();
    }
  }
}

/// Drops [tables] (children first) so persistent databases start clean,
/// holding them until the test's end ([holdTables]): called in a test or
/// its `setUp`.
Future<SchemaBuilder> freshSchema(
  DatabaseManager db,
  List<String> tables,
) async {
  final release = await holdTables(db, tables);
  addTearDown(release);
  final schema = SchemaBuilder(await db.executor());
  for (final table in tables.reversed) {
    await schema.dropIfExists(table);
  }
  return schema;
}
