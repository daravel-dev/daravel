// ignore_for_file: invalid_use_of_internal_member (the limit of a wait)
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// SQLite with one error of our own declared retryable, as PostgreSQL's
/// deadlocks and serialization failures are.
final class _RetryingSqlite implements DatabaseDriver, RetryableErrors {
  _RetryingSqlite(this._inner);

  final SqliteDriver _inner;

  @override
  bool isRetryableError(Object error) =>
      error is StateError && error.message == 'deadlock';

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
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}

/// The warnings that an attempt began over running callbacks.
List<String> _stillRunning(MemoryHandler log) => [
  for (final record in log.records)
    if (record.level == LogLevel.warning &&
        record.message.contains('still run'))
      record.message,
];

/// `DB.transaction(attempts: n)` retries the body on a deadlock. An
/// after-commit callback that fails with one must not: the body committed,
/// and running it again would commit its writes twice.
void main() {
  late Directory dir;
  late DatabaseManager db;
  late MemoryHandler log;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('after_commit_retry_');
    log = MemoryHandler();
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'retrying',
            database: p.join(dir.path, 'main.sqlite'),
          ),
        },
      ),
      logger: Logger(handlers: [log]),
      drivers: {
        'retrying': (name, connection) =>
            _RetryingSqlite(SqliteDriver.fromConfig(name, connection)),
      },
    );
    await (await db.executor()).execute('CREATE TABLE items (name TEXT)');
  });

  tearDown(() async {
    await db.closeAll();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  group('a savepoint the failed body did not wait for:', () {
    /// Two attempts; the first ends while [callback] runs, for a savepoint
    /// that rolled back.
    Future<void> run(
      Future<void> Function() callback,
      void Function() second,
    ) {
      var runs = 0;
      return db.transaction(attempts: 2, () async {
        if (++runs == 2) {
          return second();
        }
        final child = db.transaction<void>(() async {
          db.afterRollback(callback);
          throw const FormatException();
        });
        final query = db
            .statement("INSERT INTO items VALUES ('row')")
            .then<void>((_) => throw StateError('deadlock'));
        await Future.wait([child, query], eagerError: true);
      });
    }

    test('the next attempt begins after its rollback callbacks', () async {
      final order = <String>[];
      await run(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        order.add('given back');
      }, () => order.add('second attempt'));
      expect(order, ['given back', 'second attempt']);
      expect(_stillRunning(log), isEmpty);
    });

    test('but not after one that waits for the next attempt itself: the '
        'limit ends that, with a warning', () async {
      final limit = DatabaseManager.callbackWaitLimit;
      addTearDown(() => DatabaseManager.callbackWaitLimit = limit);
      DatabaseManager.callbackWaitLimit = const Duration(milliseconds: 100);
      final second = Completer<void>();
      await run(() => second.future, second.complete)
          .timeout(const Duration(seconds: 4));
      expect(second.isCompleted, isTrue);
      expect(_stillRunning(log), hasLength(1));
    });
  });

  test('a retryable error in the body retries it', () async {
    var runs = 0;
    await db.transaction(attempts: 3, () async {
      runs++;
      await db.statement("INSERT INTO items VALUES ('row')");
      if (runs < 3) {
        throw StateError('deadlock');
      }
    });
    expect(runs, 3);
    final rows = await db.select('SELECT COUNT(*) AS n FROM items');
    expect(rows.first['n'], 1, reason: 'the failed attempts rolled back');
  });

  test(
    'a retryable error in a commit listener never re-runs the body',
    () async {
      var runs = 0;
      var rolledBack = 0;
      var committed = 0;
      var thrown = false;
      final stop = db.listenTransactions((event) {
        if (event is DbTransactionCommitted && !thrown) {
          thrown = true;
          throw StateError('deadlock');
        }
      });
      addTearDown(stop);
      await expectLater(
        db.transaction(attempts: 3, () async {
          runs++;
          await db.statement("INSERT INTO items VALUES ('row')");
          db.afterRollback(() => rolledBack++);
          await db.afterCommit(() => committed++);
        }),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'deadlock'),
        ),
      );
      expect(runs, 1, reason: 'it committed; a retry would commit again');
      final rows = await db.select('SELECT COUNT(*) AS n FROM items');
      expect(rows.first['n'], 1);
      expect(rolledBack, 0, reason: 'nothing rolled back');
      expect(committed, 1, reason: 'the commit still runs its callbacks');
    },
  );

  test('a retryable error in a callback never re-runs the body', () async {
    var runs = 0;
    await expectLater(
      db.transaction(attempts: 3, () async {
        runs++;
        await db.statement("INSERT INTO items VALUES ('row')");
        await db.afterCommit(() => throw StateError('deadlock'));
      }),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'deadlock'),
      ),
    );
    expect(runs, 1, reason: 'it committed; a retry would commit again');
    final rows = await db.select('SELECT COUNT(*) AS n FROM items');
    expect(rows.first['n'], 1);
  });
}
