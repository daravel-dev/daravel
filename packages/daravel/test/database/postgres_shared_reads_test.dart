import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_errors.dart';
import 'package:daravel/src/database/postgres/pg_shared_reads.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:daravel/src/database/query/sql_tokens.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import '../support/far_away.dart';
import 'support/fake_postgres.dart';
import 'support/fake_tls_postgres.dart';

/// Short reads that share a connection (`DB_PGSQL_SHARED_READS`), against a
/// server that answers when and what a test says.
void main() {
  const read = r'SELECT $1::int8 AS n';

  /// The error of a read whose session the server ended: an outage, for it
  /// only read.
  final endedByServer = isA<DatabaseUnreachableException>().having(
    (e) => e.previous,
    'previous',
    isA<pg.ServerException>(),
  );

  test('What may share is one plain SELECT that is understood whole', () {
    for (final sql in [
      read,
      'select 1',
      r'SELECT * FROM "chirps" WHERE "chirps"."id" = $1 LIMIT $2',
      r'SELECT * FROM "authors" WHERE "id" IN ($1, $2) ORDER BY "id" DESC',
      'SELECT COUNT(*) AS aggregate FROM "a" WHERE "b" IS NULL',
      'SELECT EXISTS(SELECT * FROM "a" WHERE "b" = \$1) AS "exists"',
      'SELECT "a".*, (SELECT count(*) FROM "b" WHERE "b"."a_id" = "a"."id") '
          'AS "b_count" FROM "a"',
      "SELECT 'it''s for you; -- /* nextval(1) */' AS x, a - b, a / b",
      'SELECT "a"::numeric, COALESCE(SUM("b"), 0) FROM "c"',
      r'SELECT "for", "a"."update", t.delete FROM t WHERE "j"->>$1 = $2',
      'SELECT date_trunc(\'day\', "a") FROM "b" GROUP BY 1 HAVING count(*) > 1',
      'SELECT 1, 1.5, a.b, "a".b, a."b", a . b, t.* FROM t',
      'SELECT t.for, "t".into FROM t',
      'SELECT count(*) FILTER (WHERE "a" > 1) FROM "t" GROUP BY ("b")',
      'SELECT row_number() OVER (PARTITION BY ("a") ORDER BY ("b")) FROM "t"',
      'SELECT * FROM "a" INNER JOIN (SELECT 1 AS "id") AS "b" ON ("b"."id" = 1)',
      'SELECT * FROM "a" LEFT JOIN (SELECT 1 AS "id") AS "b" ON true',
    ]) {
      expect(isPlainRead(sql), isTrue, reason: sql);
    }
    for (final sql in [
      '',
      'SELECT * FROM a FOR UPDATE',
      'SELECT * FROM a FOR SHARE SKIP LOCKED',
      'select * from a for no key update',
      "SELECT set_config('a', 'b', false)",
      "SELECT nextval('s')",
      'SELECT pg_advisory_lock(1)',
      'SELECT pg_try_advisory_xact_lock (1)',
      'SELECT pg_sleep(1)',
      'SELECT PG_CATALOG.PG_SLEEP(1)',
      'SELECT my_function()',
      'SELECT app.lower(1)',
      'SELECT app . lower (1)',
      'SELECT "lower"(1)',
      'SELECT "my_function" (1)',
      'SELECT lo_create(0)',
      "SELECT * FROM dblink('x', 'y') AS t(a int)",
      'SELECT * INTO b FROM a',
      'WITH x AS (DELETE FROM a RETURNING *) SELECT * FROM x',
      'WITH x AS (SELECT 1) SELECT * FROM x',
      'SELECT 1; SELECT 2',
      'SELECT 1;',
      'SELECT 1 -- a',
      'SELECT 1 /* a */',
      '/* a */ SELECT 1',
      r'SELECT $$a$$',
      r'SELECT $a$nextval(1)$a$',
      r"SELECT 'a\' || nextval('s')--'",
      r"SELECT E'\'' ",
      "SELECT U&'a'",
      "SELECT 'a",
      'SELECT "a',
      'SELECT é FROM a',
      'EXPLAIN ANALYZE SELECT 1',
      'INSERT INTO a VALUES (1) RETURNING id',
      'UPDATE a SET b = 1',
      'TABLE a',
      '(SELECT 1',
      '(SELECT 1))',
      '(SELECT 1 INTO t)',
      '(SELECT 1) FOR SHARE',
      '(UPDATE a SET b = 1)',
      '()',
      'SHOW a',
      // Not proved, for no list has the type or the form.
      'SELECT a::my_type FROM t',
      'SELECT CAST(a AS int) FROM t',
      'SELECT a b FROM t',
      "SELECT date '2026-01-01'",
      "SELECT a 'x' FROM t",
      'SELECT a OVER (ORDER BY b) FROM t',
      'SELECT 1 .a FROM t',
      'SELECT 1.5.5',
      'SELECT a @>-1 FROM t',
      'SELECT a --1 FROM t',
      'SELECT a ---1 FROM t',
      'SELECT a.lower (b) FROM t',
      'SELECT',
      'SELECT a =',
      'SELECTED',
      // A number ends where the server says, not at the next space.
      'SELECT 42 AS id, 1. INTO TEMP t',
      'SELECT 1.INTO t',
      'SELECT * FROM t WHERE id = 1. FOR SHARE',
      'SELECT * FROM t WHERE id = 1.5 FOR SHARE',
      'SELECT * FROM t WHERE id = .5 FOR SHARE',
      'SELECT * FROM t WHERE id = 1e5 FOR SHARE',
      'SELECT * FROM t WHERE id = 1FOR SHARE',
      'SELECT 1INTO t',
      'SELECT 1.5INTO t',
      'SELECT 1e5INTO t',
      'SELECT 1_0INTO t',
      r'SELECT $1INTO t',
      r'SELECT $1. INTO t',
      "SELECT 'a'. INTO t",
      'SELECT (a). INTO t',
      'SELECT a . . INTO t',
      'SELECT t.* . INTO u',
      'SELECT a.1 INTO t',
      // Words that may be the name of a function.
      'SELECT by(1)',
      'SELECT filter(1)',
      'SELECT over (1)',
      'SELECT is(1, 2)',
      'SELECT join(1)',
      'SELECT like(a, b) FROM t',
      'SELECT NOT ilike(a, b) FROM t',
      'SELECT DISTINCT ON (a) over(1) FROM t',
      'SELECT a FROM t ORDER BY by(1)',
      'SELECT a FROM t GROUP BY a, by(1)',
      'SELECT a, by(1) FROM t',
      'SELECT a FROM t WHERE filter(1)',
      'SELECT a FROM t WHERE b BETWEEN SYMMETRIC like(a, b) AND 1',
    ]) {
      expect(isPlainRead(sql), isFalse, reason: sql);
    }
    // The known limit: the text does not show that these may call a function.
    for (final sql in [
      'SELECT t.my_function FROM t',
      'SELECT * FROM my_view',
      'SELECT lower(1)',
    ]) {
      expect(isPlainRead(sql), isTrue, reason: sql);
    }
  });

  test('What the query builder makes of a read is plain, or it locks', () {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {'main': ConnectionConfig(driver: 'pgsql', database: 'a')},
      ),
    );
    QueryBuilder a() => db.table('a');
    QueryBuilder b() => db.table('b').where('id', 1);
    final reads = {
      'where': a().where('id', 1).orWhere('n', '>', 2).limit(1).offset(2),
      'in': a().whereIn('id', [1, 2]).whereNotIn('id', [3]),
      'none': a().whereIn('id', <int>[]),
      'null': a().whereNull('a').orWhereNotNull('b'),
      'between': a().whereBetween('n', 1, 2).whereNotBetween('n', 3, 4),
      'column': a().whereColumn('a', '<', 'b'),
      'like': a().whereLike('a', 'x%').whereNotLike('b', 'y'),
      'like, as it is written': a().whereLike('a', 'x%', caseSensitive: true),
      'date': a().whereDate('at', '2026-12-23').whereYear('at', 2026),
      'month': a().whereMonth('at', 12).whereDay('at', 23),
      'now': a().wherePast('at').orWhereToday('at'),
      'any': a().whereAny(['a', 'b'], 'like', 'x').whereNone(['c'], '=', 1),
      'not': a().whereNot((q) => q.where('a', 1).orWhere('b', 2)),
      'exists': a().whereExists(b()).whereNotExists(b()),
      'JSON': a().where('meta->a->b', 'x').whereJsonContains('meta->c', 1),
      'JSON, from the end': a().where('meta->-1', 'x').where('meta->a->-2', 1),
      'JSON length': a().whereJsonLength('meta->c', '>', 1),
      'join': a()
          .join('b', 'a.id', '=', 'b.a_id')
          .leftJoin('c', 'a.id', '=', 'c.a_id')
          .rightJoin('d', 'a.id', '=', 'd.a_id')
          .crossJoin('e'),
      'joinSub': a().joinSub(b(), 'x', 'x.id', '=', 'a.id'),
      'fromSub': a().fromSub(b(), 'x'),
      'selectSub': a().selectSub(b().select(['n']), 'x'),
      'group': a().select(['n']).groupBy(['n']).having('n', '>', 1),
      'distinct': a().distinct().orderBy('a').orderByDesc('b'),
      'random': a().inRandomOrder(),
      'union': a().union(b()).unionAll(b()).orderBy('id').limit(3),
      'alias': db.table('a as x').select(['x.id as y']),
      'vector': a().selectVectorDistance('v', [1, 2]).whereVectorSimilarTo(
        'v',
        [1, 2],
      ),
    };
    for (final sign in SqlTokens.operators.difference(const {
      ...{'LIKE', 'NOT LIKE', 'ILIKE', 'IN', 'IS', 'IS NOT', 'REGEXP'},
    })) {
      reads[sign] = a().where('b', sign, 1);
    }
    for (final MapEntry(:key, value: query) in reads.entries) {
      final sql = query.toSql();
      expect(isPlainRead(sql), isTrue, reason: '$key: $sql');
    }
    for (final query in [a().lockForUpdate(), a().sharedLock()]) {
      expect(isPlainRead(query.toSql()), isFalse, reason: query.toSql());
    }
  });

  test('A statement shares after a short run, and rests after a long one', () {
    const ms = 1000;
    final history = PgReadHistory();
    expect(history.isShort, isFalse);
    history.ran(1 * ms, 100, 0, 1 * ms);
    expect(history.isShort, isTrue);
    // One doubtful run, and those that were held up with it.
    history.ran(20 * ms, 100, 10 * ms, 30 * ms);
    history.ran(20 * ms, 100, 12 * ms, 32 * ms);
    expect(history.isShort, isTrue);
    // The next one is one too many.
    history.ran(20 * ms, 100, 40 * ms, 60 * ms);
    expect(history.isShort, isFalse);
    history.ran(1 * ms, 100, 900 * ms, 901 * ms);
    expect(history.isShort, isFalse, reason: 'it still rests');
    history.ran(1 * ms, 100, 1100 * ms, 1101 * ms);
    expect(history.isShort, isTrue);
    // A doubtful one now and then is forgotten.
    for (var i = 0; i < 100; i++) {
      final at = (2000 + 100 * i) * ms;
      history.ran((i % 20 == 0 ? 20 : 1) * ms, 100, at, at + 20 * ms);
    }
    expect(history.isShort, isTrue);
    history.ran(200 * ms, 100, 20000 * ms, 20200 * ms);
    expect(history.isShort, isFalse, reason: 'a long one');
    history
      ..ran(1 * ms, 100, 30000 * ms, 30001 * ms)
      ..ran(1 * ms, 65 * 1024, 30002 * ms, 30003 * ms);
    expect(history.isShort, isFalse, reason: 'a big one');
  });

  test('Few reads are cancelled for others, whatever happens', () {
    final budget = PgCancelBudget();
    var cancels = 0;
    void cancelAll() {
      while (!budget.isSpent) {
        budget.spend();
        cancels++;
      }
    }

    cancelAll();
    expect(cancels, PgCancelBudget.most);
    for (var i = 0; i < 1000; i++) {
      budget.ended();
      cancelAll();
    }
    expect(
      cancels,
      PgCancelBudget.most + 1000 ~/ PgCancelBudget.share,
      reason: 'one for so many reads',
    );
    for (var i = 0; i < 100000; i++) {
      budget.ended();
    }
    cancels = 0;
    cancelAll();
    expect(cancels, PgCancelBudget.most, reason: 'no more are saved up');
  });

  test('The way to the server does not make a read long', () {
    final trip = PgRoundTrip();
    expect(trip.without(20000), 0);
    expect(trip.without(21000), inInclusiveRange(900, 1000));
    expect(trip.without(500), 0);
    expect(trip.without(1500), inInclusiveRange(900, 1000));
  });

  /// Ends [driver] and then [server]: also before the test does, which ends
  /// them once more, when one of its runs said nothing.
  Future<void> end(_Server server, PostgresDriver driver) async {
    server.open();
    await driver.close();
    await server.stop();
  }

  /// A driver on [server] whose read has run once, so that it may share. With
  /// [rounds] it has run as often on all connections, and never slowly: after
  /// two slow runs it does not share for a while.
  Future<PostgresDriver> open(
    _Server server, {
    int pool = 1,
    int shared = 8,
    Duration queryTimeout = const Duration(seconds: 5),
    Duration connectTimeout = const Duration(seconds: 5),
    bool tls = false,
    int rounds = 0,
  }) async {
    for (var attempt = 1; ; attempt++) {
      await server.start(tls: tls);
      final driver = PostgresDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        maxConnections: pool,
        sharedReads: shared,
        queryTimeout: queryTimeout,
        connectTimeout: connectTimeout,
        client: PostgresClient.daravel,
        sslMode: tls ? PostgresSslMode.require : PostgresSslMode.disable,
      )..poolWaits = (_) {};
      await driver.connect();
      if (rounds > 0) {
        // Each needs one alone: all are open before a read is timed.
        await Future.wait([
          for (var i = 0; i < pool; i++)
            driver.select('$read FOR UPDATE', [1000]),
        ]);
      }
      final watch = Stopwatch()..start();
      await driver.select(read, [1]);
      var isShort = watch.elapsedMicroseconds < PgReadHistory.doubtfulTime;
      for (var round = 0; isShort && round < rounds; round++) {
        watch.reset();
        await Future.wait([
          for (var i = 0; i < pool; i++) driver.select(read, [i]),
        ]);
        isShort = watch.elapsedMicroseconds < PgReadHistory.doubtfulTime;
      }
      server.asked.clear();
      if (isShort || attempt == 50) {
        addTearDown(() => end(server, driver));
        return driver;
      }
      // The machine is busy: after such a run the read does not share.
      await driver.close();
      await server.stop();
    }
  }

  // A test that goes on until the machine lets a run through.
  const busy = Timeout(Duration(minutes: 2));
  const longest = Duration(seconds: 2);

  /// The values of [reads], or what each failed with.
  Future<List<Object?>> all(Iterable<Future<Object?>> reads) => Future.wait([
    for (final read in reads)
      read.then<Object?>((value) => value, onError: (Object e) => e),
  ]);

  Future<Object?> ask(PostgresDriver driver, int n) async =>
      (await driver.select(read, [n])).single['n'];

  Future<Object?> askColumns(PostgresDriver driver, int n) async =>
      (await driver.selectColumns(read, [n])).single['n'];

  Future<void> until(bool Function() isSo) async {
    final watch = Stopwatch()..start();
    while (!isSo()) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('It did not come to that.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  test('Reads that come while another runs go out together, once it is '
      'answered, and each gets its own', () async {
    final server = _Server();
    final driver = await open(server);
    server.hold();
    final first = ask(driver, 100);
    await until(() => server.asked.length == 1);
    final others = [for (var i = 0; i < 7; i++) ask(driver, 200 + i)];
    final ninth = ask(driver, 300);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.asked, [100], reason: 'one on its way, seven wait');
    expect(driver.poolUsage()!.inUse, 1);
    expect(driver.poolUsage()!.waiting, 1, reason: 'eight share');
    server.open();
    expect(await first, 100);
    expect(await all(others), [for (var i = 0; i < 7; i++) 200 + i]);
    expect(await ninth, 300);
    expect(server.sessions, 1);
    expect(driver.poolUsage()!.inUse, 0);
    expect(driver.poolUsage()!.waiting, 0);
  });

  test('Off, a second read waits for the first', () async {
    final server = _Server();
    final driver = await open(server, shared: 0);
    server.hold();
    final reads = [ask(driver, 1), ask(driver, 2), ask(driver, 3)];
    await until(() => server.asked.length == 1);
    expect(driver.poolUsage()!.waiting, 2);
    server.open();
    expect(await all(reads), [1, 2, 3]);
  });

  test('A free connection is taken before one is shared', () async {
    final server = _Server();
    final driver = await open(server, pool: 3);
    server.hold();
    final reads = [for (var i = 0; i < 3; i++) ask(driver, i)];
    await until(() => server.asked.length == 3);
    expect(server.sessions, 3);
    server.open();
    expect(await all(reads), [0, 1, 2]);
  });

  test('A value that cannot be sent fails its own read only', () async {
    final server = _Server();
    final driver = await open(server);
    server.hold();
    final first = ask(driver, 1);
    await until(() => server.asked.length == 1);
    final reads = [
      ask(driver, 2),
      driver.select(read, [_Unsendable()]).then((rows) => rows.length),
      ask(driver, 3),
    ];
    final got = all(reads);
    server.open();
    expect(await first, 1);
    expect(await got, [2, isA<Object>(), 3]);
    expect((await got)[1], isNot(isA<int>()));
  });

  group('An answer out of place ends the connection, and nobody gets that '
      'of another:', () {
    List<int> without(List<int> answer, String type) => [
      for (final message in _split(answer))
        if (message.first != type.codeUnitAt(0)) ...message,
    ];
    final error = Reply.error('22012', 'division by zero');
    final cases = <String, List<int> Function(List<int> right)>{
      'two ReadyForQuery': (right) => [...right, ...Reply.ready()],
      'one answer twice': (right) => [...right, ...right],
      'no answer at all': (_) => const [],
      'no ReadyForQuery': (right) => without(right, 'Z'),
      'no BindComplete': (right) => without(right, '2'),
      'no columns': (right) => without(right, 'T'),
      'no end': (right) => without(right, 'C'),
      'nothing closed': (right) => without(right, '3'),
      'only ReadyForQuery': (_) => Reply.ready(),
      'an error and then rows': (right) => [...error, ...right],
      'an error twice': (_) => [...error, ...error, ...Reply.ready()],
      'the answer of one error twice': (right) {
        // What it closes first, then the error.
        final failed = [
          for (final message in _split(right).takeWhile((m) => m.first == 0x33))
            ...message,
          ...error,
          ...Reply.ready(),
        ];
        return [...failed, ...failed];
      },
      'one confirmation more': (right) => [...Reply.message('3'), ...right],
    };
    for (final MapEntry(key: name, value: answer) in cases.entries) {
      for (final at in [0, 2]) {
        test('$name, of read ${at + 1} of 6', () async {
          final server = _Server();
          final driver = await open(server);
          server.hold();
          final first = ask(driver, 99);
          await until(() => server.asked.length == 1);
          final reads = all([for (var i = 0; i < 6; i++) ask(driver, i)]);
          server.answers[at] = answer;
          server.open();
          expect(await first, 99);
          final got = await reads;
          for (final (i, value) in got.indexed) {
            expect(value, anyOf(i, isA<Exception>()), reason: 'read $i: $got');
            if (i != at) {
              // The error of another is as wrong as its rows.
              expect('$value', isNot(contains('22012')), reason: 'read $i');
            }
          }
          expect(got.sublist(at + 1), everyElement(isA<Exception>()));
          server.answers.clear();
          expect(await ask(driver, 7), 7, reason: 'on a new connection');
          expect(server.sessions, 2);
        });
      }
    }
  });

  // The first takes a short way of its own through the driver.
  for (final (how, waits) in [('at once', false), ('after a wait', true)]) {
    test('A connection lost before a kept statement could be sent again is an '
        'outage to one that got it $how', () async {
      final server = _Server();
      final driver = await open(server, shared: 0);
      for (var i = 0; i < 4; i++) {
        expect(await ask(driver, i), i);
      }
      server.ends[7] = ((_) => Reply.error('26000', 'it does not exist'), 1);
      Future<Object?>? before;
      if (waits) {
        server.hold();
        before = ask(driver, 6);
        await until(() => server.asked.contains(6));
      }
      final told = all([ask(driver, 7)]);
      server.open();
      await before;
      expect(await told, [
        isA<DatabaseUnreachableException>().having(
          (e) => '${e.previous}',
          'previous',
          contains(pgNotSentAgain),
        ),
      ]);
      expect(await ask(driver, 8), 8);
    });
  }

  test('An answer that cannot be read shows nothing of the one before it, and '
      'words of a pooler in its rows are none', () async {
    final server = _Server();
    final driver = await open(server);
    server.hold();
    final first = ask(driver, 99);
    await until(() => server.asked.length == 1);
    final reads = all([for (var i = 0; i < 3; i++) ask(driver, i)]);
    // A `bytea` that somebody else has saved.
    final value = [...Reply.pooler('server conn crashed? of another').skip(5)];
    server.answers[0] = (right) => [
      for (final message in _split(right))
        ...switch (String.fromCharCode(message.first)) {
          'T' => Reply.columns({'n': 17}),
          'D' => Reply.row([value]),
          _ => message,
        },
      ...Reply.message('?', utf8.encode('of another')),
    ];
    server.open();
    expect(await first, 99);
    final got = await reads;
    expect(got[0], value);
    for (final error in got.skip(1)) {
      expect(error, isA<Exception>());
      expect('$error', isNot(contains('of another')));
      expect('$error', contains('not the PostgreSQL protocol'));
    }
  });

  test('A lost answer is seen at once, whatever the statements around it '
      'close: named, new and nameless ones', () async {
    // Statements of their own, which the server answers all alike.
    String shape(int i) => '$read WHERE $i = $i';
    for (var lost = 0; lost < 6; lost++) {
      var alone = 0;
      for (var shift = 0; shift < 6; shift++) {
        final server = _Server();
        final driver = await open(server);
        // Shapes 0 and 1 have a name by now, 2 and 3 get one with their next
        // run, 4 and 5 do not.
        for (final (i, runs) in [5, 5, 2, 2, 1, 1].indexed) {
          for (var run = 0; run < runs; run++) {
            await driver.select(shape(i), [900]);
          }
        }
        for (var i = 0; i < shift % 3; i++) {
          await ask(driver, 901);
        }
        server
          ..asked.clear()
          ..hold();
        final first = ask(driver, 99);
        await until(() => server.asked.length == 1);
        final order = [for (var i = 0; i < 6; i++) i]
          ..shuffle(Random(lost * 6 + shift));
        final reads = all([
          for (final i in order)
            driver.select(shape(i), [i]).then((rows) => rows.single['n']),
        ]);
        server
          ..answers[order[lost]] = ((_) => const [])
          ..open();
        expect(await first, 99);
        var isTold = false;
        reads.whenComplete(() => isTold = true).ignore();
        await until(() => isTold || server.asked.contains(order[lost]));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (!isTold && server.asked.last == order[lost]) {
          // Nothing comes after it that could tell: it is the last, or a machine
          // that is late has made the statements long, and each runs alone.
          server.drop();
          if (lost < 5) {
            expect(++alone, lessThan(30), reason: 'lost $lost, shift $shift');
            shift--; // What comes after it has to tell, so once more.
          }
        }
        final got = await reads.timeout(const Duration(seconds: 9));
        for (final (at, value) in got.indexed) {
          expect(
            value,
            at < lost
                ? order[at]
                : anyOf(
                    // Seen by what came after it, or by the end of the
                    // connection, and not by a time that was over.
                    predicate(
                      (got) => '$got'.contains(
                        RegExp('not the PostgreSQL protocol|has been closed'),
                      ),
                      'an answer in the place of another, or none any more',
                    ),
                    isA<DatabaseUnreachableException>(),
                    // On a machine that is late a statement counts as long and
                    // runs alone: not sent yet, it goes to a new connection.
                    predicate(
                      (got) =>
                          at > lost && got == order[at] && server.sessions > 1,
                      'its own row, from a new connection',
                    ),
                  ),
            reason: 'lost $lost of $order, shift $shift: $got',
          );
        }
      }
    }
  });

  test(
    'An error at the Sync, after its rows, is that of its own read',
    () async {
      final server = _Server();
      final driver = await open(server);
      server.hold();
      final first = ask(driver, 99);
      await until(() => server.asked.length == 1);
      final reads = all([for (var i = 0; i < 5; i++) ask(driver, i)]);
      server
        ..answers[2] = ((right) => [
          ...right.sublist(0, right.length - Reply.ready().length),
          ...Reply.error('40001', 'could not serialize access'),
          ...Reply.ready(),
        ])
        ..open();
      expect(await first, 99);
      final got = await reads;
      expect(
        got[2],
        isA<pg.ServerException>().having((e) => e.code, 'code', '40001'),
      );
      expect([...got]..removeAt(2), [0, 1, 3, 4]);
      expect(server.sessions, 1);
    },
  );

  /// The last words of a PostgreSQL process, or of something else.
  List<int> lastWords({
    String code = '57P01',
    String? routine = 'ProcessInterrupts',
  }) => Reply.message('E', [
    for (final field in [
      'SFATAL',
      'VFATAL',
      'C$code',
      'Mterminating connection due to administrator command',
      if (routine != null) 'R$routine',
    ]) ...[...latin1.encode(field), 0],
    0,
  ]);

  group('A read that takes long, with others behind it,', () {
    /// Two lines: a slow read with one more sent behind it, and one that gets
    /// on.
    Future<(_Server, PostgresDriver, List<Future<Object?>>)> run({
      int pool = 2,
      int slow = 1,
      Duration queryTimeout = const Duration(seconds: 5),
      Duration connectTimeout = const Duration(seconds: 5),
      Map<int, CancellationToken> works = const {},
    }) async {
      final server = _Server();
      final driver = await open(
        server,
        pool: pool,
        queryTimeout: queryTimeout,
        connectTimeout: connectTimeout,
      );
      server.hold();
      final heads = [for (var i = 0; i < pool; i++) ask(driver, i)];
      await until(() => server.asked.length == pool);
      final batch = [
        for (var i = 0; i < 3 * pool; i++)
          works[10 + i]?.run(() => ask(driver, 10 + i)) ?? ask(driver, 10 + i),
      ];
      server.release();
      await all(heads);
      await until(() => server.asked.length == 4 * pool);
      // They went to the lines in turn.
      server.holdOnly({for (var i = 0; i < slow; i++) 10 + i * pool});
      return (server, driver, batch);
    }

    test(
      'is cancelled when there is room elsewhere, and runs once more, alone: '
      'they do not wait for it',
      () async {
        final (server, driver, batch) = await run();
        expect(await all(batch.skip(1)).timeout(const Duration(seconds: 3)), [
          for (var i = 1; i < 6; i++) 10 + i,
        ]);
        await until(() => server.asked.where((n) => n == 10).length == 2);
        expect(server.cancels, 1);
        server.open();
        expect(await batch.first, 10);
        expect(driver.poolUsage()!.readsSentAgain, 1);
        expect(server.asked, hasLength(9), reason: 'only that one ran twice');
        expect(await ask(driver, 7), 7);
      },
    );

    test(
      'and one behind it that the cancel hits run once more, both',
      () async {
        final (server, driver, batch) = await run(slow: 2);
        server.cancelsAll = true;
        expect(
          await all([batch[1], batch[3], batch[4], batch[5]])
              .timeout(const Duration(seconds: 3)),
          [11, 13, 14, 15],
        );
        // One after the other, on the connection they had.
        await until(() => server.asked.length == 9);
        server.open();
        expect(await all([batch[0], batch[2]]), [10, 12]);
        expect(server.cancels, 1);
        expect(server.asked, hasLength(10));
        expect(server.sessions, 2);
        expect(driver.poolUsage()!.readsSentAgain, 2);
      },
    );

    test(
      'and one behind it that takes long too: neither keeps the rest',
      () async {
        final (server, driver, batch) = await run(pool: 3, slow: 2);
        server.cancelTakes = const Duration(milliseconds: 20);
        final watch = Stopwatch()..start();
        expect(
          await all([
            for (final i in [1, 2, 4, 5, 6, 7, 8]) batch[i],
          ]).timeout(const Duration(seconds: 3)),
          [11, 12, 14, 15, 16, 17, 18],
        );
        expect(watch.elapsedMilliseconds, lessThan(1000));
        await until(() => server.asked.length == 13);
        server.open();
        expect(await all([batch[0], batch[3]]), [10, 13]);
        expect(server.cancels, 2);
        expect(server.asked, hasLength(14));
        expect(driver.poolUsage()!.readsSentAgain, 2);
      },
    );

    test('is left alone when no other connection gets on: the server is slow, '
        'not the read', () async {
      final (server, _, batch) = await run(pool: 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.cancels, 0);
      server.open();
      expect(await all(batch), [10, 11, 12]);
      expect(server.asked, hasLength(4));
    });

    test('is cancelled as well when the other connections are never free, but '
        'go from one to the next', () async {
      final server = _Server();
      final driver = await open(server, pool: 2);
      server.hold();
      final heads = [ask(driver, 0), ask(driver, 1)];
      await until(() => server.asked.length == 2);
      // More than there are connections, and each needs one alone.
      var goesOn = true;
      Future<void> busy() async {
        while (goesOn) {
          await driver.select('$read FOR UPDATE', [1000]);
        }
      }

      final batch = [for (var i = 0; i < 4; i++) ask(driver, 10 + i)];
      final others = [for (var i = 0; i < 4; i++) busy()];
      server.holdOnly({10});
      await all(heads);
      expect(await all(batch.skip(1)).timeout(const Duration(seconds: 3)), [
        for (var i = 1; i < 4; i++) 10 + i,
      ]);
      server.open();
      expect(await batch.first, 10);
      goesOn = false;
      await Future.wait(others);
    });

    test('and is to be run again when the cancel could go out: that would hit '
        'the next', () async {
      late _Server server;
      late List<Future<Object?>> batch;
      while (true) {
        server = _Server();
        final driver = await open(server, pool: 2, tls: true, rounds: 4);
        // Both connections keep the statement: two reads at once may have
        // shared one of them each time, so here neither ends before both run.
        for (var i = 0; i < 10 && server.keeping(read) < 2; i++) {
          server.hold();
          final pair = [ask(driver, 0), ask(driver, 1)];
          await until(() => server.asked.length == 2);
          server.open();
          await all(pair);
          server.asked.clear();
        }
        expect(server.keeping(read), 2);
        server.hold();
        final heads = [ask(driver, 0), ask(driver, 1)];
        await until(() => server.asked.length == 2);
        batch = [for (var i = 0; i < 6; i++) ask(driver, 10 + i)];
        server.release();
        await all(heads);
        // They share, unless the machine held up a read before them: then it
        // is taken for a long one, and this run says nothing.
        final watch = Stopwatch()..start();
        while (server.asked.length < 8 && watch.elapsed < longest) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        if (server.asked.length == 8) {
          break;
        }
        server.open();
        await all(batch);
        await end(server, driver);
      }
      final ready = server.holdLogins();
      // They went to the lines in turn.
      const slow = 10, between = 12, next = 14;
      server.holdOnly({slow, between, next});
      await until(() => ready.waiting == 1);
      // Its table has changed: it is prepared again, behind the next.
      server
        ..answers[slow] = ((right) {
          server.answers.remove(slow);
          return [
            // What it closes comes before anything can fail.
            ...right.takeWhile((byte) => byte != 0x32),
            ...Reply.error('0A000', 'cached plan must not change result type'),
            ...Reply.ready(),
          ];
        })
        ..holdOnly({next});
      // Answered after it on the same line: its error has come.
      expect(await batch[between - slow], between);
      ready.goOn();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(server.cancels, 0);
      server.open();
      expect(await all(batch), [10, 11, 12, 13, 14, 15]);
    }, timeout: busy);

    test('and is only far away is left alone', () async {
      const trip = Duration(milliseconds: 80);
      final server = _Server();
      await open(server);
      var sent = 0;
      final driver = PostgresDriver(
        host: '127.0.0.1',
        port: await farAway(server.port, trip, onSent: () => sent++),
        database: 'd',
        username: 'u',
        maxConnections: 2,
        sharedReads: 8,
        client: PostgresClient.daravel,
      );
      addTearDown(driver.close);
      await driver.connect();
      for (var i = 0; i < 2; i++) {
        await all([ask(driver, 1), ask(driver, 2)]);
      }
      // A read that was held up runs alone for a while, also when it was this
      // machine that halted: then a later round shows it, if any does. Alone
      // each would be sent after the answer before it: 40.
      do {
        server.asked.clear();
        sent = 0;
        expect(await all([for (var i = 0; i < 40; i++) ask(driver, i)]), [
          for (var i = 0; i < 40; i++) i,
        ]);
        expect(server.asked, hasLength(40));
        expect(server.cancels, 0);
      } while (sent >= 20);
    }, timeout: busy);

    test('is left alone when the server has no other connection to give: there '
        'is no room, though the pool may be larger', () async {
      final server = _Server();
      final driver = await open(server, pool: 2);
      server
        ..room = 1
        ..hold();
      final first = ask(driver, 0);
      await until(() => server.asked.length == 1);
      final slow = ask(driver, 1);
      await until(() => server.refused == 1);
      final others = [for (var i = 10; i < 13; i++) ask(driver, i)];
      server.release();
      expect(await first, 0);
      await until(() => server.asked.length == 5);
      server.holdOnly({1});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.cancels, 0);
      server.open();
      expect(await all([slow, ...others]), [1, 10, 11, 12]);
      expect(server.asked, hasLength(5));
    });

    test('is not cancelled for those that were not sent: they go elsewhere, '
        'once', () async {
      final server = _Server();
      final driver = await open(server, pool: 2);
      server.hold();
      final heads = [ask(driver, 1), ask(driver, 2)];
      await until(() => server.asked.length == 2);
      final others = [for (var i = 0; i < 6; i++) ask(driver, 10 + i)];
      server.holdOnly({1});
      expect(await all(others).timeout(const Duration(seconds: 3)), [
        for (var i = 0; i < 6; i++) 10 + i,
      ]);
      expect(server.cancels, 0);
      server.open();
      expect(await all(heads), [1, 2]);
      expect(server.asked, hasLength(8));
      expect(server.sessions, 2, reason: 'both connections are whole');
    });

    for (final (where, lost) in [
      ('a connection that has become free', false),
      ('the place of a connection that was lost', true),
    ]) {
      test('is not cancelled for those that were not sent: they go to $where, '
          'though nothing ended sooner there', () async {
        final server = _Server();
        final driver = await open(server, pool: 2);
        server.hold();
        final slow = ask(driver, 1);
        await until(() => server.asked.length == 1);
        // It needs a connection alone, and takes as long as the slow one.
        final other = all([
          driver.select('$read FOR UPDATE', [2]),
        ]);
        await until(() => server.asked.length == 2);
        final others = [for (var i = 0; i < 3; i++) ask(driver, 10 + i)];
        await Future<void>.delayed(const Duration(seconds: 2));
        if (lost) {
          server
            ..holdOnly({1, 2})
            ..drop(of: 2);
        } else {
          server.holdOnly({1});
        }
        expect(await other, [lost ? isA<Exception>() : isA<List<Object?>>()]);
        // From twice that time on it would be the slow one that is slow.
        expect(await all(others).timeout(const Duration(milliseconds: 1500)), [
          for (var i = 0; i < 3; i++) 10 + i,
        ]);
        expect(server.cancels, 0);
        server.open();
        expect(await slow, 1);
        expect(server.asked, [1, 2, 10, 11, 12]);
        expect(server.sessions, lost ? 3 : 2);
      });
    }

    test('keeps those behind it while the pool closes: no other connection '
        'would take them', () async {
      final server = _Server();
      final driver = await open(server, pool: 2, shared: 600);
      server.hold();
      final heads = [ask(driver, 1), ask(driver, 2)];
      await until(() => server.asked.length == 2);
      final others = [for (var i = 0; i < 1198; i++) ask(driver, 10 + i)];
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // From now on the other connection gets on, a read at each turn of the
      // event loop, and ends each sooner.
      final closed = driver.close();
      server
        ..takes = ((_) => Duration.zero)
        ..holdOnly({1});
      await until(() => server.asked.length == 601);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      server.open();
      expect(await all([...heads, ...others]), [
        1,
        2,
        for (var i = 0; i < 1198; i++) 10 + i,
      ]);
      expect(server.cancels, 0);
      await closed;
    });

    test('is left alone when the connection that was quick before does not '
        'get on either, and reads share as before', () async {
      // Where this process halts, one of them may seem to get on.
      for (var attempt = 1; ; attempt++) {
        final server = _Server();
        final driver = await open(server, pool: 2);
        final heldUp = _HeldUp();
        server.hold();
        final heads = [ask(driver, 0), ask(driver, 1)];
        await until(() => server.asked.length == 2);
        final batch = [for (var i = 0; i < 4; i++) ask(driver, 10 + i)];
        server.release();
        await all(heads);
        await until(() => server.asked.length == 6);
        // The first of each line.
        server.holdOnly({10, 11});
        await Future<void>.delayed(const Duration(milliseconds: 200));
        batch.add(ask(driver, 14));
        await pumpEventQueue();
        final waiting = driver.poolUsage()!.waiting;
        final longest = heldUp.stop();
        server.open();
        final got = await all(batch);
        if (longest > const Duration(milliseconds: 30) && attempt < 20) {
          continue;
        }
        expect(got, [10, 11, 12, 13, 14]);
        expect(server.cancels, 0, reason: 'held up for $longest at most');
        expect(waiting, 0, reason: 'the last one joined a line');
        expect(server.asked, hasLength(7), reason: 'none ran twice');
        return;
      }
    });

    test(
      'and whose cancel is not heeded keeps its answer, and theirs',
      () async {
        final (server, driver, batch) = await run();
        server.heedsCancel = false;
        await until(() => server.cancels == 1);
        server.open();
        expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
        expect(server.asked, hasLength(8), reason: 'none ran twice');
        expect(driver.poolUsage()!.readsSentAgain, 0);
        // The cancel may still hit somebody: nobody else gets that connection.
        expect(await all([ask(driver, 7), ask(driver, 8)]), [7, 8]);
        expect(server.sessions, 3);
      },
    );

    group('and is cancelled for them, still has a connection for its second '
        'run:', () {
      test('when others have all the rest for longer than a connection is '
          'waited for', () async {
        final (server, driver, batch) = await run(
          connectTimeout: const Duration(milliseconds: 300),
        );
        final end = Completer<void>();
        final others = [
          for (var i = 0; i < 4; i++) driver.transaction((_) => end.future),
        ];
        final waited = all(others);
        await until(() => server.cancels == 1);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        server.open();
        expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
        end.complete();
        await waited;
        expect(driver.poolUsage()!.readsSentAgain, 1);
        expect(await ask(driver, 7), 7);
        expect(driver.poolUsage()!.inUse, 0);
      });

      test('when the pool closes meanwhile, which waits for it', () async {
        final (server, driver, batch) = await run();
        server.cancelTakes = const Duration(milliseconds: 50);
        await until(() => server.cancels == 1);
        var isClosed = false;
        final closed = driver.close().whenComplete(() => isClosed = true);
        await until(() => server.asked.length == 9);
        expect(isClosed, isFalse);
        server.open();
        expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
        await closed;
      });

      test('when the server has none left to give', () async {
        final (server, driver, batch) = await run();
        server.room = 0;
        await all(batch.skip(1));
        await until(() => server.asked.length == 9);
        server.open();
        expect(await batch.first, 10);
        expect(server.refused, 0);
        expect(await ask(driver, 7), 7);
      });

      test('and another when that one ends before it', () async {
        final (server, driver, batch) = await run();
        // With one more behind it, which holds it back.
        server.holdOnly({10, 14});
        await until(() => server.cancels == 1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        server.drop(of: 14);
        server.open();
        final got = await all(batch);
        expect(got.removeAt(4), isA<Exception>(), reason: 'it was begun');
        expect(got, [10, 11, 12, 13, 15]);
        expect(await ask(driver, 7), 7);
      });
    });

    test('and is cancelled for them has the one time it had', () async {
      final (server, driver, batch) = await run(
        queryTimeout: const Duration(milliseconds: 400),
      );
      final watch = Stopwatch()..start();
      for (final other in batch.skip(1)) {
        other.ignore(); // Its time can end too, on a slow machine.
      }
      expect(await all([batch.first]), [isA<TimeoutException>()]);
      expect(watch.elapsedMilliseconds, inInclusiveRange(300, 600));
      expect(server.cancels, 2, reason: 'for the others, and at its end');
      server.open();
      expect(await ask(driver, 7), 7);
    });

    test('and is stopped by the server itself when it runs again: that is its '
        'answer', () async {
      final (server, _, batch) = await run();
      await until(() => server.asked.length == 9);
      server
        ..answers[10] = ((right) => [
          for (final message in _split(right).takeWhile((m) => m[0] != 0x44))
            ...message,
          ...Reply.error('57014', 'canceling statement due to its timeout'),
          ...Reply.ready(),
        ])
        ..open();
      expect(await all([batch.first]), [
        isA<pg.ServerException>().having((e) => e.code, 'code', '57014'),
      ]);
      expect(server.asked, hasLength(9), reason: 'no third time');
    });

    test(
      'and is past its time again, on a server that does not cancel it: it '
      'keeps its place until its connection is closed, and no longer',
      () async {
        final (server, driver, batch) = await run(
          queryTimeout: const Duration(milliseconds: 400),
          connectTimeout: const Duration(milliseconds: 400),
        );
        await until(() => server.asked.length == 9);
        server.heedsCancel = false;
        final first = all([batch.first]);
        expect(await all(batch.skip(1)), [11, 12, 13, 14, 15]);
        await until(() => server.cancels == 2);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(driver.poolUsage()!.inUse, 1);
        expect(await first, [isA<TimeoutException>()]);
        await until(() => driver.poolUsage()!.inUse == 0);
        server.open(answerHeld: false);
        // Each has a connection of its own, so both places are there.
        final end = Completer<void>();
        final alone = [
          for (var i = 0; i < 2; i++) driver.transaction((_) => end.future),
        ];
        await until(() => driver.poolUsage()!.inUse == 2);
        end.complete();
        await Future.wait(alone);
        expect(driver.poolUsage()!.inUse, 0);
        expect(server.sessions, 3);
      },
    );

    test('and runs again behind another whose own cancel then fails is not '
        'told of that', () async {
      CancellationToken work(int time) =>
          CancellationToken()..expireIn(Duration(milliseconds: time), 'work');
      final (server, _, batch) = await run(
        slow: 2,
        connectTimeout: const Duration(milliseconds: 300),
        works: {10: work(600), 12: work(4000)},
      );
      server.hitsBoth();
      await until(() => server.asked.length == 9);
      expect(server.asked.last, 10);
      final passedOn = server.passesOn = Completer<void>();
      server.heedsCancel = false;
      // The first has no time left, and its answer comes all the same.
      await until(() => server.cancels == 2);
      server.holdOnly({12});
      expect(await batch[0], 10);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      server.open();
      expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
      passedOn.complete();
    });

    test('and waits behind another to run again has no more time than its '
        'work', () async {
      final watch = Stopwatch()..start();
      final (server, driver, batch) = await run(
        slow: 2,
        works: {
          12: CancellationToken()
            ..expireIn(const Duration(milliseconds: 500), 'work'),
        },
      );
      server.hitsBoth();
      expect(await all([batch[2]]), [isA<TimeoutException>()]);
      expect(watch.elapsedMilliseconds, inInclusiveRange(450, 1500));
      expect(server.asked.where((n) => n == 12), hasLength(1));
      server.open();
      expect(await batch[0], 10);
      await until(() => driver.poolUsage()!.inUse == 0);
    });

    test('and runs again long after a cancel that the server never passed on '
        'is not told of that one either', () async {
      final (server, _, batch) = await run(
        slow: 2,
        connectTimeout: const Duration(milliseconds: 100),
      );
      server.hitsBoth();
      final passedOn = server.passesOn = Completer<void>();
      await until(() => server.asked.length == 9);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      server.holdOnly({12});
      await until(() => server.asked.length == 10);
      server.cancelHeld();
      await until(() => server.asked.length == 11);
      server.open();
      expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
      passedOn.complete();
    });

    test('and has no time left for it is told so at its time, and not once the '
        'cancel was passed on', () async {
      final (server, _, batch) = await run(
        queryTimeout: const Duration(milliseconds: 130),
      );
      server
        ..passesOn = Completer<void>()
        ..cancelTakes = const Duration(milliseconds: 45);
      for (final other in batch.skip(1)) {
        other.ignore(); // Its time can end too, on a slow machine.
      }
      expect(await all([batch.first]), [isA<TimeoutException>()]);
      server.passesOn!.complete();
    });

    test('and is stopped by the server itself each time, while the cancel may '
        'still come: that is its answer after the third', () async {
      final (server, _, batch) = await run();
      server.passesOn = Completer<void>();
      await until(() => server.asked.length == 9);
      server
        ..answers[10] = ((right) => [
          for (final message in _split(right).takeWhile((m) => m[0] != 0x44))
            ...message,
          ...Reply.error('57014', 'canceling statement due to its timeout'),
          ...Reply.ready(),
        ])
        ..open();
      expect(await all([batch.first]), [
        isA<pg.ServerException>().having(
          (e) => e.message,
          'message',
          contains('due to its timeout'),
        ),
      ]);
      expect(server.asked.where((n) => n == 10), hasLength(3));
      server.passesOn!.complete();
    });

    test('and is hit by the cancel once more, which came late: nobody is told '
        'of that', () async {
      final (server, _, batch) = await run();
      final passedOn = server.passesOn = Completer<void>();
      await until(() => server.asked.length == 9);
      server.cancelHeld();
      await until(() => server.asked.length == 10);
      passedOn.complete();
      server.open();
      expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
    });

    test('and is hit by a late cancel each time it runs, of three that were '
        'sent on its connection: nobody is told of that', () async {
      final server = _Server();
      final driver = await open(
        server,
        pool: 2,
        connectTimeout: const Duration(milliseconds: 100),
      );
      server
        ..hold()
        ..heedsCancel = false
        ..passesOn = Completer<void>();
      final heads = [ask(driver, 0), ask(driver, 1)];
      await until(() => server.asked.length == 2);
      final batch = [for (var i = 0; i < 8; i++) ask(driver, 10 + i)];
      server.release();
      await all(heads);
      await until(() => server.asked.length == 10);
      // One line. The server answers nothing to a cancel, which then may still
      // come, and each but the last has others behind it.
      for (final (cancels, held) in [
        {10, 12, 14, 16},
        {12, 14, 16},
        {14, 16},
      ].indexed) {
        server.holdOnly(held);
        await until(() => server.cancels == cancels + 1);
      }
      server
        ..cancelHeld()
        ..holdOnly({14});
      for (var runs = 2; runs <= 3; runs++) {
        await until(() => server.asked.where((n) => n == 14).length == runs);
        server.cancelHeld();
      }
      await until(() => server.asked.where((n) => n == 14).length == 4);
      server.open();
      expect(await all(batch), [for (var i = 0; i < 8; i++) 10 + i]);
      server.passesOn!.complete();
    });

    test('and is hit once more on its third run, as its connection ends, runs '
        'on another', () async {
      final (server, driver, batch) = await run();
      final passedOn = server.passesOn = Completer<void>();
      await until(() => server.asked.length == 9);
      server.cancelHeld();
      await until(() => server.asked.length == 10);
      server
        ..endsAfterCancel = const []
        ..cancelHeld();
      await until(() => server.asked.length == 11);
      passedOn.complete();
      server.open();
      expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
      expect(server.asked.where((n) => n == 10), hasLength(4));
      expect(await ask(driver, 7), 7);
    });

    test(
      'and is hit once more as its connection ends runs on another',
      () async {
        final (server, driver, batch) = await run();
        final passedOn = server.passesOn = Completer<void>();
        await until(() => server.asked.length == 9);
        server
          ..endsAfterCancel = const []
          ..cancelHeld();
        await until(() => server.asked.length == 10);
        passedOn.complete();
        server.open();
        expect(await all(batch), [for (var i = 0; i < 6; i++) 10 + i]);
        expect(await ask(driver, 7), 7);
      },
    );

    test('and whose connection ends right after its cancel runs on another: '
        'nobody is told of that cancel', () async {
      final (server, driver, batch) = await run();
      server.endsAfterCancel = lastWords();
      final got = all(batch);
      await until(() => server.asked.length == 11);
      server.open();
      expect(await got, [for (var i = 0; i < 6; i++) 10 + i]);
      expect(await ask(driver, 7), 7);
    });

    test('is left alone when the reads elsewhere end no sooner: then the '
        'server is slow, and a cancel gives it more to do', () async {
      const pool = 6, reads = pool * 4;
      // An answer that this process hears of late looks like a slow read, and
      // makes the one behind it look like a quick one. The slowest takes 405 ms,
      // and up to 16 more by the timer of the server; twice the quickest is
      // 800. So pauses of 126 ms together do it: a run with one of half as
      // much says nothing.
      while (true) {
        final server = _Server();
        final driver = await open(server, pool: pool, rounds: 1);
        // All are open, and what they last ended, which was quick, no longer
        // counts: else one that a busy machine opens late would be one where
        // statements end sooner.
        await Future<void>.delayed(
          const Duration(microseconds: PgReadHistory.restTime + 10000),
        );
        server
          ..takes = ((session) => Duration(milliseconds: 400 + session))
          ..hold();
        final heldUp = _HeldUp();
        final answers = [for (var i = 0; i < reads; i++) ask(driver, i)];
        await until(() => server.asked.length >= pool);
        server.open();
        final got = await all(answers);
        final longest = heldUp.stop();
        expect(got, [for (var i = 0; i < reads; i++) i]);
        if (longest > const Duration(milliseconds: 60)) {
          await end(server, driver);
          continue;
        }
        expect(server.cancels, 0, reason: 'held up for $longest at most');
        expect(server.asked, hasLength(reads), reason: 'none ran twice');
        return;
      }
    }, timeout: busy);
  });

  group('A read past its time', () {
    test('that the server does not cancel, with others behind it: its caller '
        'is told, its answer is dropped, and what was not sent runs '
        'elsewhere', () async {
      final server = _Server()..heedsCancel = false;
      final driver = await open(
        server,
        pool: 2,
        queryTimeout: const Duration(milliseconds: 400),
      );
      // Both connections have a user, so that the rest shares.
      server.hold();
      final heads = [ask(driver, 1), ask(driver, 2)];
      await until(() => server.asked.length == 2);
      final batch = [for (var i = 10; i < 14; i++) ask(driver, i)];
      server.release();
      expect(await all(heads), [1, 2]);
      await until(() => server.asked.length == 6);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Not sent, with its time still to come.
      final late = ask(driver, 20);
      server.holdOnly({server.asked[2]});
      final got = await all(batch);
      expect(got.whereType<TimeoutException>(), isNotEmpty);
      for (final (i, value) in got.indexed) {
        expect(value, anyOf(10 + i, isA<TimeoutException>()));
      }
      expect(await late, 20);
      expect(server.cancels, 1);
      expect(server.asked.where((n) => n == 20), hasLength(1));
      server.open();
      expect(await all([for (var i = 30; i < 40; i++) ask(driver, i)]), [
        for (var i = 30; i < 40; i++) i,
      ]);
      expect(server.sessions, 3, reason: 'that cancel may still come');
    });

    test('sends the others away as often as it takes: one that was never '
        'sent has its whole time', () async {
      final server = _Server();
      final driver = await open(
        server,
        pool: 2,
        queryTimeout: const Duration(milliseconds: 600),
      );
      server.hold();
      final heads = all([ask(driver, 1), ask(driver, 2)]);
      await until(() => server.asked.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final rest = all([for (var i = 10; i < 16; i++) ask(driver, i)]);
      server.holdOnly({1, 2});
      expect(await heads, everyElement(isA<Exception>()));
      expect(await rest, [for (var i = 10; i < 16; i++) i]);
      expect(server.asked.skip(2).toList()..sort(), [
        for (var i = 10; i < 16; i++) i,
      ]);
    });

    // The second as on Windows, where one write ends before the next begins.
    for (final pause in [Duration.zero, const Duration(milliseconds: 2)]) {
      test('leaves the connection in use until its answer has come, with '
          '${pause.inMilliseconds} ms between two answers', () async {
        final server = _Server();
        final driver = await open(
          server,
          queryTimeout: const Duration(milliseconds: 300),
        );
        server.hold();
        final first = ask(driver, 99);
        await until(() => server.asked.length == 1);
        final reads = all([for (var i = 0; i < 3; i++) ask(driver, i)]);
        server.release();
        expect(await first, 99);
        expect(await reads, everyElement(isA<Exception>()));
        expect(server.asked, hasLength(4));
        expect(driver.poolUsage()!.inUse, 1);
        if (pause > Duration.zero) {
          server.takes = (_) => pause;
        }
        server.open();
        await until(() => driver.poolUsage()!.inUse == 0);
        expect(await ask(driver, 7), 7);
        // The last of them is alone once the others are answered, and then it
        // is cancelled: that may still come, so the connection is not used
        // again.
        await until(() => server.sessions == 1 + server.cancels);
      });
    }

    test(
      'is not sent any more when its work was cancelled while it waited',
      () async {
        final server = _Server();
        final driver = await open(server);
        server.hold();
        final first = ask(driver, 99);
        await until(() => server.asked.length == 1);
        final work = CancellationToken();
        final given = work.run(() => ask(driver, 1));
        final other = ask(driver, 2);
        unawaited(
          expectLater(given, throwsA(isA<OperationCancelledException>())),
        );
        work.cancel('nobody waits');
        server.open();
        expect(await first, 99);
        expect(await other, 2);
        await expectLater(given, throwsA(isA<OperationCancelledException>()));
        expect(server.asked, [99, 2]);
      },
    );

    for (final place in [0, 1, 2]) {
      test('whose time is up when its turn comes hears of it alone, and the '
          'others get theirs: number $place', () async {
        final server = _Server();
        final driver = await open(server);
        server.hold();
        final first = ask(driver, 99);
        await until(() => server.asked.length == 1);
        final work = CancellationToken();
        final reads = all([
          for (var i = 0; i < 3; i++)
            i == place ? work.run(() => ask(driver, i)) : ask(driver, i),
        ]);
        // Nobody cancels it: the driver's own look at it is the first to see.
        work.expireIn(Duration.zero, 'its time');
        server.open();
        expect(await first, 99);
        expect(await reads, [
          for (var i = 0; i < 3; i++)
            i == place ? isA<OperationCancelledException>() : i,
        ]);
        expect(server.asked, [
          99,
          for (var i = 0; i < 3; i++)
            if (i != place) i,
        ]);
        expect(await ask(driver, 7), 7);
        expect(driver.poolUsage()!.inUse, 0);
      });
    }

    group('sent away, it has no more than the one time it had:', () {
      late _Server server;
      late PostgresDriver driver;
      Future<void> behind(int pool) async {
        server = _Server();
        driver = await open(
          server,
          pool: pool,
          queryTimeout: const Duration(milliseconds: 600),
        );
        server.hold();
        for (var i = 0; i < pool; i++) {
          ask(driver, i).ignore();
        }
        await until(() => server.asked.length == pool);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }

      Future<void> check(
        Future<Object?> Function(PostgresDriver, int) ask,
      ) async {
        final watch = Stopwatch()..start();
        final got = await all([for (var i = 10; i < 16; i++) ask(driver, i)]);
        expect(got, everyElement(isA<Exception>()));
        expect(watch.elapsedMilliseconds, inInclusiveRange(500, 800));
      }

      for (final (name, ask) in [('', ask), (': selectColumns', askColumns)]) {
        test(
          'on the next connection, whatever the work has left$name',
          () async {
            await behind(2);
            await (CancellationToken()
                  ..expireIn(const Duration(milliseconds: 880), 'work'))
                .run(() => check(ask));
          },
        );
      }

      test('and no less, when its work ends in time meanwhile', () async {
        await behind(2);
        final work = CancellationToken()
          ..expireIn(const Duration(milliseconds: 450), 'work');
        Timer(const Duration(milliseconds: 350), work.disarm);
        await work.run(() => check(ask));
      });

      test('while it waits for a place', () async {
        await behind(1);
        final end = Completer<void>();
        final checked = check(ask);
        // Behind them, it has the connection next.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final transaction = driver.transaction((_) => end.future);
        await checked;
        end.complete();
        await transaction;
        server.open();
        expect(await ask(driver, 77), 77);
      });
    });

    test('is cancelled when it is alone', () async {
      final server = _Server();
      final driver = await open(
        server,
        queryTimeout: const Duration(milliseconds: 100),
      );
      server.hold();
      expect(await all([ask(driver, 1)]), [isA<TimeoutException>()]);
      expect(server.cancels, 1);
      server.open();
      expect(await ask(driver, 2), 2);
    });

    test('whose server never answers ends the connection, with an error for '
        'those behind it', () async {
      final server = _Server();
      final driver = await open(
        server,
        queryTimeout: const Duration(seconds: 1),
        connectTimeout: const Duration(milliseconds: 1500),
      );
      server.hold();
      final first = ask(driver, 1);
      await until(() => server.asked.length == 1);
      final batch = [for (var i = 10; i < 13; i++) ask(driver, i)];
      // At their own limit, and not after the one of the cancel too. It begins
      // with theirs: timers run in the order of their times, also when the
      // machine has halted.
      var isLate = false;
      final limit = Timer(
        const Duration(milliseconds: 2250),
        () => isLate = true,
      );
      server.release();
      expect(await first, 1);
      // Sent, or their time would run out as they wait for the connection.
      await until(() => server.asked.length == 4);
      expect(await all(batch), everyElement(isA<TimeoutException>()));
      expect(isLate, isFalse);
      limit.cancel();
      await Future<void>.delayed(const Duration(seconds: 2));
      server.open(answerHeld: false);
      expect(await ask(driver, 2), 2);
      expect(server.sessions, 2);
      expect(server.cancels, 0);
    });
  });

  test('A lost connection fails what was sent; what was not runs once, on '
      'another', () async {
    final server = _Server();
    final driver = await open(server);
    server.hold();
    final first = ask(driver, 1);
    await until(() => server.asked.length == 1);
    final sent = [for (var i = 10; i < 13; i++) ask(driver, i)];
    server.release();
    await first;
    await until(() => server.asked.length == 4);
    final unsent = [for (var i = 20; i < 23; i++) ask(driver, i)];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    server
      ..open(answerHeld: false)
      ..drop();
    expect(await all(sent), everyElement(isA<Exception>()));
    expect(await all(unsent), [20, 21, 22]);
    expect(server.asked, [1, 10, 11, 12, 20, 21, 22]);
    expect(driver.poolUsage()!.inUse, 0);
  });

  group('A connection that the server ends', () {
    /// Six reads in one line; the server answers two, says [words] to the
    /// third, and is gone.
    Future<(List<Object?>, _Server, PostgresDriver)> run(
      List<int> Function(List<int> right) words, {
      Duration queryTimeout = const Duration(seconds: 5),
      int times = 1,
    }) async {
      final server = _Server();
      final driver = await open(server, queryTimeout: queryTimeout);
      server.hold();
      final first = ask(driver, 99);
      await until(() => server.asked.length == 1);
      final reads = all([for (var i = 0; i < 6; i++) ask(driver, i)]);
      server
        ..ends[2] = (words, times)
        ..open();
      expect(await first, 99);
      final got = await reads;
      expect(driver.poolUsage()!.inUse, 0);
      expect(driver.poolUsage()!.waiting, 0);
      return (got, server, driver);
    }

    test('before it came to a read: that one runs once more', () async {
      final (got, server, driver) = await run((_) => lastWords());
      expect(got, [0, 1, 2, 3, 4, 5]);
      expect(driver.poolUsage()!.readsSentAgain, 4);
      expect(server.asked, [99, 0, 1, 2, 3, 4, 5, 2, 3, 4, 5]);
      expect(server.sessions, 2);
    });

    test('after the end of a read, before it is ready for the next: only that '
        'one fails', () async {
      final (got, server, _) = await run(
        (right) => [
          ...right.sublist(0, right.length - Reply.ready().length),
          ...lastWords(),
        ],
      );
      expect(got[2], endedByServer);
      expect([...got]..removeAt(2), [0, 1, 3, 4, 5]);
      expect(server.asked.where((n) => n == 2), hasLength(1));
    });

    test('right after an error of a read: those behind it run again', () async {
      final (got, server, _) = await run(
        (right) => [
          for (final message in _split(right).takeWhile((m) => m.first == 0x33))
            ...message,
          ...Reply.error('22012', 'division by zero'),
          ...lastWords(),
        ],
      );
      expect(
        got[2],
        isA<pg.ServerException>().having((e) => e.code, 'code', '22012'),
      );
      expect([...got]..removeAt(2), [0, 1, 3, 4, 5]);
      expect(server.asked.where((n) => n == 2), hasLength(1));
    });

    test('and the next one as well: no read is sent a third time', () async {
      final (got, server, driver) = await run((_) => lastWords(), times: 2);
      expect(got[2], endedByServer);
      expect([...got]..removeAt(2), [0, 1, 3, 4, 5]);
      expect(server.asked.where((n) => n == 2), hasLength(2));
      // Alone: nobody else was with it the second time.
      expect(server.asked.where((n) => n == 3), hasLength(2));
      expect(driver.poolUsage()!.readsSentAgain, 4);
    });

    test('while a read ran: that one fails, those behind it run', () async {
      final (got, server, driver) = await run(
        // Up to its BindComplete, which comes before anything runs.
        (right) => [...right.sublist(0, _endOf(right, '2')), ...lastWords()],
      );
      expect(got[2], endedByServer);
      expect([...got]..removeAt(2), [0, 1, 3, 4, 5]);
      expect(server.asked.where((n) => n == 2), hasLength(1));
      expect(driver.poolUsage()!.readsSentAgain, 3);
    });

    for (final (name, words) in [
      ('A pooler that speaks for it', lastWords(routine: null)),
      ('An error of a pooler', lastWords(code: '08P01', routine: null)),
      ('No word at all', const <int>[]),
    ]) {
      test('$name proves nothing: no read runs a second time', () async {
        final (got, server, driver) = await run((_) => words);
        expect(got.take(2), [0, 1]);
        expect(got.skip(2), everyElement(isA<Exception>()));
        expect(server.asked, hasLength(7));
        expect(driver.poolUsage()!.readsSentAgain, 0);
        expect(await ask(driver, 7), 7);
      });
    }

    for (final (name, hasWork, ask) in [
      ('', false, ask),
      (', whatever its work has left', true, ask),
      (', whatever its work has left: selectColumns', true, askColumns),
    ]) {
      test('in what is left of the time of the read, and not a moment '
          'more$name', () async {
        final server = _Server();
        final driver = await open(
          server,
          queryTimeout: const Duration(milliseconds: 600),
          connectTimeout: const Duration(seconds: 5),
        );
        server.hold();
        final first = ask(driver, 99);
        await until(() => server.asked.length == 1);
        final watch = Stopwatch()..start();
        Future<List<Object?>> three() =>
            all([for (var i = 0; i < 3; i++) ask(driver, i)]);
        final reads = hasWork
            ? (CancellationToken()
                    ..expireIn(const Duration(milliseconds: 880), 'work'))
                  .run(three)
            : three();
        server
          ..ends[0] = ((_) => lastWords(), 1)
          ..release();
        expect(await first, 99);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // From now on the server answers the last words, and no other read.
        server.holdOnly({1, 2});
        final got = await reads;
        expect(watch.elapsedMilliseconds, inInclusiveRange(300, 800));
        expect(got.first, anyOf(0, isA<Exception>()));
        expect(got.skip(1), everyElement(isA<Exception>()));
        server.open(answerHeld: false);
        expect(await ask(driver, 7), 7);
        expect(driver.poolUsage()!.inUse, 0);
        expect(driver.poolUsage()!.waiting, 0);
      });
    }
  });

  group('A read of a body on another connection that was given up meanwhile, '
      'is not sent, and those beside it get their answers:', () {
    /// What [ask] gives in a body on SQLite that is given up while it waits.
    /// Completes once that has happened.
    Future<Future<Object?>> givenUp(Future<Object?> Function() ask) async {
      final other = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'other',
          connections: {
            'other': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      addTearDown(other.closeAll);
      late Future<Object?> given;
      await expectLater(
        other.transaction(() async {
          given = ask()..ignore();
          await Completer<void>().future;
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      return given;
    }

    test('behind a read that has not been answered', () async {
      final server = _Server();
      final driver = await open(server);
      server.hold();
      final first = ask(driver, 99);
      await until(() => server.asked.length == 1);
      final before = ask(driver, 1);
      final given = await givenUp(() => ask(driver, 2));
      final after = ask(driver, 3);
      server.open();
      await expectLater(given, throwsA(isA<TransactionTimeoutException>()));
      expect(await all([first, before, after]), [99, 1, 3]);
      expect(server.asked, [99, 1, 3]);
      expect(await ask(driver, 4), 4);
      expect(server.sessions, 1);
      expect(driver.poolUsage()!.inUse, 0);
    });

    test('but one that the body must still do is sent', () async {
      final server = _Server();
      final driver = await open(server);
      server.hold();
      final first = ask(driver, 99);
      await until(() => server.asked.length == 1);
      final given = await givenUp(
        () => CancellationToken.uncancellable(() => ask(driver, 2)),
      );
      server.open();
      expect(await given, 2);
      expect(await first, 99);
      expect(server.asked, [99, 2]);
    });

    test('for a connection that somebody has alone', () async {
      final server = _Server();
      final driver = await open(server);
      final end = Completer<void>();
      final alone = driver.transaction((_) => end.future);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = ask(driver, 1);
      final given = await givenUp(() => ask(driver, 2));
      final after = ask(driver, 3);
      end.complete();
      await alone;
      await expectLater(given, throwsA(isA<TransactionTimeoutException>()));
      expect(await all([before, after]), [1, 3]);
      expect(server.asked, [1, 3]);
      expect(server.sessions, 1);
      expect(driver.poolUsage()!.inUse, 0);
    });

    test('for the connection on which it is sent again', () async {
      final server = _Server();
      final driver = await open(server);
      server.hold();
      final first = ask(driver, 99);
      await until(() => server.asked.length == 1);
      final login = server.login = Completer<void>();
      late Future<Object?> beside;
      final given = await givenUp(() {
        final ended = ask(driver, 0)..ignore();
        beside = Zone.root.run(() => ask(driver, 1));
        final read = ask(driver, 2);
        server
          ..ends[0] = ((_) => lastWords(), 1)
          ..open();
        return Future.wait([ended, read]);
      });
      expect(await first, 99);
      expect(server.asked, [99, 0, 1, 2]);
      login.complete();
      await expectLater(given, throwsA(isA<TransactionTimeoutException>()));
      expect(await beside, 1);
      expect(server.asked, [99, 0, 1, 2, 1]);
      expect(await ask(driver, 4), 4);
      expect(server.sessions, 2);
      expect(driver.poolUsage()!.inUse, 0);
    });
  });

  test('A read that came after who needs the connection alone does not go '
      'first', () async {
    final server = _Server();
    final driver = await open(server);
    await ask(driver, 0);
    final end = Completer<void>();
    final before = driver.transaction((_) => end.future);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final first = ask(driver, 1);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final alone = driver.transaction((tx) async => true);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final later = ask(driver, 2);
    server.holdOnly({2});
    end.complete();
    await before;
    expect(await first, 1);
    expect(await alone.timeout(const Duration(seconds: 2)), isTrue);
    server.open();
    expect(await later, 2);
  });

  test('Reads that came before who needs the connection alone go before it, '
      'together', () async {
    final server = _Server();
    final driver = await open(server);
    await ask(driver, 0);
    final end = Completer<void>();
    final before = driver.transaction((_) => end.future);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final reads = [for (var i = 1; i < 4; i++) ask(driver, i)];
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final order = <String>[];
    final all = [
      for (final read in reads) read.then((n) => order.add('$n')),
      driver.transaction((tx) async => order.add('alone')),
    ];
    end.complete();
    await before;
    await Future.wait(all).timeout(const Duration(seconds: 2));
    expect(order, ['1', '2', '3', 'alone']);
  });

  group('A connection that reads share', () {
    Future<PgWireConnection> connect(
      _Server server, {
      Duration queryTimeout = const Duration(seconds: 5),
    }) async {
      await server.start();
      final connection = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: '127.0.0.1',
            port: server.port,
            database: 'd',
            username: 'u',
          ),
          sslMode: pg.SslMode.disable,
          securityContext: null,
          connectTimeout: const Duration(seconds: 5),
          queryTimeout: queryTimeout,
          applicationName: 'shared',
          maxConnections: 1,
          sharedReads: 8,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      addTearDown(() => connection.close(force: true));
      addTearDown(server.stop);
      await connection.connect();
      return connection..beginSharing();
    }

    test('answers everybody when the code of a value closes it', () async {
      for (var at = 0; at < 3; at++) {
        final connection = await connect(_Server());
        final got = all([
          for (var i = 0; i < 3; i++)
            connection.select(read, [
              i == at
                  ? pg.TypedValue(
                      pg.Type.jsonb,
                      _Closes(() => connection.close(force: true)),
                    )
                  : i,
            ])..ignore(), // Told before all() listens.
        ]);
        expect(
          await got.timeout(const Duration(seconds: 3)),
          everyElement(isA<Exception>()),
        );
      }
    });

    test('runs no code of a value any more once it is closed', () async {
      final connection = await connect(_Server());
      var ran = 0;
      final got = await all([
        connection.select(read, [
          pg.TypedValue(
            pg.Type.jsonb,
            _Closes(() => connection.close(force: true)),
          ),
        ]),
        connection.select(read, [
          pg.TypedValue(pg.Type.jsonb, _Closes(() async => ran++)),
        ]),
      ]);
      expect(got, everyElement(isA<PgNotRun>()));
      expect(ran, 0);
    });

    // A process that ends with reads unread makes its system reset the
    // connection. A read sent just then fails to go out, with what the server
    // said before still there to be read.
    test('is reset with its last words unread: they are the error', () async {
      final server = _Server();
      final connection = await connect(server);
      final got = await all([
        connection.select(read, [
          pg.TypedValue(
            pg.Type.jsonb,
            _Closes(() => server.reset(lastWords())),
          ),
        ]),
        connection.select(read, [2]),
      ]);
      expect(
        got,
        everyElement(
          isA<PgNotRun>().having(
            (e) => e.cause,
            'cause',
            isA<pg.ServerException>().having((e) => e.code, 'code', '57P01'),
          ),
        ),
      );
      expect(connection.isOpen, isFalse);
    }, testOn: 'linux');

    test('is reset without a word: nothing says that no read ran', () async {
      final server = _Server();
      final connection = await connect(server);
      final got = await all([
        connection.select(read, [
          pg.TypedValue(pg.Type.jsonb, _Closes(() => server.reset(const []))),
        ]),
        connection.select(read, [2]),
      ]);
      expect(
        got,
        everyElement(
          allOf(isA<pg.PgException>(), isNot(isA<pg.ServerException>())),
        ),
      );
      expect(connection.isOpen, isFalse);
    }, testOn: 'linux');

    test('closes once the answers that nobody waits for have come', () async {
      final server = _Server();
      final connection = await connect(
        server,
        queryTimeout: const Duration(milliseconds: 200),
      );
      server.hold();
      final got = await all([
        for (var i = 0; i < 3; i++) connection.select(read, [i]),
      ]);
      expect(got, everyElement(isA<TimeoutException>()));
      var isClosed = false;
      final closing = connection.close().then((_) => isClosed = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(isClosed, isFalse);
      server.open();
      await closing.timeout(const Duration(seconds: 2));
    });

    test('closes also when a read that waits has to go elsewhere', () async {
      final server = _Server()..heedsCancel = false;
      final connection = await connect(
        server,
        queryTimeout: const Duration(milliseconds: 200),
      );
      server.hold();
      unawaited(
        all([
          connection.select(read, [1]),
        ]),
      );
      await until(() => server.cancels == 1);
      // It is answered before the cancel comes, which may hit the next.
      final closing = connection.close();
      final second = all([
        connection.select(read, [2]),
      ]);
      server.open();
      await closing.timeout(const Duration(seconds: 2));
      expect(await second, everyElement(isA<PgNotRun>()));
    });
  });

  test('Who needs a connection alone waits for the reads that were there, not '
      'for those that come after', () async {
    final server = _Server();
    final driver = await open(server, pool: 2);
    server.hold();
    final before = [for (var i = 0; i < 12; i++) ask(driver, i)];
    await until(() => server.sessions == 2 && server.asked.length > 1);
    var isDone = false;
    final write = driver.transaction((tx) async {
      await tx.execute('UPDATE a SET b = 1');
      isDone = true;
    });
    // Reads without an end, five or more at any moment.
    var goesOn = true;
    var after = 0;
    Future<void> storm(int from) async {
      for (var i = from; goesOn; i += 10) {
        expect(await ask(driver, i), i);
        after++;
      }
    }

    final storms = [for (var i = 0; i < 40; i++) storm(1000 + i)];
    server.open();
    await until(() => isDone);
    final behind = after;
    await write;
    goesOn = false;
    await Future.wait(storms);
    expect(await all(before), [for (var i = 0; i < 12; i++) i]);
    // Of 40 storms, what one more batch on the other connection can bring.
    expect(behind, lessThan(200), reason: 'while the write waited');
    expect(driver.poolUsage()!.waiting, 0);
  });

  test('The boot check, and with it the doctor, names a value that is wrong or '
      'does nothing', () {
    String? found(String? value, [Map<String, String> more = const {}]) {
      final env = Env.fromMap({
        'DB_CONNECTION': 'pgsql',
        'DB_PGSQL_SHARED_READS': ?value,
        ...more,
      });
      final config = ConfigRepository()
        ..register<DatabaseConfig>(
          DatabaseConfig.fromEnv(env, basePath: '/srv'),
        );
      final issue = DatabaseConfig.check(env, config).singleOrNull;
      return issue == null ? null : '${issue.level.name}: ${issue.message}';
    }

    const package = {'DB_PGSQL_CLIENT': 'package'};
    for (final value in [null, '', '0', '2', '8']) {
      expect(found(value), isNull, reason: value);
    }
    expect(found('0', package), isNull);
    expect(found('many'), startsWith('error: DB_PGSQL_SHARED_READS "many"'));
    expect(found('1'), startsWith('warning: DB_PGSQL_SHARED_READS=1 does'));
    expect(found('8', package), contains('DB_PGSQL_CLIENT=package'));
    expect(found('8', {'DB_CONNECTION': 'mysql'}), isNull);
    final options = DatabaseConfig.fromEnv(
      Env.fromMap({'DB_PGSQL_SHARED_READS': '8'}),
      basePath: '/srv',
    ).connections['pgsql']!;
    expect(
      PostgresDriver.fromConfig('pgsql', options),
      isA<PostgresDriver>().having(
        (driver) => driver.sharedReads,
        'sharedReads',
        8,
      ),
    );
  });

  test('Without a number eight share with the native engine, and none with '
      'dart:io', () {
    int reads(Map<String, String> values) {
      final env = Env.fromMap(values);
      Container.setRoot(Container()..instance<Env>(env));
      addTearDown(() => Container.setRoot(null));
      final config = DatabaseConfig.fromEnv(env, basePath: '/srv');
      final checked = ConfigRepository()..register<DatabaseConfig>(config);
      expect(DatabaseConfig.check(env, checked), isEmpty);
      return PostgresDriver.fromConfig(
        'pgsql',
        config.connections['pgsql']!,
      ).sharedReads;
    }

    const native = {'DARAVEL_ENGINE': 'native', 'DB_CONNECTION': 'pgsql'};
    const io = {'DARAVEL_ENGINE': 'io', 'DB_CONNECTION': 'pgsql'};
    expect(reads(native), 8);
    expect(reads({...native, 'DB_PGSQL_SHARED_READS': ''}), 8);
    expect(reads({...native, 'DB_PGSQL_SHARED_READS': '0'}), 0);
    expect(reads({...native, 'DB_PGSQL_SHARED_READS': '3'}), 3);
    expect(reads({...native, 'DB_PGSQL_CLIENT': 'package'}), 0);
    expect(reads(io), 0);
    expect(reads({...io, 'DB_PGSQL_SHARED_READS': '3'}), 3);
  });

  test('Zero, or a number, in the environment also holds for a connection that '
      'the application makes itself, from a URL', () {
    int reads(Map<String, String> values, [String more = '']) {
      final env = Env.fromMap({'DARAVEL_ENGINE': 'native', ...values});
      Container.setRoot(Container()..instance<Env>(env));
      addTearDown(() => Container.setRoot(null));
      return PostgresDriver.fromConfig(
        'legacy',
        ConnectionConfig.fromUrl('pgsql://u:p@localhost/d$more'),
      ).sharedReads;
    }

    expect(reads({}), 8);
    expect(reads({'DB_PGSQL_SHARED_READS': '0'}), 0);
    expect(reads({'DB_PGSQL_SHARED_READS': '3'}), 3);
    expect(reads({'DB_MYSQL_SHARED_READS': '0'}), 8);
    expect(reads({}, '?shared_reads=0'), 0);
    expect(reads({'DB_PGSQL_SHARED_READS': '0'}, '?shared_reads=4'), 4);
    expect(reads({'DARAVEL_ENGINE': 'io'}), 0);
    expect(reads({'DARAVEL_ENGINE': 'io'}, '?shared_reads=4'), 4);
    expect(
      () => reads({}, '?shared_reads=many'),
      throwsA(isA<ConfigException>()),
    );
  });

  test('The setting is a whole number', () {
    expect(PostgresDriver.sharedReadsOption(null), 0);
    expect(PostgresDriver.sharedReadsOption(' 8 '), 8);
    for (final value in ['-1', 'on', '1.5']) {
      expect(
        () => PostgresDriver.sharedReadsOption(value),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('DB_PGSQL_SHARED_READS'),
          ),
        ),
      );
    }
  });
}

/// Where the first message of [type] ends in [answer].
int _endOf(List<int> answer, String type) {
  final data = ByteData.sublistView(Uint8List.fromList(answer));
  for (var at = 0; ;) {
    final end = at + 1 + data.getInt32(at + 1);
    if (answer[at] == type.codeUnitAt(0)) {
      return end;
    }
    at = end;
  }
}

/// For how long this process did nothing, at most, until it is asked.
final class _HeldUp {
  _HeldUp() {
    _timer = Timer.periodic(const Duration(milliseconds: 2), (_) => _look());
  }

  late final Timer _timer;
  final Stopwatch _since = Stopwatch()..start();
  Duration _longest = Duration.zero;

  void _look() {
    if (_since.elapsed > _longest) {
      _longest = _since.elapsed;
    }
    _since.reset();
  }

  Duration stop() {
    _look();
    _timer.cancel();
    return _longest;
  }
}

final class _Unsendable {
  Object toJson() => throw StateError('no');
}

/// The messages of [answer], each with its type.
List<List<int>> _split(List<int> answer) {
  final messages = <List<int>>[];
  for (var at = 0; at < answer.length;) {
    final data = ByteData.sublistView(Uint8List.fromList(answer), at);
    final length = 1 + data.getInt32(1);
    messages.add(answer.sublist(at, at + length));
    at += length;
  }
  return messages;
}

/// Answers `SELECT $1::int8 AS n` with the value it was asked for, when it is
/// allowed to, in the order it was asked.
final class _Server {
  late FakePostgres _fake;
  FakeTlsPostgres? _tls;

  /// The values asked for, in the order they came.
  final List<int> asked = [];
  int cancels = 0;
  bool heedsCancel = true;

  /// From the end of a cancel request to the error of what it hit.
  Duration cancelTakes = Duration.zero;

  /// How long a session takes for each answer, by its number.
  Duration Function(int session)? takes;

  /// While it is not completed, a cancel does not end its own
  /// connection: whoever sent it does not know that it was passed on.
  Completer<void>? passesOn;

  /// What it says before it ends a session of which a read was cancelled.
  List<int>? endsAfterCancel;

  /// Whether a cancel hits all that wait, and not only the first.
  bool cancelsAll = false;

  /// A cancel hits all that wait, and each hears of it by itself, the first
  /// one first: so that one also runs again before the next.
  void hitsBoth() {
    cancelsAll = true;
    cancelTakes = const Duration(milliseconds: 25);
    takes = (_) => cancelTakes;
  }

  /// Answers other than the right one, by the value.
  final Map<int, List<int> Function(List<int> right)> answers = {};

  /// What it says instead of answering a value, and how often, before it ends
  /// the session.
  final Map<int, (List<int> Function(List<int> right), int)> ends = {};
  final Set<FakeSession> _ended = {};

  bool Function(int n) _isHeld = (_) => false;
  Completer<void> _changed = Completer<void>();
  final Set<int> _dropped = {};
  final List<FakeSession> _open = [];

  int get port => _tls?.port ?? _fake.port;

  /// How many sessions keep [sql] under a name. One without a name is for the
  /// batch that it comes in, and one that was closed is gone.
  int keeping(String sql) => _open
      .where(
        (session) => (_known[session] ?? const {}).entries.any(
          (it) => it.key.isNotEmpty && it.value == sql,
        ),
      )
      .length;
  final Expando<Map<String, String>> _known = Expando();

  /// With TLS: lets nobody more in until told to.
  FakeTlsGate holdLogins() => _tls!.gate = FakeTlsGate();

  /// How many sessions were asked for. Not the connections: one for a cancel
  /// may be there before it says so, and says nothing when the answer comes
  /// first.
  int sessions = 0;

  /// Answers nothing from now on.
  void hold() => _set((_) => true);

  /// Answers what has come until now, and nothing after it.
  void release() {
    final known = asked.toSet();
    _set((n) => !known.contains(n));
  }

  /// Answers all but [values].
  void holdOnly(Set<int> values) => _set(values.contains);

  /// Answers everything; what is held never, without [answerHeld].
  void open({bool answerHeld = true}) {
    if (!answerHeld) {
      _dropped.addAll(asked.where(_isHeld));
    }
    _set((_) => false);
  }

  /// Lets nobody in until it completes.
  Completer<void>? login;

  /// How many sessions it lets in, and how many more it has refused.
  int room = 1 << 30;
  int refused = 0;

  /// Ends every session without a word, or only the one that was asked for
  /// the value [of].
  void drop({int? of}) {
    for (final session in _open) {
      if (of == null || _under[session]!.contains(of)) {
        session.socket.destroy();
      }
    }
  }

  /// Another cancel arrives for what is held.
  void cancelHeld() {
    for (final session in _open) {
      _cancel(session);
    }
  }

  void _cancel(FakeSession session) {
    final held = _under[session]!.where(_isHeld).toList();
    final hit = cancelsAll ? held : held.take(1).toList();
    _under[session]!.removeAll(hit);
    _cancelled.addAll(hit);
    _set(_isHeld);
  }

  final Set<int> _cancelled = {};
  final Expando<Set<int>> _under = Expando();

  /// Says [words] and resets every session (Linux).
  void reset(List<int> words) {
    for (final session in _open) {
      session.send(words);
      session.socket
        // SO_LINGER, on and for 0 seconds.
        ..setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            13,
            Uint8List.sublistView(Int32List.fromList([1, 0])),
          ),
        )
        ..destroy();
    }
  }

  void _set(bool Function(int n) isHeld) {
    _isHeld = isHeld;
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }

  Future<void> start({bool tls = false}) async {
    sessions = 0;
    _open.clear();
    // Each session answers one after the other, and reads on meanwhile.
    final last = Expando<Future<void>>();
    final tags = Expando<Uint8List>();
    Future<void> onCancel(Uint8List request) async {
      cancels++;
      if (heedsCancel) {
        _cancel(_open[ByteData.sublistView(request).getInt32(12)]);
      }
      await passesOn?.future;
    }

    void onBatch(FakeSession session, String type) {
      if (type == '') {
        sessions++;
        session.messages.clear();
        if (_open.length >= room) {
          // Counted when the client has heard it, not when it is said.
          unawaited(session.left.then((_) => refused++));
          session.send(
            Reply.error('53300', 'too many clients', severity: 'FATAL'),
          );
          unawaited(session.socket.close());
          return;
        }
        final welcome = Reply.trustedWith(_open.length);
        _open.add(session);
        _under[session] = {};
        unawaited(session.socket.done.then((_) {}, onError: (_) {}));
        if (login?.future case final login?) {
          unawaited(login.then((_) => session.send(welcome)));
        } else {
          session.send(welcome);
        }
        return;
      }
      final messages = [...session.messages];
      session.messages.clear();
      if (type == 'Q') {
        final sql = latin1.decode(messages.last.$2).split('\x00').first;
        session.send([
          ...Reply.done(sql.split(RegExp('[ ;]')).first),
          ...Reply.ready(sql.startsWith('BEGIN') ? 'T' : 'I'),
        ]);
        return;
      }
      final names = _known[session] ??= <String, String>{};
      for (final (type, body) in messages) {
        if (type == 'P') {
          final [name, sql, ...] = latin1.decode(body).split('\x00');
          names[name] = sql;
        } else if (type == 'C' && body.first == 0x53) {
          names.remove(latin1.decode(body.sublist(1, body.length - 1)));
        }
      }
      final (:name, :first) = _read(messages.lastWhere((m) => m.$1 == 'B').$2);
      final sql = names[name]!;
      if (sql.contains("set_config('application_name'")) {
        tags[session] = first;
      } else if (sql.startsWith('SELECT pid')) {
        // So that the client keeps statements by name.
        session.send([
          ...Reply.message('1'),
          ...Reply.message('2'),
          ...Reply.columns({'pid': 23, 'started': 25, 'name': 25}),
          ...Reply.row([
            Reply.int32(4711),
            latin1.encode('1.0'),
            tags[session],
          ]),
          ...Reply.done('SELECT 1'),
          ...Reply.message('3'),
          ...Reply.ready(),
        ]);
        return;
      }
      if (!sql.startsWith(r'SELECT $1::int8')) {
        final isFirst = sql == 'SELECT 1';
        session.send([
          for (final (type, body) in messages)
            if (type == 'P')
              ...Reply.message('1')
            else if (type == 'B')
              ...Reply.message('2')
            else if (type == 'D') ...[
              if (body.first == 0x53) ...Reply.parameters(const []),
              ...Reply.message('n'),
            ] else if (type == 'E')
              ...Reply.done(isFirst ? 'SELECT 1' : sql.split(' ').first),
          ...Reply.message('3'),
          ...Reply.ready(
            messages.any((m) => m.$1 == 'B') &&
                    latin1.decode(messages.first.$2).contains('BEGIN')
                ? 'T'
                : 'I',
          ),
        ]);
        return;
      }
      final value = first!.length == 8
          ? ByteData.sublistView(first).getInt64(0)
          : int.parse(latin1.decode(first));
      asked.add(value);
      _under[session]!.add(value);
      final turn = last[session] ?? Future<void>.value();
      last[session] = turn.then((_) async {
        while (_isHeld(value)) {
          if (_cancelled.remove(value)) {
            await Future<void>.delayed(cancelTakes);
            session.send([
              // What it closes comes before anything can be cancelled.
              for (final _ in messages.takeWhile((m) => m.$1 == 'C'))
                ...Reply.message('3'),
              ...Reply.error('57014', 'canceling statement'),
              ...endsAfterCancel ?? Reply.ready(),
            ]);
            if (endsAfterCancel != null) {
              _ended.add(session);
              await session.socket.flush();
              session.socket.destroy();
            }
            return;
          }
          await _changed.future;
          if (_ended.contains(session)) {
            return;
          }
          if (_dropped.contains(value)) {
            return;
          }
        }
        if (takes?.call(_open.indexOf(session)) case final time?) {
          await Future<void>.delayed(time);
        }
        final right = [
          for (final (type, body) in messages)
            ...switch (type) {
              'C' => Reply.message('3'),
              'P' => Reply.message('1'),
              'B' => Reply.message('2'),
              // Of a statement: what its parameters are goes first.
              'D' => [
                if (body.first == 0x53) ...Reply.parameters([20]),
                ...Reply.columns({'n': 20}),
              ],
              'E' => [
                ...Reply.row([Reply.int64(value)]),
                ...Reply.done('SELECT 1'),
              ],
              _ => Reply.ready(),
            },
        ];
        if (_ended.contains(session)) {
          return;
        }
        _under[session]!.remove(value);
        if (ends[value] case (final words, final times) when times > 0) {
          ends[value] = (words, times - 1);
          _ended.add(session);
          session.send(words(right));
          await session.socket.flush();
          session.socket.destroy();
          return;
        }
        session.send(answers[value]?.call(right) ?? right);
      });
    }

    if (tls) {
      _tls = await FakeTlsPostgres.start(onBatch: onBatch, onCancel: onCancel);
    } else {
      _fake = await FakePostgres.start(onBatch: onBatch, onCancel: onCancel);
    }
  }

  /// The statement of a Bind message, and its first value.
  static ({String name, Uint8List? first}) _read(Uint8List bind) {
    final data = ByteData.sublistView(bind);
    final start = bind.indexOf(0) + 1;
    final end = bind.indexOf(0, start);
    // The formats, then the count and the values.
    final at = end + 1 + 2 + 2 * data.getInt16(end + 1) + 2;
    return (
      name: latin1.decode(bind.sublist(start, end)),
      first: data.getInt16(at - 2) == 0
          ? null
          : bind.sublist(at + 4, at + 4 + data.getInt32(at)),
    );
  }

  Future<void> stop() => _tls?.stop() ?? _fake.stop();
}

/// A value whose code does something else first.
final class _Closes {
  _Closes(this._run);

  final void Function() _run;

  Object? toJson() {
    _run();
    return 1;
  }
}
