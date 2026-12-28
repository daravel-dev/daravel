@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query_executor.dart' show LostTransaction;
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// Counts what ran, for a worker whose database goes away.
final class Quiet extends Job {
  const Quiet();

  static int handled = 0;

  @override
  String get jobName => 'quiet';
  @override
  int get tries => 1;
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => handled++;
}

/// What an application answers and logs while its database server is gone, on
/// PostgreSQL with each client. A mistake of the configuration stays a `500`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('database outage (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final (client, shared) in [
    ('daravel', false),
    ('daravel', true),
    ('package', false),
  ]) {
    group(
      'PostgreSQL, client $client${shared ? ', shared reads' : ''}',
      () => databaseOutageTests(
        StoreServer.postgres(url, 'outage_$client${shared ? '_shared' : ''}'),
        env: {
          'DB_PGSQL_CLIENT': client,
          if (shared) 'DB_PGSQL_SHARED_READS': '8',
        },
        sleep: 'SELECT pg_sleep(5)',
        slowWrite: "INSERT INTO orders (item) SELECT 'slow' FROM pg_sleep(5)",
        endsWithWord: true,
        refusesAfterCommit: client == 'daravel',
        kill:
            'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
            "WHERE query LIKE '%pg_sleep(5)' "
            'AND datname = current_database()',
      ),
    );
  }

  group(
    'PostgreSQL, reads that share a connection',
    () => sharedReadTests(
      StoreServer.postgres(url, 'outage_lines'),
      setting: 'DB_PGSQL_SHARED_READS',
      endSession: endSessions,
    ),
  );
  for (final client in ['daravel', 'package']) {
    group(
      'PostgreSQL, a kept statement, client $client',
      () => keptStatementTests(
        StoreServer.postgres(url, 'outage_kept_$client'),
        client: client,
      ),
    );
  }

  group(
    'PostgreSQL, too many connections (53300)',
    () => connectionLimitTests(
      StoreServer.postgres(url, 'outage_limit'),
      create: const [
        'DROP ROLE IF EXISTS $limitedUser',
        "CREATE ROLE $limitedUser LOGIN PASSWORD 'secret' CONNECTION LIMIT 1",
      ],
      drop: 'DROP ROLE $limitedUser',
    ),
  );
}

/// Ends every session of the applications under test, with a word of the
/// server.
const String endSessions =
    'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
    'WHERE pid <> pg_backend_pid() AND datname = current_database()';

/// Reads that share a connection ([setting]): all of them only read, so none
/// of them is in doubt, whatever becomes of the connection. [endSession] ends
/// it on the server. `daravel_mysql/test/database_stores_test.dart` runs this
/// on MySQL and MariaDB.
void sharedReadTests(
  StoreServer server, {
  required String setting,
  required String endSession,
}) {
  server.prepare();
  final env = {
    setting: '8',
    'DB_POOL_SIZE': '1',
    // The one that shares, also in a run that names the other for all tests.
    'DB_PGSQL_CLIENT': 'daravel',
  };

  Future<List<int>> statuses(Iterable<Future<TestResponse>> answers) async => [
    for (final answer in await Future.wait(answers))
      () {
        expect(
          answer.headers['retry-after'],
          answer.status == 503 ? isNotNull : isNull,
        );
        return answer.status;
      }(),
  ];

  test('lost with several on it: 503 for each', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    var together = 0, alone = 0;
    while (together < 5) {
      await outage.expectBack();
      for (var i = 0; i < 3; i++) {
        // Alone until it is known to be short.
        expect((await outage.client.get('/find/warm')).status, 200);
      }
      // The first goes alone; the others wait for it and go together.
      proxy.cutAfter = 'last';
      final got = await statuses([
        for (var i = 0; i < 6; i++) outage.client.get('/find/one$i'),
        outage.client.get('/find/last'),
      ]);
      expect(proxy.cutAfter, isNull);
      expect(got, everyElement(anyOf(200, 503)));
      // One connection, so more than one can only have shared it.
      if (got.where((status) => status == 503).length > 1) {
        together++;
        continue;
      }
      // A round that says nothing: the read took long before, as it does on a
      // busy machine, and goes alone for a second.
      expect(++alone, lessThan(20), reason: 'several in $together rounds only');
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('ended by the server: 503, or an answer of another connection, and no '
      'write behind them is there after a 503', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    final admin = await server.boot();
    var saved = 0, inDoubt = 0;
    for (var round = 0; round < 10; round++) {
      await outage.expectBack();
      for (var i = 0; i < 3; i++) {
        await outage.client.get('/find/warm');
      }
      final reads = [
        for (var i = 0; i < 12; i++) outage.client.get('/find/lamp'),
      ];
      final writes = [for (var i = 0; i < 4; i++) outage.client.get('/insert')];
      await Future<void>.delayed(Duration(microseconds: 500 * round));
      final ending = admin.run(() async {
        try {
          await DB.unprepared(endSession);
        } on QueryException catch (error) {
          // MySQL's "unknown thread": the proxy has ended it just before.
          if (!'${error.previous}'.contains('[1094]')) {
            rethrow;
          }
        }
      });
      if (round.isOdd) {
        // Also what they are sent on next.
        proxy.away();
      }
      expect(await statuses(reads), everyElement(anyOf(200, 503)));
      for (final status in await statuses(writes)) {
        expect(status, anyOf(200, 500, 503));
        saved += status == 200 ? 1 : 0;
        inDoubt += status == 500 ? 1 : 0;
      }
      await ending;
      proxy.back();
    }
    expect(
      await outage.countOf(server, 'lamp'),
      inInclusiveRange(saved, saved + inDoubt),
    );
  });
}

/// A statement that a connection keeps and that the server no longer has: our
/// own client prepares it again and sends it a second time by itself. What
/// happened to that last try is what counts, for the first ran nothing.
void keptStatementTests(StoreServer server, {required String client}) {
  server.prepare();
  final sendsAgain = client == 'daravel';
  final env = {'DB_PGSQL_CLIENT': client, 'DB_POOL_SIZE': '1'};

  /// An application whose one connection keeps the statements of [paths].
  Future<(_Outage, ServerProxy)> keeping(List<String> paths) async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    for (var i = 0; i < 4; i++) {
      for (final path in paths) {
        expect((await outage.client.get(path)).status, 200);
      }
    }
    if (sendsAgain) {
      // They go by their name now, without their text.
      proxy.cutAfter = '"orders"';
      for (final path in paths) {
        expect((await outage.client.get(path)).status, 200);
      }
      expect(proxy.cutAfter, isNotNull);
      proxy.cutAfter = null;
    }
    return (outage, proxy);
  }

  test('lost at once: a write may have run, a read is a 503', () async {
    final (outage, proxy) = await keeping(['/insert', '/find/lamp']);
    proxy.cutAfter = 'lamp';
    await outage.expectMayHaveRun('/insert');
    expect(proxy.cutAfter, isNull);
    final lamps = sendsAgain ? 6 : 5;
    expect(await outage.countOf(server, 'lamp', atLeast: lamps), lamps);
    await outage.expectBack();
    proxy.cutAfter = 'lamp';
    await outage.expectUnavailable('/find/lamp');
    expect(proxy.cutAfter, isNull);
  });

  test('prepared again and then lost: a write may have run', () async {
    final (outage, proxy) = await keeping(['/insert']);
    expect((await outage.client.get('/forget')).status, 200);
    // The first try has the name of the statement, the second its text.
    proxy.cutAfter = 'insert into';
    await outage.expectMayHaveRun('/insert');
    expect(proxy.cutAfter, isNull);
    expect(await outage.countOf(server, 'lamp', atLeast: 6), 6);
  }, skip: sendsAgain ? null : 'this client sends nothing by itself');

  test('prepared again, and the server ends the session before it has it: '
      '503, and it is not there', () async {
    final (outage, proxy) = await keeping(['/insert']);
    final admin = await server.boot();
    expect((await outage.client.get('/forget')).status, 200);
    proxy
      ..holdAt = 'insert into'
      ..onHeld = () {
        unawaited(admin.run(() => DB.unprepared(endSessions)));
      };
    await outage.expectUnavailable('/insert');
    expect(proxy.holdAt, isNull);
    expect(await outage.countOf(server, 'lamp', atLeast: 5), 5);
  }, skip: sendsAgain ? null : 'this client sends nothing by itself');

  test('prepared again and then lost: a read is a 503', () async {
    final (outage, proxy) = await keeping(['/find/lamp']);
    expect((await outage.client.get('/forget')).status, 200);
    proxy.cutAfter = 'from "orders"';
    await outage.expectUnavailable('/find/lamp');
    expect(proxy.cutAfter, isNull);
  }, skip: sendsAgain ? null : 'this client sends nothing by itself');
}

/// The account of [connectionLimitTests], with the password `secret`.
const String limitedUser = 'daravel_outage_limited';

/// A server that takes no more connections, on [server] as a user who may
/// [create] an account that may have one.
void connectionLimitTests(
  StoreServer server, {
  required List<String> create,
  required String drop,
}) {
  server.prepare();

  test('too many connections: 503 until one is free', () async {
    final admin = await server.boot();
    await admin.run(() async {
      for (final sql in create) {
        await DB.unprepared(sql);
      }
    });
    addTearDown(() => admin.run(() => DB.unprepared(drop)));
    final address = Uri.parse(server.address);
    final env = {
      'DB_URL': '${address.replace(userInfo: '$limitedUser:secret')}',
    };
    final holder = await server.boot(env: env);
    await holder.run(() => DB.select('SELECT 1'));
    final outage = await _Outage.boot(server, env: env);
    await outage.expectUnavailable('/read');
    await outage.expectUnavailable('/transaction');
    await holder.shutdown();
    await outage.expectBack();
  });
}

/// The suite, for each server; [kill] ends the session that runs [sleep] or
/// [slowWrite], with an error of its own when it [endsWithWord]. A client that
/// [refusesAfterCommit] sends nothing more of a transaction whose body has
/// ended it.
/// `daravel_mysql/test/database_stores_test.dart` runs it on MySQL and
/// MariaDB.
void databaseOutageTests(
  StoreServer server, {
  required String sleep,
  required String slowWrite,
  required String kill,
  bool endsWithWord = false,
  bool refusesAfterCommit = false,
  Map<String, String> env = const {},
}) {
  server.prepare(migrations: const [CreateCacheTable(), CreateJobsTable()]);

  test('a server that goes away: 503 with Retry-After for a statement and a '
      'transaction, and 200 when it is back', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    await outage.expectBack();
    proxy.away();
    for (var i = 0; i < 6; i++) {
      await outage.expectUnavailable('/read');
      await outage.expectUnavailable('/transaction');
    }
    proxy.back();
    await outage.expectBack();
  });

  test('a server that was never there: refused, 503', () async {
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    final outage = await _Outage.boot(
      server,
      env: {...env, ...server.at(port)},
    );
    await outage.expectUnavailable('/read');
    await outage.expectUnavailable('/transaction');
  });

  test('a server that was never there: a rate limit kept in it counts here '
      'meanwhile', () async {
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    final app = await server.boot(
      env: {...env, ...server.at(port), 'CACHE_LIMITER': 'database'},
      build: (builder) => builder.withRouting(
        web: (router) => router.group((limited) {
          limited.get('/limited', (_) => 'served');
        }, middleware: [const ThrottleMiddleware(maxAttempts: 2)]),
      ),
    );
    final client = TestClient(app);
    expect(
      [for (var i = 0; i < 3; i++) (await client.get('/limited')).status],
      [200, 200, 429],
    );
  });

  test('a flood is one line a second with `suppressed`', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    await outage.expectBack();
    proxy.away();
    final watch = Stopwatch()..start();
    var sent = 0;
    while (watch.elapsedMilliseconds < 2200) {
      await outage.expectUnavailable(sent.isEven ? '/read' : '/transaction');
      sent++;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final lines = outage.log.records;
    expect(lines.length, inInclusiveRange(2, 4), reason: '$sent requests');
    expect(lines.last.context['suppressed'], greaterThan(5));
    expect('${lines.first.error}', contains(server.connection));
  });

  test('a session the server ends under its statement: 503', () async {
    final outage = await _Outage.boot(server, env: env, sleep: sleep);
    final admin = await server.boot();
    final answer = outage.client.get('/sleep');
    var ended = false;
    unawaited(answer.then((_) => ended = true));
    while (!ended) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await admin.run(() => DB.unprepared(kill));
    }
    expect((await answer).status, 503);
  });

  test('a loss in a transaction: 503, also when its body goes on', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      proxy: proxy,
      env: env,
      cut: () {
        proxy.away();
        Timer(const Duration(milliseconds: 50), proxy.back);
      },
    );
    for (final path in ['/lost', '/lost-nested', '/lost-caught']) {
      await outage.expectBack();
      await outage.expectUnavailable(path);
    }
  });

  test('a write whose answer is lost is no 503: it may have happened, and a '
      'proxy that sends it again would write twice', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    for (final (path, item, cutAfter) in [
      // The value: it goes with the statement, not with its preparation.
      ('/insert', 'lamp', 'lamp'),
      ('/insert-id', 'desk', 'desk'),
      ('/statement', 'chair', 'chair'),
      ('/script', 'shelf', 'shelf'),
      ('/write', 'book', 'commit'),
      ('/own-commit', 'pen', 'commit'),
    ]) {
      await outage.expectBack();
      proxy.cutAfter = cutAfter;
      await outage.expectMayHaveRun(path);
      expect(proxy.cutAfter, isNull, reason: '$path was not cut');
      // The server got it, so here it did happen.
      expect(await outage.countOf(server, item, atLeast: 1), 1, reason: path);
    }
  });

  test('its error says so, and is no outage', () async {
    final proxy = await server.proxy();
    final app = await server.boot(proxy: proxy, env: env);
    await app.run(() async {
      await DB.select('SELECT 1');
      proxy.cutAfter = 'insert into';
      await expectLater(
        DB.table('orders').insert({'item': 'lamp'}),
        throwsA(
          isA<UnknownWriteException>()
              .having((e) => e.sql, 'sql', contains('orders'))
              .having((e) => e.message, 'message', contains('may have run')),
        ),
      );
    });
  });

  test('every 503 to a write is one that did not happen', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    await outage.expectBack();
    var saved = 0, inDoubt = 0;
    for (var round = 0; round < 12; round++) {
      // While some are on their way: before, in and after the statement.
      final answers = [
        for (var i = 0; i < 6; i++)
          outage.client.get(i.isEven ? '/insert' : '/insert-two'),
      ];
      await Future<void>.delayed(Duration(microseconds: 700 * round));
      proxy.away();
      for (final (i, answer) in (await Future.wait(answers)).indexed) {
        switch (answer.status) {
          case 200:
            saved += i.isEven ? 1 : 2;
          case 500:
            expect(answer.headers['retry-after'], isNull);
            inDoubt += i.isEven ? 1 : 2;
          case final status:
            expect(status, 503);
        }
      }
      proxy.back();
      await outage.expectBack();
    }
    expect(
      await outage.countOf(server, 'lamp'),
      inInclusiveRange(saved, saved + inDoubt),
    );
  });

  test('a read whose answer is lost is a 503', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    for (final path in ['/orders', '/count', '/with']) {
      await outage.expectBack();
      proxy.cutAfter = 'orders';
      await outage.expectUnavailable(path);
      expect(proxy.cutAfter, isNull, reason: '$path was not cut');
    }
  });

  test('a write lost before the COMMIT, or never sent, is a 503 and is not '
      'there', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    for (final path in ['/write', '/write-nested']) {
      await outage.expectBack();
      proxy.cutAfter = 'book';
      await outage.expectUnavailable(path);
      expect(proxy.cutAfter, isNull, reason: '$path was not cut');
    }
    await outage.expectBack();
    proxy.away();
    // Until the pool knows that its connections are closed.
    for (var i = 0; i < 6; i++) {
      await outage.expectUnavailable('/read');
    }
    for (var i = 0; i < 6; i++) {
      for (final path in ['/insert', '/insert-id', '/script', '/write']) {
        await outage.expectUnavailable(path);
      }
    }
    expect(await outage.countOf(server, null), 0);
  });

  test('a transaction whose connection is lost before its COMMIT is sent is a '
      '503 and is not there, unless its body has committed', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      proxy: proxy,
      env: env,
      cut: () {
        proxy.away();
        Timer(const Duration(milliseconds: 50), proxy.back);
      },
    );
    await outage.expectBack();
    await outage.expectUnavailable('/cut-at-the-end');
    expect(await outage.countOf(server, 'stand'), 0);
    await outage.expectBack();
    await outage.expectMayHaveRun('/cut-after-commit-sql');
    expect(await outage.countOf(server, 'stand', atLeast: 1), 1);
    // An error of the body itself is no outage of the database.
    await outage.expectBack();
    await outage.expectMayHaveRun('/api-gone');
    // On a machine that is very busy this process has heard of the end of the
    // test's own connection for 100 ms, and not of the other: then the COMMIT
    // is sent, and nobody knows. That has been seen once.
  }, retry: 2);

  test('a write in a transaction that a change of the schema has committed is '
      'on its own', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    await outage.expectBack();
    proxy.cutAfter = 'stool';
    if (server.connection == 'pgsql') {
      await outage.expectUnavailable('/after-schema');
    } else {
      await outage.expectMayHaveRun('/after-schema');
    }
    expect(proxy.cutAfter, isNull);
    final saved = server.connection == 'pgsql' ? 0 : 1;
    expect(await outage.countOf(server, 'stool', atLeast: saved), saved);
  });

  test('so is one after a COMMIT of the application, and a read then is no '
      'reason to send the request again', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    for (final (path, item, saved) in [
      ('/after-commit-sql', 'stool', refusesAfterCommit ? 0 : 1),
      ('/read-after-commit-sql', 'bench', 2),
    ]) {
      await outage.expectBack();
      proxy.cutAfter = item == 'stool' ? item : 'from orders';
      await outage.expectMayHaveRun(path);
      expect(
        proxy.cutAfter,
        refusesAfterCommit ? isNotNull : isNull,
        reason: path,
      );
      proxy.cutAfter = null;
      expect(await outage.countOf(server, item, atLeast: saved), saved);
    }
    // The first statement of a transaction, and one after an error.
    for (final path in ['/write', '/write-after-error']) {
      await outage.expectBack();
      proxy.cutAfter = 'book';
      await outage.expectUnavailable(path);
      expect(proxy.cutAfter, isNull, reason: path);
    }
    expect(await outage.countOf(server, 'book'), 0);
  });

  test('an outage in work after the commit is no 503: the transaction is '
      'saved', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      proxy: proxy,
      env: env,
      cut: proxy.away,
    );
    for (final (path, saved) in [
      ('/after-commit', 1),
      ('/after-nested', 2),
      ('/after-commit-gone', 3),
      ('/after-commit-late', 4),
    ]) {
      await outage.expectBack();
      final answer = await outage.client.get(path);
      expect(answer.status, 500, reason: path);
      expect(answer.headers['retry-after'], isNull);
      // Of an outage only the first line in a second is written: this path's own,
      // with the savepoint around it, or that of the path before.
      final error = outage.log.records.last.error;
      expect(
        error is LostTransaction ? error.cause : error,
        isA<DatabaseUnreachableException>(),
      );
      proxy.back();
      expect(await outage.countOf(server, 'sofa', atLeast: saved), saved);
    }
  });

  test('a write in a transaction on another connection goes by the '
      'transaction of its own connection', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(server, proxy: proxy, env: env);
    await outage.expectBack();
    proxy.cutAfter = 'book';
    await outage.expectUnavailable('/write-in-other');
    expect(proxy.cutAfter, isNull);
    expect(await outage.countOf(server, null), 0);
    // Here that one has committed, and the innermost is still open.
    await outage.expectBack();
    proxy.cutAfter = 'stool';
    await outage.expectMayHaveRun('/write-in-other-after-commit-sql');
    expect(proxy.cutAfter, refusesAfterCommit ? isNotNull : isNull);
    proxy.cutAfter = null;
    final stools = refusesAfterCommit ? 0 : 1;
    expect(await outage.countOf(server, 'stool', atLeast: stools), stools);
  });

  test('a transaction that was committed and opened again is no longer one '
      'of which nothing is saved', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      proxy: proxy,
      env: env,
      cut: () {
        proxy.away();
        Timer(const Duration(milliseconds: 50), proxy.back);
      },
    );
    final isPostgres = server.connection == 'pgsql';
    var saved = 0;
    for (final (path, commits) in [
      // A change of the schema is a part of the transaction on PostgreSQL.
      ('/nested-after-schema', !isPostgres),
      ('/cut-after-nested-after-schema', !isPostgres),
      if (!isPostgres) ('/after-failed-schema', true),
      ('/after-chain', true),
      ('/after-new-begin', true),
    ]) {
      await outage.expectBack();
      proxy.cutAfter = path.startsWith('/cut') ? null : 'stool';
      if (commits) {
        saved++;
        await outage.expectMayHaveRun(path);
      } else {
        await outage.expectUnavailable(path);
      }
      // Our PostgreSQL client sends nothing more, also after a new BEGIN.
      final isRefused =
          isPostgres && refusesAfterCommit && path == '/after-new-begin';
      expect(proxy.cutAfter, isRefused ? isNotNull : isNull, reason: path);
      proxy.cutAfter = null;
      expect(
        await outage.countOf(server, 'bench', atLeast: saved),
        saved,
        reason: path,
      );
    }
  });

  test('a COMMIT without an answer on another connection is not forgotten '
      'when the savepoint around it is lost too', () async {
    final proxy = await server.proxy();
    final otherProxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      proxy: proxy,
      otherProxy: otherProxy,
      env: env,
      cut: () {
        proxy.away();
        otherProxy.cutAfter = 'commit';
      },
    );
    await outage.expectBack();
    await outage.expectMayHaveRun('/unknown-in-other');
    expect(otherProxy.cutAfter, isNull);
    expect(await outage.countOf(server, 'stand', atLeast: 1), 1);
  });

  test('a transaction inside one on another connection is a 500 when its own '
      'body has committed it', () async {
    final proxy = await server.proxy();
    final outage = await _Outage.boot(
      server,
      otherProxy: proxy,
      env: env,
      cut: () {
        proxy.away();
        Timer(const Duration(milliseconds: 50), proxy.back);
      },
    );
    await outage.expectBack();
    await outage.expectMayHaveRun('/other-cut-after-commit-sql');
    expect(await outage.countOf(server, 'stand', atLeast: 1), 1);
  });

  test('a write the server ends is a 503 when it says so', () async {
    final outage = await _Outage.boot(server, env: env, sleep: slowWrite);
    final admin = await server.boot();
    final answer = outage.client.get('/slow-write');
    var ended = false;
    unawaited(answer.then((_) => ended = true));
    while (!ended) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await admin.run(() => DB.unprepared(kill));
    }
    final status = (await answer).status;
    if (endsWithWord) {
      expect(status, 503);
      expect(await outage.countOf(server, null), 0);
    } else {
      // The connection is closed without a word, and MySQL has saved the row.
      expect(status, 500);
    }
  });

  group('a mistake of the configuration stays a 500 that the log names:', () {
    for (final (what, change, named) in [
      (
        'a wrong password',
        (Uri uri) => uri.replace(userInfo: '${uri.userInfo}-wrong'),
        RegExp('password|Access denied', caseSensitive: false),
      ),
      (
        'an unknown database',
        (Uri uri) => uri.replace(path: '/daravel_no_such'),
        RegExp('daravel_no_such'),
      ),
      (
        'a wrong host',
        (Uri uri) => uri.replace(host: 'no-such-host.invalid'),
        RegExp(r'no-such-host\.invalid'),
      ),
    ]) {
      test(what, () async {
        final outage = await _Outage.boot(
          server,
          env: {...env, 'DB_URL': '${change(Uri.parse(server.address))}'},
        );
        for (var i = 0; i < 20; i++) {
          final answer = await outage.client.get('/read');
          expect(answer.status, 500);
          expect(answer.headers['retry-after'], isNull);
        }
        final lines = outage.log.records;
        expect('${lines.first.error}', matches(named));
        expect(lines.first.stackTrace, isNotNull);
        expect(lines.length, lessThan(15), reason: 'it may not fill the disk');
      });
    }
  });

  test(
    'a queue worker counts no attempt for a database that is gone',
    () async {
      final proxy = await server.proxy();
      final app = await server.boot(
        proxy: proxy,
        env: {...env, 'QUEUE_CONNECTION': 'database'},
        build: (builder) =>
            builder.withJobs([JobDefinition('quiet', (_) => const Quiet())]),
      );
      Quiet.handled = 0;
      await app.run(() async {
        await Queue.push(const Quiet());
        final worker = QueueWorker(Queue.manager);
        proxy.away();
        for (var i = 0; i < 3; i++) {
          expect(
            await worker.runNextJob(Queue.connection(), const WorkerOptions()),
            isFalse,
          );
        }
        proxy.back();
        final row = (await DB.table('jobs').get()).single;
        expect(row['attempts'], 0);
        expect(await DB.table('failed_jobs').count(), 0);
        expect(
          await worker.runNextJob(Queue.connection(), const WorkerOptions()),
          isTrue,
        );
        expect(Quiet.handled, 1);
      });
    },
  );
}

/// An application on the server, with what it logs.
final class _Outage {
  _Outage._(this.client, this.log);

  final TestClient client;
  final MemoryHandler log;

  static Future<_Outage> boot(
    StoreServer server, {
    ServerProxy? proxy,
    ServerProxy? otherProxy,
    Map<String, String> env = const {},
    String sleep = 'SELECT 1',
    void Function()? cut,
  }) async {
    // Work that is not the database's, until the loss is known and a proxy
    // that comes back is there again.
    Future<void> cutAndWork() async {
      await (proxy ?? otherProxy)!.untilHeard(cut!);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    final app = await server.boot(
      proxy: proxy,
      env: env,
      // A second connection to the same server.
      build: (builder) => builder
          .withDatabaseConnection('other', (_) {
            final uri = Uri.parse(server.address);
            final url = otherProxy == null
                ? uri
                : uri.replace(host: '127.0.0.1', port: otherProxy.port);
            return ConnectionConfig.fromUrl('$url');
          })
          .withRouting(
            web: (router) => router
              ..get('/read', (_) => DB.select('SELECT 1 AS one'))
              ..get('/sleep', (_) => DB.select(sleep))
              ..get('/slow-write', (_) async {
                await DB.statement(sleep);
                return 'done';
              })
              ..get('/orders', (_) => DB.table('orders').get())
              ..get(
                '/count',
                (_) async => '${await DB.table('orders').count()}',
              )
              ..get(
                '/with',
                (_) => DB.select(
                  'WITH o AS (SELECT * FROM orders) SELECT * FROM o',
                ),
              )
              ..get(
                '/find/{item}',
                (request) => DB
                    .table('orders')
                    .where('item', request.param('item'))
                    .limit(5)
                    .get(),
              )
              // The client does not see that its statements are gone.
              ..get('/forget', (_) async {
                await DB.unprepared(
                  r"DO $$ BEGIN EXECUTE 'DEALLOCATE ALL'; END $$",
                );
                return 'done';
              })
              ..get('/insert', (_) async {
                await DB.table('orders').insert({'item': 'lamp'});
                return 'done';
              })
              ..get('/insert-two', (_) async {
                await DB.table('orders').insert([
                  {'item': 'lamp'},
                  {'item': 'lamp'},
                ]);
                return 'done';
              })
              ..get(
                '/insert-id',
                (_) async =>
                    '${await DB.table('orders').insertGetId({'item': 'desk'})}',
              )
              ..get('/statement', (_) async {
                await DB.statement('INSERT INTO orders (item) VALUES (?)', [
                  'chair',
                ]);
                return 'done';
              })
              ..get('/script', (_) async {
                await DB.unprepared(
                  "INSERT INTO orders (item) VALUES ('shelf')",
                );
                return 'done';
              })
              ..get(
                '/write-nested',
                (_) => DB.transaction(
                  () => DB.transaction(
                    () => DB.table('orders').insert({'item': 'book'}),
                  ),
                ),
              )
              ..get(
                '/transaction',
                (_) => DB.transaction(() => DB.select('SELECT 1 AS one')),
              )
              ..get('/lost', (_) {
                return DB.transaction(() async {
                  await DB.select('SELECT 1');
                  cut!();
                  return DB.select('SELECT 2');
                });
              })
              ..get('/cut-at-the-end', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'stand'});
                  await cutAndWork();
                  return 'done';
                });
              })
              ..get('/cut-after-commit-sql', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'stand'});
                  await DB.unprepared('COMMIT');
                  await cutAndWork();
                  return 'done';
                });
              })
              ..get('/nested-after-schema', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.statement('CREATE INDEX by_item ON orders (item)');
                  return DB.transaction(
                    () => DB.table('orders').insert({'item': 'stool'}),
                  );
                });
              })
              ..get('/cut-after-nested-after-schema', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.statement('CREATE INDEX by_name ON orders (item)');
                  await DB.transaction(
                    () => DB.table('orders').insert({'item': 'stool'}),
                  );
                  await cutAndWork();
                  return 'done';
                });
              })
              ..get('/after-failed-schema', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  try {
                    await DB.statement('CREATE TABLE orders (id INT)');
                  } on QueryException {
                    // It is there. MySQL has committed all the same.
                  }
                  return DB.table('orders').insert({'item': 'stool'});
                });
              })
              ..get('/after-chain', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.unprepared('COMMIT AND CHAIN');
                  return DB.table('orders').insert({'item': 'stool'});
                });
              })
              ..get('/after-new-begin', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.unprepared('COMMIT');
                  await DB.unprepared('START TRANSACTION');
                  return DB.table('orders').insert({'item': 'stool'});
                });
              })
              ..get('/after-commit-gone', (_) {
                return DB
                    .transaction(() async {
                      await DB.table('orders').insert({'item': 'sofa'});
                      await DB.afterCommit(() async {
                        await DB.transaction(() async {
                          await DB.select('SELECT 1');
                          try {
                            await DB.transaction(() async {
                              cut!();
                              await DB.select('SELECT 2');
                            });
                          } on Exception {
                            // A row that the callback can do without.
                          }
                        });
                      });
                    })
                    .then((_) => 'done');
              })
              ..get('/after-commit-late', (_) async {
                final committed = Completer<void>();
                late final Future<void> work;
                await DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'sofa'});
                  work = committed.future.then(
                    (_) => DB.afterCommit(() async {
                      cut!();
                      await DB.transaction(() => DB.select('SELECT 1'));
                    }),
                  );
                });
                committed.complete();
                await work;
                return 'done';
              })
              ..get('/unknown-in-other', (_) {
                return DB.transaction(() async {
                  await DB.select('SELECT 1');
                  try {
                    await DB.transaction(
                      () => DB.transaction(() async {
                        await DB.table('orders', connection: 'other').insert({
                          'item': 'stand',
                        });
                        cut!();
                      }, connection: 'other'),
                    );
                  } on Exception {
                    // The body goes on without it.
                  }
                  return 'done';
                });
              })
              ..get('/other-cut-after-commit-sql', (_) {
                return DB.transaction(
                  () => DB.transaction(() async {
                    await DB.table('orders', connection: 'other').insert({
                      'item': 'stand',
                    });
                    await DB.manager.unprepared('COMMIT', 'other');
                    await cutAndWork();
                    return 'done';
                  }, connection: 'other'),
                );
              })
              ..get('/write-in-other', (_) {
                return DB.transaction(
                  () => DB.transaction(() async {
                    await DB.table('orders', connection: 'other').insert({
                      'item': 'stand',
                    });
                    return DB.table('orders').insert({'item': 'book'});
                  }, connection: 'other'),
                );
              })
              ..get('/write-in-other-after-commit-sql', (_) {
                return DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.unprepared('COMMIT');
                  return DB.transaction(
                    () => DB.table('orders').insert({'item': 'stool'}),
                    connection: 'other',
                  );
                });
              })
              ..get('/api-gone', (_) {
                return DB.transaction<String>(() async {
                  await DB.table('orders').insert({'item': 'stand'});
                  throw const SocketException('Connection refused');
                });
              })
              ..get('/lost-nested', (_) {
                return DB.transaction(() async {
                  await DB.select('SELECT 1');
                  return DB.transaction(() async {
                    cut!();
                    return DB.select('SELECT 2');
                  });
                });
              })
              ..get('/lost-caught', (_) {
                return DB.transaction(() async {
                  await DB.select('SELECT 1');
                  try {
                    await DB.transaction(() async {
                      cut!();
                      await DB.select('SELECT 2');
                    });
                  } on Exception {
                    // The body goes on without it.
                  }
                  return DB.select('SELECT 3');
                });
              })
              ..get(
                '/write',
                (_) => DB.transaction(
                  () => DB.table('orders').insert({'item': 'book'}),
                ),
              )
              ..get(
                '/after-schema',
                (_) => DB.transaction(() async {
                  await DB.unprepared('CREATE INDEX by_item ON orders (item)');
                  return DB.table('orders').insert({'item': 'stool'});
                }),
              )
              ..get(
                '/after-commit-sql',
                (_) => DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.unprepared('COMMIT');
                  return DB.table('orders').insert({'item': 'stool'});
                }),
              )
              ..get(
                '/read-after-commit-sql',
                (_) => DB.transaction(() async {
                  await DB.table('orders').insert({'item': 'bench'});
                  await DB.unprepared('COMMIT');
                  // With a value: MySQL has a text without one checked first.
                  return DB.select('SELECT * from orders WHERE id > ?', [0]);
                }),
              )
              ..get(
                '/write-after-error',
                (_) => DB.transaction(() async {
                  await DB.select('SELECT 1');
                  try {
                    await DB.transaction(
                      () => DB.select('SELECT no_such_column'),
                    );
                  } on QueryException {
                    // The savepoint is rolled back.
                  }
                  return DB.table('orders').insert({'item': 'book'});
                }),
              )
              ..get('/after-commit', (_) {
                return DB
                    .transaction(() async {
                      await DB.table('orders').insert({'item': 'sofa'});
                      await DB.afterCommit(() async {
                        cut!();
                        for (var i = 0; i < 6; i++) {
                          // Until no connection is left that was open.
                          await DB
                              .select('SELECT 1')
                              .then<void>((_) {}, onError: (_) {});
                        }
                        await DB.table('orders').insert({'item': 'sofa'});
                      });
                    })
                    .then((_) => 'done');
              })
              ..get('/after-nested', (_) {
                return DB
                    .transaction(() async {
                      await DB.transaction(() async {
                        await DB.table('orders').insert({'item': 'sofa'});
                        await DB.afterCommit(() async {
                          cut!();
                          await DB.transaction(() => DB.select('SELECT 1'));
                        });
                      });
                    })
                    .then((_) => 'done');
              })
              ..get('/own-commit', (_) async {
                await DB.unprepared(
                  "BEGIN; INSERT INTO orders (item) VALUES ('pen'); COMMIT",
                );
                return 'done';
              }),
          ),
    );
    final log = MemoryHandler();
    app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
    return _Outage._(TestClient(app), log);
  }

  Future<void> expectUnavailable(String path) async {
    final answer = await client.get(path);
    expect(
      answer.status,
      503,
      reason: '$path ${log.records.lastOrNull?.error}',
    );
    expect(jsonDecode(answer.body), {'message': 'Service Unavailable'});
    expect(answer.headers['retry-after'], anyOf('1', '2', '3'));
    expect(answer.headers['cache-control'], contains('no-store'));
  }

  /// A `500` that does not ask for another try, named in the log.
  Future<void> expectMayHaveRun(String path) async {
    final answer = await client.get(path);
    expect(answer.status, 500, reason: path);
    expect(answer.headers['retry-after'], isNull, reason: path);
    expect(jsonDecode(answer.body), {'message': 'Server Error'});
  }

  /// The orders of [item], or all, as the server has them; with [atLeast] it
  /// has ten seconds until they are that many.
  Future<int> countOf(
    StoreServer server,
    String? item, {
    int atLeast = 0,
  }) async {
    final admin = await server.boot();
    final waited = Stopwatch()..start();
    var counted = 0;
    do {
      // The server may still be at a statement whose client has gone.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      counted = await admin.run(() {
        final orders = DB.table('orders');
        return (item == null ? orders : orders.where('item', item)).count();
      });
    } while (counted < atLeast && waited.elapsed < const Duration(seconds: 10));
    await admin.shutdown();
    return counted;
  }

  /// Within a few requests: connections that are gone leave the pool.
  Future<void> expectBack() async {
    var status = 0;
    for (var i = 0; i < 20 && status != 200; i++) {
      status = (await client.get('/transaction')).status;
      if (status != 200) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    expect(status, 200);
  }
}
