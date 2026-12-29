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

void main() {
  forEachDatabase(cacheStoreRaceTests);
}
