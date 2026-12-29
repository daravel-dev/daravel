import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// What the database cache store answers when another connection is in its
/// way. Also run on MySQL and MariaDB by
/// daravel_mysql/test/orm_matrix_test.dart.
void cacheStoreRaceTests(DatabaseOpener open) {
  late DatabaseManager first;
  late DatabaseManager second;
  late DatabaseStore store;

  // Tables of its own, as in cache_lock_insert_test.dart.
  const cache = 'race37_cache';
  const locks = 'race37_cache_locks';
  setUp(() async {
    first = open();
    second = open();
    final schema = await freshSchema(first, [cache, locks]);
    if (first.dialectOf() == SqlDialect.postgres) {
      await first.statement(
        'CREATE COLLATION IF NOT EXISTS race37_any_case '
        "(provider = icu, locale = 'und-u-ks-level2', deterministic = false)",
      );
    }
    await schema.create(cache, (table) {
      table.string('key').primary();
      table.mediumText('value');
      table.integer('expiration').index();
    });
    await schema.create(locks, (table) {
      table.string('key').primary();
      final owner = table.string('owner');
      // Letters alike whatever their case, as MySQL's own collation has it.
      switch (first.dialectOf()) {
        case SqlDialect.sqlite:
          owner.collation('NOCASE');
        case SqlDialect.postgres:
          owner.collation('race37_any_case');
        case _:
      }
      table.integer('expiration').index();
    });
    store = DatabaseStore(
      first,
      table: cache,
      lockTable: locks,
      pruneLottery: (0, 1),
    );
  });
  tearDown(() async {
    await first.closeAll();
    await second.closeAll();
  });

  const second1 = Duration(seconds: 1);
  const minute = Duration(minutes: 1);

  /// Runs [call] while a transaction of another connection has written what
  /// [write] does, and rolls that back after [hold], or commits it. SQLite in
  /// memory has no other connection.
  Future<T> behind<T>(
    Future<void> Function(DatabaseManager other) write,
    Duration hold,
    Future<T> Function() call, {
    bool commit = false,
  }) async {
    if (first.dialectOf() == SqlDialect.sqlite) {
      return call();
    }
    final written = Completer<void>();
    final other = second.transaction(() async {
      await write(second);
      written.complete();
      await Future<void>.delayed(hold);
      if (!commit) {
        throw const _RollBack();
      }
    });
    final ended = expectLater(
      other,
      commit ? completes : throwsA(isA<_RollBack>()),
    );
    await written.future;
    final result = await call();
    await ended;
    return result;
  }

  test(
    'a lock whose insert waited longer than it lasts is not taken',
    () async {
      final taken = await behind(
        (other) => other.table(locks).insert({
          'key': 'export',
          'owner': 'H',
          'expiration': 2000000000,
        }),
        const Duration(milliseconds: 2500),
        () => store.acquireLock('export', 'A', second1),
      );
      expect(await store.lockOwner('export'), taken ? 'A' : isNull);
      expect(await store.acquireLock('export', 'B', minute), !taken);
    },
  );

  test('a lock taken over after a wait lasts from then on', () async {
    final taken = await behind(
      (other) => other.table(locks).insert({
        'key': 'export',
        'owner': 'H',
        'expiration': 1,
      }),
      const Duration(milliseconds: 2500),
      () => store.acquireLock('export', 'A', second1),
      commit: true,
    );
    expect(taken, isTrue);
    expect(await store.lockOwner('export'), 'A');
  });

  test(
    'an owner is that very text, whatever the column takes for equal',
    () async {
      expect(await store.acquireLock('export', 'WorkerÄ', minute), isTrue);
      for (final other in ['workerä', 'WORKERÄ', 'WorkerA', 'WorkerÄ ']) {
        expect(await store.acquireLock('export', other, minute), isFalse);
        expect(await store.refreshLock('export', other, minute), isFalse);
        expect(await store.releaseLock('export', other), isFalse);
      }
      expect(await store.lockOwner('export'), 'WorkerÄ');
      expect(await store.acquireLock('export', 'WorkerÄ', minute), isTrue);
      expect(await store.refreshLock('export', 'WorkerÄ', minute), isTrue);
      expect(await store.releaseLock('export', 'WorkerÄ'), isTrue);
      expect(await store.lockOwner('export'), isNull);
    },
  );

  test('who asks whether an entry is there does not read its value', () async {
    Clock.fake(DateTime.utc(2027, 1, 1, 8));
    addTearDown(Clock.restore);
    await store.put('big', 'x' * 100000, ttl: minute);
    final reads = <String>[];
    addTearDown(
      first.listen((query) {
        if (query.sql.startsWith('SELECT')) {
          reads.add(query.sql);
        }
      }),
    );
    expect(await store.add('big', 'y', ttl: minute), isFalse);
    expect(await store.touch('big', minute), isTrue);
    // One that changes nothing: MySQL then tells no row, and it is looked for.
    await first.transaction(
      () async =>
          expect(await store.replace('big', 'x' * 100000, ttl: minute), isTrue),
    );
    if (first.dialectOf().isMySqlFamily) {
      expect(reads.last, endsWith('FOR UPDATE'));
    }
    expect(reads, isNotEmpty);
    expect(reads, everyElement(matches('^SELECT .expiration. FROM ')));
  });

  test('a limit that changes counts from the hits there were', () async {
    Future<(bool, int)> hit(int most) async {
      final (:allowed, :hits, resetAt: _) = await store.hitWindow(
        'client',
        most,
        const Duration(hours: 1),
      );
      return (allowed, hits);
    }

    expect(await hit(1), (true, 1));
    expect(await hit(1), (false, 1));
    expect(await hit(1), (false, 1));
    expect(await hit(3), (true, 2), reason: 'the first was the only one');
    expect(await hit(3), (true, 3));
    expect(await hit(3), (false, 3));
    expect(await hit(2), (false, 2), reason: 'never more than the limit');
    expect((await store.currentWindow('client'))?.hits, 3);
    expect(await hit(4), (true, 4));
  });

  test('a touch to the end that the entry has already finds it', () async {
    Clock.fake(DateTime.utc(2027, 1, 1, 8));
    addTearDown(Clock.restore);
    await store.put('session', 'active', ttl: minute);
    expect(await store.touch('session', minute), isTrue);
    expect(await store.touch('session', minute), isTrue);
    expect(await store.touch('other', minute), isFalse);
    expect(await store.touch('session', Duration.zero), isTrue);
    expect(await store.touch('session', Duration.zero), isFalse);
  });

  /// Runs [call] in a transaction that has read both tables before another
  /// connection does what [write] does: MySQL and MariaDB go on to read them
  /// as they were. SQLite in memory has no other connection.
  Future<T> overtaken<T>(
    Future<void> Function(DatabaseManager other) write,
    Future<T> Function() call,
  ) async {
    if (first.dialectOf() == SqlDialect.sqlite) {
      await write(first);
      return call();
    }
    return first.transaction(() async {
      // MariaDB 11.6 and later refuse the writes of such a transaction (error
      // 1020), unless told to do as those before them.
      if (first.dialectOf() == SqlDialect.mariadb ||
          first.dialectOf() == SqlDialect.mysql) {
        final isolation = await first.select(
          "SHOW VARIABLES LIKE 'innodb_snapshot_isolation'",
        );
        if (isolation.isNotEmpty) {
          await first.statement('SET SESSION innodb_snapshot_isolation = OFF');
        }
      }
      await first.table(cache).get();
      await first.table(locks).get();
      await write(second);
      return call();
    });
  }

  test('in a transaction a lock that went to another is not taken', () async {
    expect(await store.acquireLock('export', 'A', minute), isTrue);
    final taken = await overtaken(
      (other) =>
          other.table(locks).where('key', 'export').update({'owner': 'H'}),
      () => store.acquireLock('export', 'A', minute),
    );
    expect(taken, isFalse);
    expect(await store.lockOwner('export'), 'H');
  });

  test('in a transaction an add sees that the entry has expired', () async {
    await store.put('nonce', 'old', ttl: minute);
    final added = await overtaken(
      (other) =>
          other.table(cache).where('key', 'nonce').update({'expiration': 1}),
      () => store.add('nonce', 'new', ttl: minute),
    );
    expect(added, isTrue);
    expect(await store.get('nonce'), 'new');
  });

  test(
    'in a transaction a touch or refresh finds the end that another wrote',
    () async {
      Clock.fake(DateTime.utc(2027, 1, 1, 8));
      addTearDown(Clock.restore);
      await store.put('session', 'active', ttl: second1);
      expect(await store.acquireLock('export', 'A', second1), isTrue);
      final found = await overtaken(
        (other) async {
          final beside = DatabaseStore(other, table: cache, lockTable: locks);
          expect(await beside.touch('session', minute), isTrue);
          expect(await beside.refreshLock('export', 'A', minute), isTrue);
        },
        () async => [
          await store.touch('session', minute),
          await store.refreshLock('export', 'A', minute),
        ],
      );
      expect(found, [true, true]);
    },
  );

  test('a refresh that waited longer than the lock lasts is none', () async {
    expect(await store.acquireLock('export', 'A', minute), isTrue);
    final refreshed = await behind(
      (other) => other.table(locks).where('key', 'export').delete(),
      const Duration(milliseconds: 2500),
      () => store.refreshLock('export', 'A', second1),
    );
    expect(await store.lockOwner('export'), refreshed ? 'A' : isNull);
  });
}

final class _RollBack implements Exception {
  const _RollBack();
}

/// SQLite that counts the rows an UPDATE changed, as MySQL and MariaDB do,
/// not those it found.
final class _ChangedRows implements DatabaseDriver, QueryErrors {
  _ChangedRows(this._inner);

  final SqliteDriver _inner;

  /// Runs once, after the next statement that writes, before it is answered.
  static Future<void> Function(SqliteDriver driver)? afterWrite;

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    final after = afterWrite;
    if (after == null || !RegExp('^(INSERT|UPDATE)').hasMatch(sql)) {
      return _execute(sql, bindings);
    }
    final changed = await _execute(sql, bindings);
    afterWrite = null;
    await after(_inner);
    return changed;
  }

  Future<int> _execute(String sql, List<Object?> bindings) async {
    final table = RegExp('^UPDATE ("[a-z0-9_]+")').firstMatch(sql)?.group(1);
    if (table == null) {
      return _inner.execute(sql, bindings);
    }
    Future<List<String>> rows() async => [
      for (final row in await _inner.select(
        'SELECT * FROM $table ORDER BY rowid',
      ))
        '$row',
    ];
    final before = await rows();
    await _inner.execute(sql, bindings);
    final after = await rows();
    return [
      for (var i = 0; i < after.length; i++)
        if (after[i] != before[i]) i,
    ].length;
  }

  @override
  bool isUniqueConstraintError(Object error) =>
      _inner.isUniqueConstraintError(error);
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
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}

void main() {
  forEachDatabase(cacheStoreRaceTests);
  DatabaseManager changedRows() => DatabaseManager(
    sqliteInMemory().config,
    drivers: {
      'sqlite': (name, connection) =>
          _ChangedRows(SqliteDriver.fromConfig(name, connection)),
    },
  );
  group(
    'sqlite that counts as MySQL does',
    () => cacheStoreRaceTests(changedRows),
  );

  group('a lock whose statement took longer than it lasts', () {
    late DatabaseManager db;
    late DatabaseStore store;
    setUp(() async {
      db = changedRows();
      await (await freshSchema(db, ['cache_locks'])).create('cache_locks', (
        table,
      ) {
        table.string('key').primary();
        table.string('owner');
        table.integer('expiration').index();
      });
      store = DatabaseStore(db, pruneLottery: (0, 1));
    });
    tearDown(() async {
      _ChangedRows.afterWrite = null;
      await db.closeAll();
    });

    const second = Duration(seconds: 1);
    Future<void> late([Object? _]) =>
        Future<void>.delayed(const Duration(milliseconds: 1100));

    test('is not held, also when its row did not change', () async {
      Clock.fake(DateTime.utc(2027, 1, 1, 8)); // The same end both times.
      addTearDown(Clock.restore);
      expect(await store.acquireLock('export', 'A', second), isTrue);
      expect(await store.acquireLock('export', 'A', second), isTrue);
      _ChangedRows.afterWrite = late;
      expect(await store.acquireLock('export', 'A', second), isFalse);
    });

    test('leaves the next one of its owner alone, with the same end', () async {
      Clock.fake(DateTime.utc(2027, 1, 1, 8));
      addTearDown(Clock.restore);
      _ChangedRows.afterWrite = (driver) async {
        await store.releaseLock('export', 'A');
        expect(await store.acquireLock('export', 'A', second), isTrue);
        await late();
      };
      expect(await store.acquireLock('export', 'A', second), isFalse);
      expect(await store.lockOwner('export'), 'A');
      expect(await store.acquireLock('export', 'B', second), isFalse);
    });

    test('by the clock alone is not held either', () async {
      Clock.fake(DateTime.utc(2027, 1, 1, 8));
      addTearDown(Clock.restore);
      const ten = Duration(seconds: 10);
      Future<void> jump([Object? _]) async =>
          Clock.travel(const Duration(seconds: 15));
      for (final (name, call) in [
        ('taken', () => store.acquireLock('export', 'A', ten)),
        ('taken over', () => store.acquireLock('export', 'A', ten)),
      ]) {
        _ChangedRows.afterWrite = jump;
        expect(await call(), isFalse, reason: name);
        expect(await store.lockOwner('export'), isNull, reason: name);
      }
      expect(await store.acquireLock('export', 'A', ten), isTrue);
      _ChangedRows.afterWrite = jump;
      expect(await store.refreshLock('export', 'A', ten), isFalse);
      expect(await store.acquireLock('export', 'B', ten), isTrue);
    });

    for (final (name, held) in [('taken', false), ('taken again', true)]) {
      test('leaves a newer one of its owner alone, $name', () async {
        if (held) {
          await store.acquireLock('export', 'A', const Duration(minutes: 1));
        }
        _ChangedRows.afterWrite = (driver) async {
          await late();
          await driver.execute(
            'UPDATE cache_locks SET expiration = 4000000000',
          );
        };
        expect(await store.acquireLock('export', 'A', second), isFalse);
        expect(await store.lockOwner('export'), 'A');
      });
    }
  });
}
