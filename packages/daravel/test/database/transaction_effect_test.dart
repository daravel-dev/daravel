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
      "SELECT E'\\''; COMMIT; --'",
      'COMMIT; BEGIN',
      'ROLLBACK; SELECT 1',
    ]);
    // Not read for certain.
    check(TransactionEffect.unknown, pg, isScript: true, [
      r"SELECT '\''; COMMIT; --'",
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
    // SQLite keeps the rows before the one that broke a rule.
    const fails = [
      'INSERT OR FAIL INTO a VALUES (1), (1)',
      'insert\n or  fail into a select b from c',
      'UPDATE OR FAIL a SET b = 1',
      'WITH c AS (SELECT 1) INSERT OR FAIL INTO a SELECT * FROM c',
    ];
    part(true, [sqlite], fails);
    part(false, [pg, my, mariadb], fails);
    part(
      false,
      [sqlite],
      [
        'INSERT OR ABORT INTO a VALUES (1), (1)',
        'INSERT OR ROLLBACK INTO a VALUES (1), (1)',
        'UPDATE a SET b = 1',
      ],
    );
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
      'SELECT 1 # it\n; COMMIT',
    ]);
    check(TransactionEffect.unknown, my, isScript: true, [
      'UPDATE a SET b = 1; CALL work()',
      'SELECT 1; /*!40000 COMMIT */',
      r"SELECT 'it\'; COMMIT'",
    ]);
  });

  group('the last end of a transaction', () {
    /// As `saved COMMIT`, `rolledBack ROLLBACK` or `unknown CALL`, and null when
    /// it has not ended. [isOpen] is what the server says of the state behind
    /// it, and [answers] behind each answer; without them only the text counts.
    String? of(
      String sql,
      SqlDialect dialect, {
      bool isScript = true,
      bool? isOpen,
      bool hasFailed = false,
      List<bool>? answers,
      BodyEnds? after,
    }) {
      final ends = after ?? BodyEnds(dialect)
        ..ran(
          sql,
          isScript: isScript,
          isOpen: isOpen,
          hasFailed: hasFailed,
          answers: answers,
        );
      final name = ends.reason?.split(' as SQL').first;
      return switch (ends.last) {
        BodyEnd.none => null,
        final how when name!.startsWith('a statement') => how.name,
        final how => '${how.name} $name',
      };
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
        'ROLLBACK': 'rolledBack ROLLBACK',
        ' /* it */ rollback\nwork;': 'rolledBack ROLLBACK WORK',
        'SELECT 1; Rollback': 'rolledBack ROLLBACK',
        'ROLLBACK TO a; ROLLBACK AND NO CHAIN':
            'rolledBack ROLLBACK AND NO CHAIN',
        'ROLLBACK; BEGIN; DELETE FROM a; COMMIT': 'saved COMMIT',
        'COMMIT; ROLLBACK': 'rolledBack ROLLBACK',
        'CREATE TEMPORARY TABLE a (event TEXT); ROLLBACK':
            'rolledBack ROLLBACK',
        // Nothing is open that it could save.
        'ROLLBACK; COMMIT': 'rolledBack ROLLBACK',
        'ROLLBACK AND CHAIN; COMMIT': 'saved COMMIT',
        // Nothing of a text goes into an error.
        "ROLLBACK 'secret' word": 'rolledBack ROLLBACK',
      }, SqlDialect.values);
    });

    test('of one statement only that counts', () {
      expect(of('SELECT 1; ROLLBACK', my, isScript: false), isNull);
      expect(of('ROLLBACK; x', my, isScript: false), 'rolledBack ROLLBACK');
    });

    test('PostgreSQL and SQLite', () {
      check(
        {
          'BEGIN; CREATE TABLE a (event TEXT)': null,
          'END': 'saved END',
          'ROLLBACK /*! TO a */': 'rolledBack ROLLBACK',
        },
        [pg, SqlDialect.sqlite],
      );
      check(
        {
          'ABORT': 'rolledBack ABORT',
          r'DO $$ BEGIN ROLLBACK; END $$': null,
          '/* a /* b */ */ ROLLBACK': 'rolledBack ROLLBACK',
          // What cannot be read, and looks as if it began another one.
          r"SELECT 'it\'s'; ROLLBACK; BEGIN": 'unknown',
          r"SELECT 'it\'s'; ROLLBACK TO a; SAVEPOINT b": null,
          r"SELECT 'it\'s a rollback; begin'": null,
        },
        [pg],
      );
      expect(of("PREPARE TRANSACTION 'a'", pg, isOpen: false), 'saved PREPARE');
      check(
        {
          'CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END': null,
          'CREATE TRIGGER a AFTER INSERT ON b BEGIN DELETE FROM c; END; '
                  'ROLLBACK':
              'rolledBack ROLLBACK',
          '/* a /* b */ ROLLBACK': 'rolledBack ROLLBACK',
          '\uFEFFROLLBACK': 'rolledBack ROLLBACK',
        },
        [SqlDialect.sqlite],
      );
    });

    test('MySQL and MariaDB', () {
      check(
        {
          'START TRANSACTION': 'saved START TRANSACTION',
          'DROP TABLE a': 'saved DROP',
          'DROP TABLE a; ROLLBACK': 'rolledBack ROLLBACK',
          // Nothing is open that it could commit.
          'ROLLBACK; DROP TABLE a': 'rolledBack ROLLBACK',
          'ROLLBACK; BEGIN; DROP TABLE a': 'saved DROP',
          'CALL work(); COMMIT': 'saved COMMIT',
          // The body of what it makes does not run.
          'CREATE DEFINER=a@b PROCEDURE a() BEGIN DELETE FROM b; ROLLBACK; END':
              'saved CREATE',
        },
        [my, SqlDialect.mariadb],
      );
    });

    test('that only the state tells', () {
      for (final MapEntry(key: sql, value: end) in {
        // Nothing here says that it ends anything.
        'SELECT 1': 'unknown',
        'CREATE TEMPORARY TABLE a (id INT)': 'saved CREATE',
        'SET autocommit = 1': 'saved SET',
        'CALL work()': 'unknown CALL',
        'BEGIN NOT ATOMIC ROLLBACK; END': 'unknown BEGIN',
        'BEGIN NOT ATOMIC COMMIT; END': 'saved BEGIN',
        'IF 1 THEN ROLLBACK; END IF': 'unknown IF',
        'ROLLBACK /*! TO a */': 'unknown',
        // What cannot be read has no word that rolls back, or has one.
        '/*!40101 SET NAMES utf8 */; COMMIT': 'saved',
        '/*!40101 SET NAMES utf8 */; ROLLBACK': 'unknown',
        'SELECT 5--1; ROLLBACK': 'unknown',
      }.entries) {
        for (final dialect in [my, SqlDialect.mariadb]) {
          expect(of(sql, dialect, isOpen: false), end, reason: sql);
          expect(of(sql, dialect, isOpen: true), isNull, reason: sql);
          expect(of(sql, dialect), isNull, reason: sql);
        }
      }
    });

    test('with the state behind each answer', () {
      for (final (sql, answers, end) in [
        ('CALL a(); COMMIT', [false, false], 'unknown CALL'),
        ('CALL a(); COMMIT', [true, false], 'saved COMMIT'),
        // The procedure gives two results before its own answer.
        ('CALL a(); COMMIT', [true, true, false, false], 'unknown CALL'),
        ('CALL a(); COMMIT', [true, true, true, false], 'saved COMMIT'),
        ('SELECT 1; CALL a(); BEGIN', [true, false, true], 'unknown CALL'),
        (
          'BEGIN NOT ATOMIC CALL a(); END; COMMIT',
          [true, false],
          'saved COMMIT',
        ),
        ('/*!50000 ROLLBACK */; BEGIN', [false, true], 'unknown'),
        ('/*!50000 ROLLBACK AND CHAIN */', [true], 'unknown'),
        ('/*!99999 ROLLBACK */; BEGIN', [true, true], null),
      ]) {
        expect(
          of(sql, my, isOpen: answers.last, answers: answers),
          end,
          reason: '$sql $answers',
        );
      }
    });

    test('of a script that failed on its way', () {
      for (final (sql, isOpen, end) in [
        ('SELECT 1; ROLLBACK', true, null),
        ('ROLLBACK; SELECT 1', true, null),
        ('ROLLBACK; SELECT 1', false, 'rolledBack ROLLBACK'),
        ('COMMIT; SELECT 1; SELECT 2', false, 'saved COMMIT'),
        ('COMMIT; BEGIN; ROLLBACK; SELECT 1', false, 'a script'),
        ('ROLLBACK; BEGIN; SELECT 1; COMMIT', true, 'a script'),
        ('COMMIT; BEGIN; SELECT 1', true, 'saved COMMIT'),
      ]) {
        for (final dialect in [pg, SqlDialect.sqlite]) {
          final ends = BodyEnds(dialect)
            ..ran(sql, isScript: true, isOpen: isOpen, hasFailed: true);
          if (end == 'a script') {
            expect(ends.last, BodyEnd.unknown, reason: sql);
            expect(ends.reason, contains('a script that failed'), reason: sql);
          } else {
            expect(
              of(sql, dialect, isOpen: isOpen, hasFailed: true),
              end,
              reason: sql,
            );
          }
        }
      }
    });

    test('of a script that may begin another where it cannot be read', () {
      const postgres = SqlDialect.postgres;
      for (final (sql, end) in [
        (r"ROLLBACK; SELECT '\'; BEGIN", 'rolledBack ROLLBACK'),
        (r"ABORT; SELECT '\'; start transaction", 'rolledBack ABORT'),
        (r"COMMIT; SELECT '\'; BEGIN", 'saved COMMIT'),
        // It cannot, so the ROLLBACK is none for the server.
        (r"ROLLBACK; SELECT '\'", null),
      ]) {
        expect(of(sql, postgres, isOpen: true), end, reason: sql);
      }
      final failed = BodyEnds(postgres)
        ..ran(
          r"ROLLBACK; SELECT '\'; BEGIN; SAVEPOINT s; SELECT 1/0",
          isScript: true,
          isOpen: true,
          isFailed: true,
          hasFailed: true,
        );
      expect(failed.last, BodyEnd.unknown);
      expect(failed.reason, contains('a script that failed'));
    });

    test(
      'of a ROLLBACK with a comment in a comment, where nothing is read',
      () {
        for (final behind in ['', '; BEGIN']) {
          final steps = SqlEffect.endSteps(
            "SELECT '\\'; ROLLBACK /* a /* b */ to */$behind",
            SqlDialect.postgres,
            isScript: true,
          );
          expect(steps.isRollbackTo(1), isFalse);
          expect(steps.mayReplace, behind.isNotEmpty);
        }
      },
    );

    test('of an end before text that cannot be read, or in it', () {
      for (final (sql, answers, end) in [
        // The statement before it is over, so that one was read.
        (
          'ROLLBACK; /*!50000 SELECT 1 */',
          [false, false],
          'rolledBack ROLLBACK',
        ),
        ('COMMIT; /*!50000 SELECT 1 */', [false, false], 'saved COMMIT'),
        // One is open before the ROLLBACK and behind it, and not the same.
        ('SELECT 1 /*!+ 0 */; ROLLBACK AND CHAIN', [true, true], 'unknown'),
        (
          'SELECT 1 /*!+ 0 */; ROLLBACK AND -- no\nCHAIN',
          [true, true],
          'unknown',
        ),
        (
          'SELECT 1 /*!+ 0 */; ROLLBACK /* ; */ AND CHAIN',
          [true, true],
          'unknown',
        ),
        // None is open, so nothing was begun there.
        (
          "COMMIT; SELECT 1 /*!+ 0 */; ROLLBACK; SELECT 'chain'",
          [false, false, false, false],
          'saved COMMIT',
        ),
      ]) {
        expect(
          of(sql, SqlDialect.mysql, isOpen: answers.last, answers: answers),
          end,
          reason: sql,
        );
      }
      expect(
        of(
          'SELECT 1 /*!+ 0 */; ROLLBACK AND CHAIN; SELECT * FROM nowhere',
          SqlDialect.mysql,
          isOpen: true,
          hasFailed: true,
          answers: [true, true],
        ),
        'unknown',
      );
      // PostgreSQL runs a script in a transaction, which a ROLLBACK undoes.
      const quote = r"SELECT '\'";
      expect(of('COMMIT; $quote; ROLLBACK', pg, isOpen: false), 'unknown');
      final failed = BodyEnds(pg)
        ..ran('COMMIT', isScript: false, isOpen: false)
        ..ran(
          '$quote; BEGIN; INSERT INTO t VALUES (1); ROLLBACK; BEGIN; '
          'SAVEPOINT s; SELECT 1/0',
          isScript: true,
          isOpen: true,
          isFailed: true,
          hasFailed: true,
        );
      expect(failed.last, BodyEnd.unknown);
    });

    test('a comment behind the last statement has an answer of MySQL', () {
      for (final (sql, isOne) in [
        ('ROLLBACK; -- the last', true),
        ('ROLLBACK; /* the last */ ;', true),
        ('ROLLBACK;', false),
        ('ROLLBACK; ', false),
        ('ROLLBACK -- the last', false),
      ]) {
        for (final dialect in SqlDialect.values) {
          expect(
            SqlEffect.endSteps(sql, dialect, isScript: true).all.length,
            isOne && dialect.isMySqlFamily ? 2 : 1,
            reason: '$dialect: $sql',
          );
        }
      }
    });

    test('of such a script behind a ROLLBACK', () {
      for (final (sql, end) in [
        // It may have failed before the BEGIN, and then the ROLLBACK stands.
        ('SELECT x; BEGIN; COMMIT; SELECT 1', BodyEnd.unknown),
        ('BEGIN; COMMIT; garbage', BodyEnd.unknown),
        ('SELECT x; SELECT 1', BodyEnd.rolledBack),
      ]) {
        for (final dialect in [pg, SqlDialect.sqlite]) {
          final ends = BodyEnds(dialect)
            ..ran('ROLLBACK', isScript: false, isOpen: false)
            ..ran(sql, isScript: true, isOpen: false, hasFailed: true);
          expect(ends.last, end, reason: '$dialect: $sql');
        }
      }
    });

    test('knows a name from the begin of a body', () {
      check(
        {
          for (final made in [
            'TRIGGER a AFTER INSERT ON begin EXECUTE FUNCTION b()',
            'TRIGGER begin AFTER INSERT ON a EXECUTE FUNCTION b()',
            r'FUNCTION a(begin int) RETURNS int AS $$ SELECT 1 $$',
            'FUNCTION a() RETURNS int BEGIN ATOMIC END',
            'FUNCTION a(begin int) RETURNS int BEGIN ATOMIC SELECT 1; END',
          ])
            'CREATE $made; ROLLBACK; BEGIN': 'rolledBack ROLLBACK',
        },
        [pg],
      );
      const again = 'ROLLBACK; BEGIN';
      check(
        {
          for (final made in [
            'TRIGGER a BEFORE INSERT ON begin FOR EACH ROW SET NEW.b = 1',
            'TRIGGER a BEFORE INSERT ON b FOR EACH ROW FOLLOWS begin '
                'SET NEW.b = IF(NEW.b > 1, 1, 2)',
            'PROCEDURE a(begin INT, end INT) SELECT begin, end',
            'PROCEDURE a() BEGIN END',
            "FUNCTION a() RETURNS SET('a') CHARACTER SET utf8mb4 BEGIN "
                "RETURN ''; END",
            'PROCEDURE IF NOT EXISTS a() a: BEGIN b: LOOP LEAVE b; END LOOP; '
                'END a',
            'DEFINER=`a`@`b` FUNCTION a() RETURNS INT RETURN IF(1, 2, 3)',
            'PROCEDURE a() BEGIN SELECT begin, end FROM b ORDER BY end; END',
            'PROCEDURE a() BEGIN SET @begin := 1; ROLLBACK; END',
          ])
            'CREATE $made; $again': 'rolledBack ROLLBACK',
        },
        [my, SqlDialect.mariadb],
      );
      // It is not known which END is the last.
      expect(
        of('CREATE PROCEDURE a() BEGIN x; END; ROLLBACK; END; COMMIT', my),
        'saved COMMIT',
      );
    });

    test('is none while the first is open, whatever a text looks like', () {
      const looks = 'SELECT 1; ROLLBACK';
      expect(of(looks, SqlDialect.sqlite, isOpen: true), isNull);
      expect(of(looks, SqlDialect.sqlite, isOpen: false), isNotNull);
      // With one that begins another nobody can tell.
      expect(of('$looks; BEGIN', SqlDialect.sqlite, isOpen: true), isNotNull);
      // Only a line feed ends the comment, but on PostgreSQL.
      for (final dialect in SqlDialect.values) {
        expect(
          of('-- x\rROLLBACK', dialect),
          dialect == pg ? 'rolledBack ROLLBACK' : isNull,
        );
      }
    });

    test('that an error leaves in doubt, until an answer', () {
      BodyEnds failed(String sql, [List<bool> answers = const []]) =>
          BodyEnds(my)..ran(
            sql,
            isScript: true,
            isOpen: null,
            hasFailed: true,
            answers: answers,
          );
      final open = failed('CALL a()');
      expect((open.last, open.isInDoubt), (BodyEnd.none, true));
      open.answered(isOpen: true);
      expect((open.last, open.isInDoubt), (BodyEnd.none, false));

      expect(
        (failed('CALL a()')..answered(isOpen: false)).last,
        BodyEnd.unknown,
      );
      expect((failed('CALL a()')..giveUp()).last, BodyEnd.unknown);
      expect(of('COMMIT', my, after: failed('CALL a()')), 'unknown CALL');
      expect(of('BEGIN', my, after: failed('CALL a()')), 'unknown CALL');

      // It commits before it fails: nothing to ask, either way.
      final create = failed('CREATE TABLE a (id INT)');
      expect((create.last, create.isInDoubt), (BodyEnd.none, false));
      expect(create.hasDoubt, isTrue);
      expect((create..answered(isOpen: false)).last, BodyEnd.saved);
      expect(create.hasDoubt, isFalse);

      // But after an end that lost something it makes the difference.
      final lost = BodyEnds(my)
        ..ran('ROLLBACK', isScript: false, isOpen: false)
        ..ran('BEGIN', isScript: false, isOpen: true)
        ..ran(
          'CREATE TABLE a (id INT)',
          isScript: false,
          isOpen: null,
          hasFailed: true,
          answers: const [],
        );
      expect((lost.last, lost.isInDoubt), (BodyEnd.rolledBack, true));
      expect((lost..answered(isOpen: false)).last, BodyEnd.saved);

      // Without an answer nobody can say it.
      expect(
        (BodyEnds(my)
              ..ran('ROLLBACK AND CHAIN', isScript: false, isOpen: true)
              ..ran(
                'CREATE TEMPORARY TABLE a (b)',
                isScript: false,
                isOpen: null,
                hasFailed: true,
                answers: const [],
              )
              ..giveUp())
            .last,
        BodyEnd.unknown,
      );
      // The next error may have ended it as well.
      final twice = failed('CREATE TABLE a (id INT)')
        ..ran('SELECT x', isScript: false, isOpen: false, hasFailed: true);
      expect((twice.last, twice.hasDoubt), (BodyEnd.unknown, false));
      expect((twice..answered(isOpen: false)).last, BodyEnd.unknown);

      // The server has told how far it came.
      expect(failed('SELECT 1; SELECT x; ROLLBACK', [true]).isInDoubt, isFalse);
      expect(
        failed('ROLLBACK; SELECT x; COMMIT', [false]).last,
        BodyEnd.rolledBack,
      );
    });
  });

  test('a letter keeps its length in lower case', () {
    // Places in the text in lower case are used for the text itself.
    for (var code = 0; code <= 0x10ffff; code++) {
      if (code < 0xd800 || code > 0xdfff) {
        final letter = String.fromCharCode(code);
        if (letter.toLowerCase().length != letter.length) {
          fail('U+${code.toRadixString(16)}');
        }
      }
    }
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
