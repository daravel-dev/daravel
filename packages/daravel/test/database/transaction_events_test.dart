import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Fails before `BEGIN`, as a pool that times out does.
final class _Refusing implements DatabaseDriver {
  @override
  SqlDialect get dialect => SqlDialect.sqlite;
  @override
  String get name => 'refusing';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      throw StateError('no connection');
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Lines implements LogHandler {
  const _Lines(this.lines);
  final List<String> lines;
  @override
  void handle(LogRecord record) => lines.add(record.message);
  @override
  Future<void> close() async {}
}

void main() {
  late DatabaseManager db;
  late List<TransactionEvent> events;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    events = [];
    db.listenTransactions(events.add);
    await db.statement('CREATE TABLE t (a INTEGER)');
  });

  tearDown(() => db.closeAll());

  test('a commit', () async {
    await db.transaction(() => db.table('t').insert({'a': 1}));
    expect(events, hasLength(2));
    expect(events.first, isA<DbTransactionBeginning>());
    expect(events.last, isA<DbTransactionCommitted>());
    expect(events.map((e) => e.depth), [1, 1]);
    expect(events.first.connectionName, 'sqlite');
  });

  test('a rollback carries the error', () async {
    await expectLater(
      db.transaction<void>(() async => throw StateError('boom')),
      throwsStateError,
    );
    final last = events.last as DbTransactionRolledBack;
    expect(last.error, isA<StateError>());
    expect(last.depth, 1);
  });

  test('savepoints count their depth', () async {
    await db.transaction(() async {
      await db.transaction(() => db.table('t').insert({'a': 1}));
    });
    expect(events.map((e) => (e.runtimeType, e.depth)), [
      (DbTransactionBeginning, 1),
      (DbTransactionBeginning, 2),
      (DbTransactionCommitted, 2),
      (DbTransactionCommitted, 1),
    ]);
  });

  test('a savepoint that fails leaves the outer one to commit', () async {
    await db.transaction(() async {
      await expectLater(
        db.transaction<void>(() async => throw StateError('inner')),
        throwsStateError,
      );
    });
    expect(events[2], isA<DbTransactionRolledBack>());
    expect(events[2].depth, 2);
    expect(events.last, isA<DbTransactionCommitted>());
  });

  test('the application forwards them to its events', () async {
    final base = Directory.systemTemp.createTempSync('daravel_tx_events');
    addTearDown(() => deleteTempDirectory(base));
    final seen = <Object>[];
    final app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withEvents((events) {
          events
            ..listen<TransactionBeginning>(seen.add)
            ..listen<TransactionCommitted>(seen.add)
            ..listen<TransactionRolledBack>(seen.add);
        })
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await DB.transaction(() async => 1);
      await expectLater(
        DB.transaction<void>(() async => throw StateError('no')),
        throwsStateError,
      );
    });
    await pumpEventQueue();
    expect(seen.map((e) => e.runtimeType), [
      TransactionBeginning,
      TransactionCommitted,
      TransactionBeginning,
      TransactionRolledBack,
    ]);
    expect((seen.last as TransactionRolledBack).error, isA<StateError>());
  });

  test('a listener of the events that fails is logged, and the transaction '
      'goes on', () async {
    final base = Directory.systemTemp.createTempSync('daravel_tx_events');
    addTearDown(() => deleteTempDirectory(base));
    final lines = <String>[];
    final uncaught = <Object>[];
    Future<Never> fail(Object event) async =>
        throw StateError('listener of ${event.runtimeType}');
    await runZonedGuarded(() async {
      final app = Application.configure(basePath: base.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withEvents((events) {
            events
              ..listen<TransactionBeginning>(fail)
              ..listen<TransactionCommitted>(fail)
              ..listen<TransactionRolledBack>(fail);
          })
          .create();
      await app.boot();
      app.logger.addHandler(_Lines(lines));
      await app.run(() async {
        expect(await DB.transaction(() async => 1), 1);
        await expectLater(
          DB.transaction<void>(() async => throw StateError('no')),
          throwsA(isA<StateError>().having((e) => e.message, 'message', 'no')),
        );
      });
      await pumpEventQueue();
      await app.shutdown();
    }, (error, _) => uncaught.add(error));
    expect(uncaught, isEmpty);
    for (final event in ['Beginning', 'Committed', 'RolledBack']) {
      expect(
        lines.join('\n'),
        contains('listener of Transaction$event'),
        reason: event,
      );
    }
  });

  group('a listener of DB.listenTransactions that throws', () {
    late void Function() stop;
    void failOn<E extends TransactionEvent>(int depth) {
      stop = db.listenTransactions((event) {
        if (event is E && event.depth == depth) {
          throw StateError('listener');
        }
      });
      addTearDown(() => stop());
    }

    final fromListener = throwsA(
      isA<StateError>().having((e) => e.message, 'message', 'listener'),
    );
    Future<int> rows() => db.table('t').count();

    test('at the beginning of a savepoint: it is rolled back, the outer one '
        'commits', () async {
      failOn<DbTransactionBeginning>(2);
      await db.transaction(() async {
        await db.table('t').insert({'a': 1});
        var ran = false;
        await expectLater(db.transaction(() async => ran = true), fromListener);
        expect(ran, isFalse);
        stop();
        await db.transaction(() => db.table('t').insert({'a': 2}));
      });
      expect(await rows(), 2);
      expect(events.map((e) => (e.runtimeType, e.depth)).skip(1).take(2), [
        (DbTransactionBeginning, 2),
        (DbTransactionRolledBack, 2),
      ]);
    });

    test(
      'at the end of a savepoint: it stays, and the outer one goes on',
      () async {
        failOn<DbTransactionCommitted>(2);
        await db.transaction(() async {
          await expectLater(
            db.transaction(() => db.table('t').insert({'a': 1})),
            fromListener,
          );
          await db.table('t').insert({'a': 2});
        });
        expect(await rows(), 2);
        expect(events.whereType<DbTransactionRolledBack>(), isEmpty);
      },
    );

    test('at the end of a transaction in rollbackAfter: its callbacks run, '
        'as without the wrapper', () async {
      failOn<DbTransactionCommitted>(2);
      var ran = 0;
      await db.rollbackAfter(() async {
        await expectLater(
          db.transaction(() => db.afterCommit(() => ran++)),
          fromListener,
        );
      });
      expect(ran, 1);
    });

    test('after a rollback: the caller sees the error of the body', () async {
      failOn<DbTransactionRolledBack>(1);
      await expectLater(
        db.transaction<void>(() async => throw StateError('body')),
        throwsA(isA<StateError>().having((e) => e.message, 'message', 'body')),
      );
      stop();
      failOn<DbTransactionRolledBack>(2);
      await db.transaction(() async {
        await expectLater(
          db.transaction<void>(() async => throw StateError('body')),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', 'body'),
          ),
        );
        await db.table('t').insert({'a': 1});
      });
      expect(await rows(), 1);
    });
  });

  test('no connection: no rollback without a beginning', () async {
    final broken = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'refusing',
        connections: {
          'refusing': ConnectionConfig(driver: 'refusing', database: 'x'),
        },
      ),
      drivers: {'refusing': (name, connection) => _Refusing()},
    );
    addTearDown(broken.closeAll);
    final seen = <TransactionEvent>[];
    broken.listenTransactions(seen.add);
    await expectLater(broken.transaction(() async => 1), throwsStateError);
    expect(seen, isEmpty);
  });

  test('no listener, no change', () async {
    final quiet = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(quiet.closeAll);
    expect(await quiet.transaction(() async => 7), 7);
  });
}
