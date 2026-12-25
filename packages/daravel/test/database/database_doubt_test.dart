@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// A statement that may have ended its transaction and whose answer is lost,
/// on PostgreSQL with each client: what the body does after it has caught the
/// error decides nothing, and no `503` is answered with rows saved.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('transactions in doubt (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final client in ['daravel', 'package']) {
    group(
      'PostgreSQL, client $client',
      () => transactionDoubtTests(
        StoreServer.postgres(url, 'doubt_$client'),
        env: {'DB_PGSQL_CLIENT': client},
      ),
    );
  }
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void transactionDoubtTests(
  StoreServer server, {
  Map<String, String> env = const {},
}) {
  server.prepare();
  final isPostgres = server.connection == 'pgsql';

  Future<void> insert(String item) async {
    await DB.table('orders').insert({'item': item});
  }

  /// [statement], whose error the body does without.
  Future<void> tolerated(Future<Object?> statement) async {
    try {
      await statement;
    } on QueryException {
      // The body goes on without it.
    }
  }

  /// What the client is told of a transaction of [body], cut at [cutAfter],
  /// and which orders are saved then: they have ten seconds to be [saves], for
  /// the server may still be at a statement whose client has gone.
  Future<(int, List<Object?>)> answerTo(
    Future<void> Function() body, {
    String? cutAfter,
    int passes = 0,
    bool hidesTransaction = false,
    int saves = 0,
    Map<String, String> more = const {},
  }) async {
    final proxy = await server.proxy();
    proxy.hidesTransaction = hidesTransaction;
    final app = await server.boot(
      proxy: proxy,
      env: {...env, 'DB_POOL_SIZE': '1', ...more},
      build: (builder) => builder.withRouting(
        web: (router) => router.get(
          '/body',
          (_) => DB.transaction(body).then((_) => 'done'),
        ),
      ),
    );
    proxy
      ..passes = passes
      ..cutAfter = cutAfter;
    final answer = await TestClient(app).get('/body');
    expect(proxy.cutAfter, isNull, reason: 'it was not cut');
    expect(
      answer.headers['retry-after'],
      answer.status == 503 ? isNotNull : isNull,
    );
    final admin = await server.boot();
    final waited = Stopwatch()..start();
    List<Map<String, Object?>> rows;
    do {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      rows = await admin.run(() => DB.table('orders').orderBy('id').get());
    } while (rows.length < saves &&
        waited.elapsed < const Duration(seconds: 10));
    return (answer.status, [for (final row in rows) row['item']]);
  }

  for (final (name, goesOn) in [('returns', false), ('goes on', true)]) {
    for (final commit in [
      'COMMIT',
      'COMMIT AND CHAIN',
      if (isPostgres) '/* it */ End;',
    ]) {
      test('$commit without an answer, and the body $name: no 503', () async {
        final (status, saved) = await answerTo(
          () async {
            await insert('bench');
            await tolerated(DB.unprepared(commit));
            if (goesOn) {
              await insert('stool');
            }
          },
          cutAfter: commit,
          saves: 1,
        );
        expect(saved, ['bench']);
        expect(status, 500);
      });
    }

    test(
      'a change of the schema without an answer, and the body $name',
      () async {
        final (status, saved) = await answerTo(
          () async {
            await insert('bench');
            await tolerated(
              DB.statement('CREATE INDEX by_item ON orders (item)'),
            );
            if (goesOn) {
              await insert('stool');
            }
          },
          cutAfter: 'by_item',
          passes: isPostgres ? 0 : 1,
          saves: isPostgres ? 0 : 1,
        );
        expect(saved, isPostgres ? isEmpty : ['bench']);
        expect(status, isPostgres ? 503 : 500);
      },
    );
  }

  test('the driver knows it from the moment the statement is sent', () async {
    final proxy = await server.proxy();
    final app = await server.boot(proxy: proxy, env: env);
    await app.run(() async {
      final driver = await DB.manager.connection();
      for (final (sql, isOpen) in [
        ('COMMIT', false),
        ('SELECT 1; COMMIT', false),
        ('CREATE TABLE gone (id INT)', isPostgres),
        ('UPDATE orders SET id = 0 WHERE id = 0', true),
        ('ROLLBACK', true),
      ]) {
        bool? was;
        await expectLater(
          driver.transaction((tx) async {
            await tx.execute("INSERT INTO orders (item) VALUES ('bench')");
            final transaction = tx as OpenTransaction;
            expect(transaction.isStillOpen, isTrue);
            proxy.cutAfter = sql;
            try {
              await UnpreparedExecutor.run(tx, sql);
            } finally {
              was = transaction.isStillOpen;
            }
          }),
          throwsA(isA<Exception>()),
        );
        expect(was, isOpen, reason: sql);
      }
    });
  });

  test('a harmless script leaves the transaction open: 503', () async {
    final (status, saved) = await answerTo(() async {
      await insert('bench');
      await DB.unprepared(
        "UPDATE orders SET item = 'desk; commit' WHERE id = 0; "
        'SELECT 1 /* ; commit */',
      );
      await DB.select('SELECT * from orders WHERE id > ?', [0]);
    }, cutAfter: 'from orders');
    expect(saved, isEmpty);
    expect(status, 503);
  });

  test('ROLLBACK TO a savepoint of its own leaves it open: 503', () async {
    final (status, saved) = await answerTo(() async {
      await insert('bench');
      await DB.unprepared('SAVEPOINT mine');
      await DB.unprepared('ROLLBACK TO SAVEPOINT mine');
      await DB.select('SELECT * from orders WHERE id > ?', [0]);
    }, cutAfter: 'from orders');
    expect(saved, isEmpty);
    expect(status, 503);
  });

  if (isPostgres) {
    test('a DO block has an END that ends no transaction: 503', () async {
      for (final block in [
        r'DO $$ BEGIN PERFORM 1; END; $$',
        r'DO $It$ BEGIN PERFORM 1; END; $It$ LANGUAGE plpgsql',
      ]) {
        final (status, saved) = await answerTo(() async {
          await insert('bench');
          await DB.unprepared(block);
          await DB.select('SELECT * from orders WHERE id > ?', [0]);
        }, cutAfter: 'from orders');
        expect(saved, isEmpty);
        expect(status, 503, reason: block);
      }
    });

    test('a COMMIT behind a comment that a carriage return ends', () async {
      final (status, saved) = await answerTo(
        () async {
          await insert('bench');
          await DB.unprepared('SELECT 1; -- it\rCOMMIT');
        },
        cutAfter: 'commit',
        saves: 1,
      );
      expect(saved, ['bench']);
      expect(status, 500);
    });
    return;
  }

  test(
    'with autocommit off an open transaction need not be the first: no 503',
    () async {
      final (status, saved) = await answerTo(
        () async {
          await insert('bench');
          await tolerated(
            DB.statement('CREATE TABLE orders (id INT)'),
          ); // It is there: 1050.
          await insert('stool');
          await insert('shelf');
        },
        cutAfter: 'shelf',
        saves: 1,
        more: {'DB_INIT_COMMANDS': 'SET autocommit = 0'},
      );
      expect(saved, ['bench']);
      expect(status, 500);
    },
  );

  test('a proxy that does not pass on that a transaction is open says nothing '
      'by its silence: no 503', () async {
    final (status, saved) = await answerTo(
      () async {
        await insert('bench');
        await DB.statement('CREATE INDEX by_item ON orders (item)');
        await insert('stool');
      },
      cutAfter: 'stool',
      hidesTransaction: true,
      saves: 2,
    );
    expect(saved, ['bench', 'stool']);
    expect(status, 500);
  });

  test('nor of one that committed nothing: 503', () async {
    final (status, saved) = await answerTo(
      () async {
        await insert('bench');
        await insert('stool');
      },
      cutAfter: 'stool',
      hidesTransaction: true,
    );
    expect(saved, isEmpty);
    expect(status, 503);
  });
}
