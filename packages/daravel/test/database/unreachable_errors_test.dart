import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_errors.dart'
    show unknownCommit;
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// Which errors say that a database server is gone, without one.
void main() {
  bool socket(Object error, {bool wasReached = false}) =>
      UnreachableErrors.ofSocket(error, wasReached: wasReached);
  SocketException os(int code) =>
      SocketException('x', osError: OSError('y', code));

  test('refused, reset, no route and timed out are the server', () {
    for (final code in [111, 104, 113, 110, 32, 10061]) {
      expect(socket(os(code)), isTrue, reason: '$code');
    }
    expect(socket(const SocketException('Connection timed out')), isTrue);
    expect(
      socket(
        const HandshakeException('Connection terminated during handshake'),
      ),
      isTrue,
    );
  });

  test('what the process itself lacks, and a certificate, are not', () {
    for (final code in [1, 13, 23, 24, 10013, 10024]) {
      expect(socket(os(code), wasReached: true), isFalse, reason: '$code');
    }
    expect(
      socket(const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
      isFalse,
    );
    expect(socket(const FormatException('x'), wasReached: true), isFalse);
  });

  test('a name that does not resolve, a socket file that is not there: a '
      'mistake, until they were right once', () {
    for (final error in [
      const SocketException("Failed host lookup: 'db'"),
      os(2),
    ]) {
      expect(socket(error), isFalse);
      expect(socket(error, wasReached: true), isTrue);
    }
  });

  test("PostgreSQL's own words", () {
    final driver = PostgresDriver(host: 'db', database: 'd');
    for (final text in [
      'Connection is closing down',
      'Socket error: SocketException: Broken pipe',
      'The underlying socket to Postgres has been closed unexpectedly.',
      'The connection was closed: a read that shared it was not answered in '
          'time.',
    ]) {
      expect(driver.isUnreachable(pg.PgException(text)), isTrue, reason: text);
    }
    for (final text in [
      'Server does not support SSL, but it was required.',
      'Query timed out while waiting for the connection to become available.',
      'The pool is closing, cannot open a connection.',
    ]) {
      expect(driver.isUnreachable(pg.PgException(text)), isFalse, reason: text);
    }
    expect(
      driver.isUnreachable(TimeoutException('Failed to acquire connection.')),
      isTrue,
    );
    expect(driver.isUnreachable(TimeoutException('Query timed out')), isFalse);
    // Not when it was a COMMIT, which may have happened.
    for (final cause in [
      pg.PgException('Connection is closing down'),
      TimeoutException('Failed to acquire connection.'),
      const SocketException('Connection reset'),
    ]) {
      expect(driver.isUnreachable(unknownCommit(cause)), isFalse);
    }
  });

  for (final client in PostgresClient.values) {
    test('a login refused with 57P01, 57P02 or 57P03 is the server gone, one '
        'with 53300 a full server, one with 28P01 or 3D000 neither '
        '(client ${client.name})', () async {
      for (final (code, gone) in [
        ('57P01', true),
        ('57P02', true),
        ('57P03', true),
        ('53300', false),
        ('28P01', false),
        ('3D000', false),
      ]) {
        final server = await FakePostgres.start(
          onBatch: (session, _) async {
            session.send(Reply.error(code, 'no', severity: 'FATAL'));
            await session.socket.close();
          },
        );
        final driver = PostgresDriver(
          host: '127.0.0.1',
          port: server.port,
          database: 'd',
          username: 'u',
          connectTimeout: const Duration(seconds: 5),
          client: client,
        );
        await expectLater(
          driver.connect(),
          throwsA(
            predicate(
              (Object e) =>
                  driver.isUnreachable(e) == gone &&
                  e is PoolExhaustedException == (code == '53300'),
              code,
            ),
          ),
        );
        await server.stop();
      }
    });
  }

  group('a statement whose answer was lost', () {
    const mysql = SqlDialect.mysql, postgres = SqlDialect.postgres;
    final lost = const SocketException('Connection reset');

    Object explained(
      String sql, {
      SqlDialect dialect = postgres,
      Object? error,
      bool? inTransaction,
    }) => QueryExceptionExecutor(
      _Nothing(dialect),
      'main',
      null,
      unreachable: _Always(),
      isInTransaction: inTransaction == null ? null : () => inTransaction,
    ).explain(sql, const [], error ?? lost);

    final isOutage = isA<DatabaseUnreachableException>();
    final mayHaveRun = isA<UnknownWriteException>();

    test('that only reads is an outage', () {
      for (final sql in [
        'select 1',
        ' SELECT * FROM "orders" WHERE "item" = \$1 AND "id" IN (\$2, \$3)',
        'select count(*) as aggregate from "update_log" where "a" = \'; x\'',
        "select 'it''s; delete from a' as text;",
        'select case when a then 1 end from commit_log -- insert into a\n',
        '/* a page */ (select "a" from "b") union (select "a" from "c")',
        'select * from "jobs" where id = 1 for update skip locked',
        'select * from "jobs" for no key update',
        'WITH RECURSIVE t AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) '
            'SELECT max(n) FROM t',
        'select lower("name"), "data"->>\'a\', coalesce(sum(x), 0) '
            'over (partition by y)::numeric(10, 2) from t',
        'SHOW server_version',
        'SELECT pg_sleep(5)',
        // One comment: they nest.
        'select 1 /* a /* b */ ; delete from a; -- */',
      ]) {
        expect(explained(sql), isOutage, reason: sql);
      }
      for (final sql in [
        'SELECT `a`, REPLACE(`b`, "x", "y") FROM `c` WHERE `d` = ?',
        'select * from `a` where json_contains(`b`, ?) lock in share mode',
        'SHOW TABLES',
        'select match(`a`) against (? in boolean mode), year(`b`) from `c`',
        'select 1 # it\'s\n',
      ]) {
        expect(explained(sql, dialect: mysql), isOutage, reason: sql);
      }
    });

    test('and is, or may be, no read may have run', () {
      for (final sql in [
        'INSERT INTO "orders" ("item") VALUES (\$1)',
        'update a set b = 1',
        'delete from a',
        'WITH gone AS (DELETE FROM a RETURNING *) SELECT * FROM gone',
        'WITH x AS (UPDATE a SET b = 1 RETURNING *) SELECT * FROM x',
        'SELECT * INTO copy FROM a',
        'SELECT place_order(\$1)',
        'SELECT place_order (1)',
        'SELECT place_order/* now */(1)',
        'SELECT "Place Order"(1)',
        'SELECT app.count(1)',
        "SELECT nextval('ids')",
        'SELECT match(\$1, \$2)',
        'WITH hot AS (SELECT key FROM a ORDER BY key) UPDATE a SET b = 1',
        'WITH hot AS (SELECT no key FROM a) UPDATE a SET b = 1',
        'select 1; delete from a',
        r"select 'a\'; delete from a; select '",
        r'select $$a$$; delete from a',
        r'select $$a',
        'select 1 /* a /* b */ */ ; delete from a',
        'select 1 /* a /* b */ ; delete from a',
        "select 'open",
        'EXPLAIN ANALYZE DELETE FROM a',
        'CALL refund(1)',
        'TRUNCATE a',
        'COMMIT',
        'begin; insert into a values (1); commit',
        'INSERT INTO a VALUES (1);\n END',
        "COMMIT PREPARED 'x'",
        '/* last */ commit',
        '',
      ]) {
        expect(explained(sql), mayHaveRun, reason: sql);
      }
      for (final dialect in [mysql, SqlDialect.sqlite]) {
        expect(
          explained(
            'select 1 /* a /* b */ ; delete from a; -- */',
            dialect: dialect,
          ),
          mayHaveRun,
          reason: 'comments do not nest on $dialect',
        );
      }
      for (final sql in [
        'select 1 /*! into outfile "x" */',
        'select 1 /*M! , f() */',
        'select 1 # it\'s\n; delete from a',
        'select 1--f()',
        'select pg_sleep(1)',
        r"select 'a\' or f() or 'b'",
      ]) {
        expect(explained(sql, dialect: mysql), mayHaveRun, reason: sql);
      }
    });

    test('in a transaction is an outage, unless it may have committed', () {
      Object within(String sql, [SqlDialect dialect = postgres]) =>
          explained(sql, dialect: dialect, inTransaction: true);
      for (final sql in [
        'insert into a values (1)',
        'create table a (id int)',
        'select place_order(1)',
        'insert into a values (1); insert into a values (2);',
        'ROLLBACK TO SAVEPOINT daravel_sp_1',
      ]) {
        expect(within(sql), isOutage, reason: sql);
      }
      for (final sql in [
        'COMMIT',
        'insert into a values (1); commit',
        'end',
        "prepare transaction 'x'",
        'rollback; insert into a values (1)',
      ]) {
        expect(within(sql), mayHaveRun, reason: sql);
      }
      for (final sql in [
        'insert into a values (1)',
        'SAVEPOINT daravel_sp_1',
        'set @a = 1',
        'replace into a values (1)',
      ]) {
        expect(within(sql, mysql), isOutage, reason: sql);
      }
      for (final sql in [
        'create table a (id int)',
        'truncate a',
        'call refund()',
        'start transaction',
        'set @@session.autocommit = 1',
        'set statement max_statement_time = 1 for truncate a',
      ]) {
        expect(within(sql, mysql), mayHaveRun, reason: sql);
      }
      // MySQL committed it at a change of the schema before.
      expect(
        explained('insert into a values (1)', inTransaction: false),
        mayHaveRun,
      );
      // A read as well: what the transaction had written is saved.
      expect(explained('select 1', inTransaction: false), mayHaveRun);
    });

    test('and that the server says it ended is an outage, if it is one', () {
      const ended = FormatException('ended');
      expect(explained('insert into a values (1)', error: ended), isOutage);
      expect(explained('select place_order(1)', error: ended), isOutage);
      for (final sql in [
        'insert into a values (1); insert into a values (2)',
        'call refund()',
        'commit',
        'vacuum a',
      ]) {
        expect(explained(sql, error: ended), mayHaveRun, reason: sql);
      }
    });

    test('says so, without the values', () {
      final error =
          QueryExceptionExecutor(
                _Nothing(postgres),
                'main',
                null,
                unreachable: _Always(),
              ).explain('update a set b = ?', const ['secret'], lost)
              as UnknownWriteException;
      expect('$error', contains('may have run'));
      expect('$error', contains('Connection: main, SQL: update a set b = ?'));
      expect('$error', isNot(contains('secret')));
      expect(error.previous, same(lost));
    });
  });
}

final class _Always implements UnreachableErrors {
  @override
  bool isUnreachable(Object error) => true;
  @override
  bool hasEnded(Object error) => error is FormatException;

  @override
  bool mayStillRun(Object error) => false;
}

final class _Nothing implements QueryExecutor {
  _Nothing(this.dialect);

  @override
  final SqlDialect dialect;

  @override
  Object? noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
