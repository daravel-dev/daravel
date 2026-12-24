import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel/src/database/query/sql_effect.dart';
import 'package:test/test.dart';

/// What a statement can do to its transaction, by its text alone.
void main() {
  const pg = SqlDialect.postgres;
  const my = SqlDialect.mysql;

  void check(
    TransactionEffect effect,
    SqlDialect dialect,
    List<String> texts, {
    bool isScript = false,
  }) {
    for (final sql in texts) {
      expect(
        TransactionEffect.of(sql, dialect, isScript: isScript),
        effect,
        reason: sql,
      );
    }
  }

  test('PostgreSQL, one statement', () {
    check(TransactionEffect.none, pg, [
      'SELECT 1',
      "insert into orders values (E'it\\'s')",
      'CREATE TABLE a (id INT)',
      r'DO $$ BEGIN PERFORM 1; END; $$',
      'CALL work()',
      'ROLLBACK TO SAVEPOINT a',
      'ROLLBACK WORK TO a',
      'PREPARE commit AS SELECT 1',
      'BEGIN',
      '/* commit */ SELECT 1',
    ]);
    check(TransactionEffect.mayCommit, pg, [
      'COMMIT',
      ' /* it */ End;',
      'END/*x*/ WORK',
      "PREPARE TRANSACTION 'a'",
      '-- it\rCOMMIT',
    ]);
    check(TransactionEffect.mayReplace, pg, [
      'COMMIT AND CHAIN',
      'END/*x*/ AND CHAIN',
    ]);
    check(TransactionEffect.rollsBack, pg, ['ROLLBACK', 'ABORT']);
    // Its comments nest.
    check(TransactionEffect.unknown, pg, ['/* /* */ */ SELECT 1']);
  });

  test('PostgreSQL, a script', () {
    check(TransactionEffect.none, pg, isScript: true, [
      'UPDATE a SET b = 1; SELECT 1;',
      r"DO $It$ BEGIN PERFORM 'x'; END; $It$; SELECT 1",
      r'SELECT $$; commit$$, $1',
      "SELECT '; commit'; SELECT 1 -- ; commit",
    ]);
    check(TransactionEffect.mayCommit, pg, isScript: true, ['COMMIT;']);
    check(TransactionEffect.mayReplace, pg, isScript: true, [
      'SELECT 1; COMMIT',
      'SELECT 1; -- it\rCOMMIT',
      'COMMIT; BEGIN',
      'ROLLBACK; SELECT 1',
    ]);
    // Not read for certain.
    check(TransactionEffect.unknown, pg, isScript: true, [
      "SELECT E'\\''; COMMIT; --'",
      r'SELECT $a$ $A$; COMMIT; SELECT $A$ $a$',
      r'SELECT $a$',
      '',
    ]);
  });

  test('MySQL, one statement', () {
    check(TransactionEffect.none, my, [
      'SELECT 1',
      r"INSERT INTO orders VALUES ('it\'s')",
      '(SELECT 1) UNION (SELECT 2)',
      'SET @a = 1',
      'SET SESSION max_statement_time = 5',
      'SET STATEMENT max_statement_time = 5 FOR SELECT 1',
      'SET STATEMENT max_statement_time = 5 FOR SELECT 1 FOR UPDATE',
      'SAVEPOINT a',
      'ROLLBACK TO a',
      'DO SLEEP(0)',
    ]);
    check(TransactionEffect.mayCommit, my, [
      'CREATE TABLE a (id INT)',
      '-- it\nDROP TABLE a',
      'TRUNCATE a',
      'LOCK TABLES a WRITE',
      'UNLOCK TABLES',
      "SET PASSWORD = 'a'",
      'GRANT SELECT ON a TO b',
    ]);
    check(TransactionEffect.mayReplace, my, [
      'COMMIT',
      'COMMIT AND CHAIN',
      'BEGIN',
      'START TRANSACTION',
      'SET autocommit = 1',
      'SET STATEMENT max_statement_time = 1 FOR COMMIT',
      'SET STATEMENT max_statement_time = 1, b = 2 FOR BEGIN',
      'XA START 1',
    ]);
    check(TransactionEffect.unknown, my, [
      'CALL work()',
      'EXECUTE it',
      "EXECUTE IMMEDIATE 'COMMIT'",
      '/*!40000 COMMIT */',
      'l: BEGIN NOT ATOMIC COMMIT; END',
      "SIGNAL SQLSTATE '40001'",
      'SET STATEMENT max_statement_time = 1 FOR CALL work()',
      'SET STATEMENT max_statement_time = 1 /*!40000 FOR COMMIT */',
    ]);
    check(TransactionEffect.rollsBack, my, ['ROLLBACK']);
  });

  test('what may be saved of a statement that failed', () {
    const mariadb = SqlDialect.mariadb;
    const sqlite = SqlDialect.sqlite;
    void part(bool expected, List<SqlDialect> dialects, List<String> texts) {
      for (final sql in texts) {
        for (final dialect in dialects) {
          expect(
            SqlEffect.failsInPart(sql, dialect),
            expected,
            reason: '$dialect: $sql',
          );
        }
      }
    }

    part(false, SqlDialect.values, [
      "INSERT INTO a VALUES ('it')",
      r"INSERT INTO a VALUES ('it\'s')",
      "INSERT INTO a VALUES ('; it');",
      '-- it\nUPDATE a SET b = 1',
      'CREATE TABLE a (id INT)',
      'SELECT work()',
    ]);
    part(true, SqlDialect.values, [
      'INSERT INTO a VALUES (1); COMMIT; INSERT INTO b VALUES (1)',
      'CALL work()',
    ]);
    part(true, [my, mariadb, sqlite], ['UPDATE a SET b = 1; DELETE FROM c']);
    part(true, [my, mariadb], ['EXECUTE it', 'BEGIN NOT ATOMIC CALL a(); END']);
    part(
      false,
      [pg],
      [
        'UPDATE a SET b = 1; DELETE FROM c',
        'EXECUTE it',
        r'DO $$ BEGIN DELETE FROM a; END $$',
      ],
    );
    part(true, [pg], [r'DO $$ BEGIN DELETE FROM a; COMMIT; END $$']);
  });

  test('MySQL, the first word alone, however it is written', () {
    for (final word in [
      'select', 'show', 'with', 'values', 'insert', 'update', 'delete', //
      'replace', 'merge',
    ]) {
      final capital = word.toUpperCase();
      check(TransactionEffect.none, my, [
        word,
        '$capital 1',
        '\r\n\t $capital\n1',
        '$word(1)',
        '$word/* it */ 1',
      ]);
      check(TransactionEffect.unknown, my, [
        '${word}s 1',
        '${word}_it 1',
        '${word.substring(1)} 1',
        '${word.substring(0, word.length - 1)} 1',
      ]);
    }
  });

  test('MySQL, a script', () {
    check(TransactionEffect.none, my, isScript: true, [
      'UPDATE a SET b = 1; SELECT 1;',
      "UPDATE a SET b = '; commit'",
    ]);
    check(TransactionEffect.mayCommit, my, isScript: true, [
      'UPDATE a SET b = 1; CREATE TABLE a (id INT)',
    ]);
    check(TransactionEffect.mayReplace, my, isScript: true, [
      'CREATE TABLE a (id INT); START TRANSACTION',
      'CREATE TABLE a (id INT); CALL work()',
      'CALL work(); COMMIT',
      'ROLLBACK; SELECT 1',
    ]);
    check(TransactionEffect.unknown, my, isScript: true, [
      'UPDATE a SET b = 1; CALL work()',
      'SELECT 1; /*!40000 COMMIT */',
      r"SELECT 'it\'; COMMIT'",
      'SELECT 1 # it\n; COMMIT',
    ]);
  });

  group('the first end of a transaction', () {
    /// As `ROLLBACK first`, `end`, `end?` for one that is not certain.
    String? of(String sql, SqlDialect dialect, {bool isScript = true}) {
      final end = SqlEffect.firstEnd(sql, dialect, isScript: isScript);
      return end == null
          ? null
          : '${end.rollback ?? 'end'}${end.isCertain ? '' : '?'}'
                '${end.isFirst ? ' first' : ''}';
    }

    void check(Map<String, String?> texts, List<SqlDialect> dialects) {
      for (final dialect in dialects) {
        for (final MapEntry(key: sql, value: end) in texts.entries) {
          expect(of(sql, dialect), end, reason: '$dialect: $sql');
        }
      }
    }

    test('on every server', () {
      check({
        '': null,
        '-- ROLLBACK': null,
        'SELECT 1': null,
        "INSERT INTO a VALUES ('; ROLLBACK')": null,
        'SAVEPOINT a; ROLLBACK TO a; ROLLBACK WORK TO SAVEPOINT a': null,
        'ROLLBACK': 'ROLLBACK first',
        ' /* it */ rollback\nwork;': 'ROLLBACK WORK first',
        'SELECT 1; Rollback': 'ROLLBACK',
        'ROLLBACK TO a; ROLLBACK AND NO CHAIN': 'ROLLBACK AND NO CHAIN',
        'ROLLBACK AND CHAIN; COMMIT': 'ROLLBACK AND CHAIN first',
        'COMMIT; ROLLBACK': 'end first',
        'SELECT 1; END': 'end',
        // Nothing of a text goes into an error.
        "ROLLBACK 'secret' word": 'ROLLBACK first',
      }, SqlDialect.values);
    });

    test('of one statement only that counts', () {
      expect(of('SELECT 1; ROLLBACK', my, isScript: false), isNull);
      expect(of('ROLLBACK; x', my, isScript: false), 'ROLLBACK first');
    });

    test('where the text cannot be read to its end', () {
      check({
        'ROLLBACK /*! TO a */': 'ROLLBACK? first',
        'ROLLBACK; /*! x */': 'ROLLBACK? first',
        'ROLLBACK; SELECT 1 /*! x */': 'ROLLBACK first',
      }, SqlDialect.values);
    });

    test('PostgreSQL and SQLite', () {
      check(
        {
          'CREATE TABLE a (id INT); ROLLBACK': 'ROLLBACK',
          'BEGIN; ROLLBACK': 'ROLLBACK',
          'CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END': null,
        },
        [pg, SqlDialect.sqlite],
      );
      check(
        {
          'ABORT': 'ABORT first',
          "PREPARE TRANSACTION 'a'": 'end? first',
          r'DO $$ BEGIN ROLLBACK; END $$': null,
        },
        [pg],
      );
    });

    test('MySQL and MariaDB', () {
      check(
        {
          'START TRANSACTION': 'end first',
          'BEGIN': 'end first',
          'DROP TABLE a; ROLLBACK': 'end first',
          'CREATE TEMPORARY TABLE a (id INT)': 'end? first',
          'CREATE TEMPORARY TABLE a (id INT); ROLLBACK': 'ROLLBACK',
          'SET autocommit = 1': 'end? first',
          'CALL work()': 'end? first',
          // The body of what it makes, which does not run.
          'CREATE PROCEDURE a() BEGIN DELETE FROM b; ROLLBACK; END':
              'end? first',
          'BEGIN NOT ATOMIC DELETE FROM b; ROLLBACK; END': 'end? first',
        },
        [my, SqlDialect.mariadb],
      );
    });
  });

  test('a function of a schema is not the one of the server', () {
    for (final dialect in [pg, my]) {
      expect(SqlEffect.onlyReads('SELECT count(1)', dialect), isTrue);
      expect(SqlEffect.onlyReads('SELECT a.b, count(1)', dialect), isTrue);
      for (final sql in [
        'SELECT audit.count(1)',
        'SELECT audit. count(1)',
        'SELECT audit .count(1)',
        'SELECT audit /* it */ . /* it */ count (1)',
        'SELECT audit.\ncount(1)',
      ]) {
        expect(SqlEffect.onlyReads(sql, dialect), isFalse, reason: sql);
      }
    }
  });
}
