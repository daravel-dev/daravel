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
    check(TransactionEffect.none, pg, ['/* /* */ */ SELECT 1']);
    check(TransactionEffect.rollsBack, pg, ['/* /* */ */ ROLLBACK']);
    check(TransactionEffect.unknown, pg, ['/* /* */ SELECT 1']);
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

  group('the last end of a transaction', () {
    /// As `saved COMMIT`, `lost ROLLBACK`, `unknown CALL`, and with a `?` when
    /// it is not certain that it ended.
    String? of(
      String sql,
      SqlDialect dialect, {
      bool isScript = true,
      bool isOpen = true,
    }) {
      final (:end, isOpen: _) = SqlEffect.lastEnd(
        sql,
        dialect,
        isScript: isScript,
        isOpen: isOpen,
      );
      if (end == null) {
        return null;
      }
      final what = switch (end.hasSaved) {
        true => 'saved',
        false => 'lost',
        null => 'unknown',
      };
      return '$what${end.name == null ? '' : ' ${end.name}'}'
          '${end.isCertain ? '' : '?'}';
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
        'ROLLBACK': 'lost ROLLBACK',
        ' /* it */ rollback\nwork;': 'lost ROLLBACK WORK',
        'SELECT 1; Rollback': 'lost ROLLBACK',
        'ROLLBACK TO a; ROLLBACK AND NO CHAIN': 'lost ROLLBACK AND NO CHAIN',
        'ROLLBACK; BEGIN; DELETE FROM a; COMMIT': 'saved COMMIT',
        'COMMIT; ROLLBACK': 'lost ROLLBACK',
        'CREATE TEMPORARY TABLE a (event TEXT); ROLLBACK': 'lost ROLLBACK',
        // Nothing of a text goes into an error.
        "ROLLBACK 'secret' word": 'lost ROLLBACK',
      }, SqlDialect.values);
    });

    test('of one statement only that counts', () {
      expect(of('SELECT 1; ROLLBACK', my, isScript: false), isNull);
      expect(of('ROLLBACK; x', my, isScript: false), 'lost ROLLBACK');
    });

    test('PostgreSQL and SQLite', () {
      check(
        {
          'BEGIN; CREATE TABLE a (event TEXT)': null,
          'ROLLBACK /*! TO a */': 'lost ROLLBACK',
          'CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END': null,
          'CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END; '
                  'ROLLBACK':
              'lost ROLLBACK',
        },
        [pg, SqlDialect.sqlite],
      );
      check(
        {
          'ABORT': 'lost ABORT',
          "PREPARE TRANSACTION 'a'": 'saved PREPARE?',
          r'DO $$ BEGIN ROLLBACK; END $$': null,
          '/* a /* b */ */ ROLLBACK': 'lost ROLLBACK',
          '/* a /* b */ ROLLBACK': 'unknown?',
        },
        [pg],
      );
      check({'/* a /* b */ ROLLBACK': 'lost ROLLBACK'}, [SqlDialect.sqlite]);
    });

    test('MySQL and MariaDB', () {
      check(
        {
          'START TRANSACTION': 'saved START TRANSACTION',
          'DROP TABLE a': 'saved DROP',
          'DROP TABLE a; ROLLBACK': 'lost ROLLBACK',
          // Nothing is open that it could commit.
          'ROLLBACK; DROP TABLE a': 'lost ROLLBACK',
          'ROLLBACK; BEGIN; DROP TABLE a': 'saved DROP',
          'CREATE TEMPORARY TABLE a (id INT)': 'saved CREATE?',
          'SET autocommit = 1': 'saved SET?',
          'CALL work()': 'unknown CALL?',
          'CALL work(); COMMIT': 'saved COMMIT',
          // The body of what it makes, which does not run.
          'CREATE DEFINER=a@b PROCEDURE a() BEGIN DELETE FROM b; ROLLBACK; END':
              'saved?',
          'ROLLBACK /*! TO a */': 'lost ROLLBACK?',
          // What cannot be read has no word that rolls back, or has one.
          '/*!40101 SET NAMES utf8 */; COMMIT': 'saved?',
          '/*!40101 SET NAMES utf8 */; ROLLBACK': 'unknown?',
          'COMMIT; /*!40101 SET NAMES utf8 */': 'saved COMMIT?',
          'COMMIT; /*!40101 BEGIN */; ROLLBACK': 'unknown',
        },
        [my, SqlDialect.mariadb],
      );
      expect(of('START TRANSACTION', my, isOpen: false), isNull);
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
