import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Runs [next], once, right after an UPDATE outside a transaction: what
/// another request does between two statements of `DatabaseStore.replace`.
final class AfterUpdate {
  Future<void> Function()? next;
}

/// A driver that runs an [AfterUpdate].
final class AfterUpdateDriver implements DatabaseDriver {
  AfterUpdateDriver(this._inner, this._after);

  final DatabaseDriver _inner;
  final AfterUpdate _after;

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
    final count = await _inner.execute(sql, bindings);
    final next = _after.next;
    if (next != null && sql.trimLeft().toUpperCase().startsWith('UPDATE')) {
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
      _inner.transaction(body);
}

/// `DatabaseStore.replace` beside another writer: true only when the value
/// was stored, false only when no value was there. MySQL and MariaDB count
/// the rows an UPDATE changed, the other databases those it found
/// (`daravel_mysql/test/orm_matrix_test.dart` runs this on them).
void cacheReplaceRaceTests(DatabaseManager Function(AfterUpdate after) open) {
  late DatabaseManager db;
  late AfterUpdate after;
  late DatabaseStore store;
  const table = 'replace_race_cache';
  const minute = Duration(minutes: 1);

  setUp(() async {
    // One second for the whole test: the same value then changes no row.
    Clock.fake(DateTime.utc(2027, 1, 1, 8));
    after = AfterUpdate();
    db = open(after);
    final schema = await freshSchema(db, [table]);
    await schema.create(table, (t) {
      t.string('key').primary();
      t.mediumText('value');
      t.integer('expiration').index();
    });
    store = DatabaseStore(db, table: table, pruneLottery: (0, 1));
  });
  tearDown(() async {
    Clock.restore();
    await freshSchema(db, [table]);
    await db.closeAll();
  });

  test('a key another request adds meanwhile is no replaced value', () async {
    after.next = () => store.put('k', 'B', ttl: minute);
    final replaced = await store.replace('k', 'A', ttl: minute);
    expect(after.next, isNull, reason: 'the other request ran');
    // MySQL looks again, and may then replace the value it finds.
    expect(await store.get('k'), replaced ? 'A' : 'B');
    if (!db.dialectOf().isMySqlFamily) {
      expect(replaced, isFalse);
    }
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
    await store.replace('k', 'A', ttl: minute);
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
