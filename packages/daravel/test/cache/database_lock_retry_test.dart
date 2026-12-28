import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// SQLite whose writes to `cache_locks` fail [failures] times with an error
/// it calls retryable, as MySQL's deadlock (1213) is, or with a plain one.
final class _DeadlockingSqlite implements DatabaseDriver, RetryableErrors {
  _DeadlockingSqlite(this._inner);

  final SqliteDriver _inner;
  static int failures = 0;
  static String message = _deadlock;
  static int writes = 0;

  static void fail(int times, [String error = _deadlock]) {
    failures = times;
    message = error;
    writes = 0;
  }

  static const String _deadlock =
      'Deadlock found when trying to get lock; try restarting transaction';

  static void _write(String sql) {
    if (!sql.contains('"cache_locks"') || sql.startsWith('SELECT')) {
      return;
    }
    writes++;
    if (failures > 0) {
      failures--;
      throw StateError(message);
    }
  }

  @override
  bool isRetryableError(Object error) =>
      error is StateError && error.message == _deadlock;

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    _write(sql);
    return _inner.select(sql, bindings);
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    _write(sql);
    return _inner.execute(sql, bindings);
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    _write(sql);
    return _inner.insertGetId(sql, bindings);
  }

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}

/// The other half is `cache_store_deadlock_test.dart` of daravel_mysql, where
/// InnoDB makes the deadlocks.
void main() {
  late Directory dir;
  late DatabaseManager db;
  late CacheRepository cache;

  setUp(() async {
    _DeadlockingSqlite.fail(0);
    dir = await Directory.systemTemp.createTemp('daravel_lock_retry_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'locks.sqlite'),
          ),
        },
      ),
      drivers: {
        'sqlite': (name, config) =>
            _DeadlockingSqlite(SqliteDriver.fromConfig(name, config)),
      },
    );
    await SchemaBuilder(await db.executor()).create('cache_locks', (table) {
      table.string('key').primary();
      table.string('owner');
      table.integer('expiration').index();
    });
    cache = CacheRepository(DatabaseStore(db, pruneLottery: (0, 1)));
  });
  tearDown(() async {
    await db.closeAll();
    await dir.delete(recursive: true);
  });

  test('a deadlock is not told to who takes, refreshes or releases a '
      'lock', () async {
    final lock = cache.lock('import', ttl: const Duration(seconds: 30));
    for (final (name, call) in [
      ('acquire', lock.acquire),
      ('refresh', lock.refresh),
      ('release', lock.release),
    ]) {
      _DeadlockingSqlite.fail(3);
      expect(await call(), isTrue, reason: name);
      expect(_DeadlockingSqlite.writes, 4, reason: name);
    }
    expect(await lock.acquire(), isTrue, reason: 'it is free again');
  });

  test('one that does not end is, after ten times', () async {
    final lock = cache.lock('import', ttl: const Duration(seconds: 30));
    _DeadlockingSqlite.fail(1000);
    await expectLater(lock.acquire(), throwsA(anything));
    expect(_DeadlockingSqlite.writes, inInclusiveRange(2, 10));
  });

  test('another error is told at once', () async {
    final lock = cache.lock('import', ttl: const Duration(seconds: 30));
    _DeadlockingSqlite.fail(1, 'disk I/O error');
    await expectLater(lock.acquire(), throwsA(anything));
    expect(_DeadlockingSqlite.writes, 1);
  });
}
