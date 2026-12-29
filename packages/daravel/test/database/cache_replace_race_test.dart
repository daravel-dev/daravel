import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// What another request does between two statements of
/// `DatabaseStore.replace`.
final class AfterUpdate {
  /// Runs once, right before an UPDATE outside a transaction.
  Future<void> Function()? before;

  /// Runs once, right after an UPDATE outside a transaction.
  Future<void> Function()? next;

  /// Runs once, right after a SELECT in a transaction.
  Future<void> Function()? nextLocked;
}

/// A driver that runs an [AfterUpdate].
final class AfterUpdateDriver implements DatabaseDriver, QueryErrors {
  AfterUpdateDriver(this._inner, this._after);

  final DatabaseDriver _inner;
  final AfterUpdate _after;

  @override
  bool isUniqueConstraintError(Object error) => switch (_inner) {
    final QueryErrors errors => errors.isUniqueConstraintError(error),
    _ => false,
  };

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
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    final update = sql.trimLeft().toUpperCase().startsWith('UPDATE');
    final before = _after.before;
    if (before != null && update) {
      _after.before = null;
      await before();
    }
    final count = await _inner.execute(sql, bindings);
    final next = _after.next;
    if (next != null && update) {
      _after.next = null;
      await next();
    }
    return count;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction((tx) => body(_AfterSelect(tx, _after)));
}

final class _AfterSelect implements QueryExecutor {
  _AfterSelect(this._tx, this._after);

  final QueryExecutor _tx;
  final AfterUpdate _after;

  @override
  SqlDialect get dialect => _tx.dialect;
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    final rows = await _tx.select(sql, bindings);
    final next = _after.nextLocked;
    _after.nextLocked = null;
    await next?.call();
    return rows;
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _tx.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _tx.insertGetId(sql, bindings);
}

/// `DatabaseStore.replace` beside another writer: true only when the value
/// was stored, false only when no value was there; and `add` and a lock beside
/// a prune. MySQL and MariaDB count
/// the rows an UPDATE changed, the other databases those it found
/// (`daravel_mysql/test/orm_matrix_test.dart` runs this on them).
void cacheReplaceRaceTests(DatabaseManager Function(AfterUpdate after) open) {
  late DatabaseManager db;
  late AfterUpdate after;
  late DatabaseStore store;
  const table = 'replace_race_cache';
  const locks = 'replace_race_locks';
  const minute = Duration(minutes: 1);

  setUp(() async {
    // One second for the whole test: the same value then changes no row.
    Clock.fake(DateTime.utc(2027, 1, 1, 8));
    after = AfterUpdate();
    db = open(after);
    final schema = await freshSchema(db, [table, locks]);
    await schema.create(locks, (t) {
      t.string('key').primary();
      t.string('owner');
      t.integer('expiration').index();
    });
    await schema.create(table, (t) {
      t.string('key').primary();
      t.mediumText('value');
      t.integer('expiration').index();
    });
    store = DatabaseStore(
      db,
      table: table,
      lockTable: locks,
      pruneLottery: (0, 1),
    );
  });
  tearDown(() async {
    Clock.restore();
    await freshSchema(db, [table, locks]);
    await db.closeAll();
  });

  group('an expired row that a prune deletes before it is taken over', () {
    test('is no value that an add found', () async {
      await store.put('nonce', 1, ttl: Duration.zero);
      after.before = store.pruneExpired;
      expect(await store.add('nonce', 2, ttl: minute), isTrue);
      expect(after.before, isNull, reason: 'the prune ran');
      expect(await store.get('nonce'), 2);
    });

    test('is no lock of another', () async {
      await store.acquireLock('nightly', 'A', Duration.zero);
      after.before = store.pruneExpired;
      expect(await store.acquireLock('nightly', 'B', minute), isTrue);
      expect(after.before, isNull, reason: 'the prune ran');
      expect(await store.lockOwner('nightly'), 'B');
    });

    test('and one that another took then is', () async {
      await store.put('nonce', 1, ttl: Duration.zero);
      after.before = () async {
        await store.pruneExpired();
        await store.add('nonce', 3, ttl: minute);
      };
      expect(await store.add('nonce', 2, ttl: minute), isFalse);
      expect(await store.get('nonce'), 3);
      await store.acquireLock('nightly', 'A', Duration.zero);
      after.before = () async {
        await store.pruneExpired();
        await store.acquireLock('nightly', 'C', minute);
      };
      expect(await store.acquireLock('nightly', 'B', minute), isFalse);
      expect(await store.lockOwner('nightly'), 'C');
    });
  });

  test('a key another request adds meanwhile is no replaced value', () async {
    after.next = () => store.put('k', 'B', ttl: minute);
    final replaced = await store.replace('k', 'A', ttl: minute);
    expect(after.next, isNull, reason: 'the other request ran');
    // MySQL and MariaDB look again, and replace the value they find.
    expect(replaced, db.dialectOf().isMySqlFamily);
    expect(await store.get('k'), replaced ? 'A' : 'B');
  });

  test('nor is the same value that it adds for another time', () async {
    after.next = () => store.put('k', 'A', ttl: minute * 2);
    final replaced = await store.replace('k', 'A', ttl: minute);
    expect(replaced, db.dialectOf().isMySqlFamily);
    // The end of the entry is that of the write that counts.
    Clock.travel(const Duration(seconds: 90));
    expect(await store.get('k'), replaced ? isNull : 'A');
  });

  test('the value found when looking again is locked until it is '
      'replaced', () async {
    if (!db.dialectOf().isMySqlFamily) {
      return; // They answer from the count.
    }
    final other = open(AfterUpdate());
    addTearDown(other.closeAll);
    final otherStore = DatabaseStore(other, table: table);
    await otherStore.get('k'); // Connected.
    var forgotten = false;
    late final Future<void> forgetting;
    var locked = false;
    after
      ..next = (() => store.put('k', 'B', ttl: minute))
      ..nextLocked = () async {
        locked = true;
        forgetting = otherStore.forget('k').then((_) => forgotten = true);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(forgotten, isFalse, reason: 'it waits for the row');
      };
    expect(await store.replace('k', 'A', ttl: minute), isTrue);
    expect(locked, isTrue);
    await forgetting;
    expect(await store.get('k'), isNull, reason: 'forgotten after it');
  });

  test('the same value in the same second is replaced, also when another '
      'request writes right after it', () async {
    await store.put('k', 'A', ttl: minute);
    after.next = () => store.put('k', 'B', ttl: minute);
    expect(await store.replace('k', 'A', ttl: minute), isTrue);
  });

  test('a key forgotten meanwhile stays forgotten', () async {
    await store.put('k', 'A', ttl: minute);
    after.next = () => store.forget('k');
    expect(
      await store.replace('k', 'A', ttl: minute),
      !db.dialectOf().isMySqlFamily,
    );
    expect(await store.get('k'), isNull);
  });

  test('a missing or expired key is not replaced', () async {
    expect(await store.replace('k', 'A', ttl: minute), isFalse);
    await store.put('k', 'A', ttl: minute);
    Clock.travel(minute);
    expect(await store.replace('k', 'A', ttl: minute), isFalse);
    expect(await store.get('k'), isNull);
  });

  test('a miss is one statement where the count says it all', () async {
    final (replaced, queries) = await db.captureQueries(
      () => store.replace('k', 'A', ttl: minute),
    );
    expect(replaced, isFalse);
    if (!db.dialectOf().isMySqlFamily) {
      expect(queries, hasLength(1));
    }
  });

  test('the same value in the same second needs no transaction', () async {
    await store.put('k', 'A', ttl: minute);
    final (replaced, queries) = await db.captureQueries(
      () => store.replace('k', 'A', ttl: minute),
    );
    expect(replaced, isTrue);
    expect(queries, hasLength(db.dialectOf().isMySqlFamily ? 2 : 1));
  });

  test('in a transaction of the application', () async {
    await store.put('k', 'A', ttl: minute);
    await db.transaction(() async {
      expect(await store.replace('k', 'A', ttl: minute), isTrue);
      expect(await store.replace('none', 'A', ttl: minute), isFalse);
      expect(await store.replace('k', 'B', ttl: minute), isTrue);
    });
    expect(await store.get('k'), 'B');
  });

  test('in a transaction that began before the key was added', () async {
    if (db.dialectOf() == SqlDialect.sqlite) {
      return; // One connection: nobody else writes meanwhile.
    }
    if (db.dialectOf().isMySqlFamily) {
      // MariaDB 11.6 and later refuse to write a row newer than what the
      // transaction reads (error 1020); older ones do as MySQL.
      final setting = await db.select(
        "SHOW VARIABLES LIKE 'innodb_snapshot_isolation'",
      );
      if (setting.isNotEmpty && setting.single.values.last == 'ON') {
        markTestSkipped('this server refuses the write (error 1020)');
        return;
      }
    }
    final other = open(AfterUpdate());
    addTearDown(other.closeAll);
    final otherStore = DatabaseStore(other, table: table);
    await db.transaction(() async {
      // MySQL's REPEATABLE READ: later plain reads see this moment.
      expect(await store.get('k'), isNull);
      await otherStore.put('k', 'A', ttl: minute);
      expect(await store.replace('k', 'A', ttl: minute), isTrue);
    });
  });
}

void main() {
  group('sqlite', () {
    cacheReplaceRaceTests(
      (after) => DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
        drivers: {
          'sqlite': (name, connection) => AfterUpdateDriver(
            SqliteDriver.fromConfig(name, connection),
            after,
          ),
        },
      ),
    );
  });
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () {
      cacheReplaceRaceTests(
        (after) => DatabaseManager(
          postgresFromUrl(url).config,
          drivers: {
            'pgsql': (name, connection) => AfterUpdateDriver(
              PostgresDriver.fromConfig(name, connection),
              after,
            ),
          },
        ),
      );
    }, tags: 'integration');
  }
}
