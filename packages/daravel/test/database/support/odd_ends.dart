import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Bodies of `DB.transaction` that end it with SQL of their own, or only look
/// as if they did: comments, quotes, scripts that fail on their way, `CREATE`s,
/// procedures. Each text of [_everywhere] and its like alone, as a script, as
/// one statement and in a `DB.transaction` within, and then two or three drawn
/// at random. How the call ended, the rows, the callbacks and how often the
/// body ran must be what [_Model] says.
///
/// Beside each text stands what it does, written by hand and not read out of
/// it, so that a mistake in the reader of the package is not in both. That the
/// rows are right shows that the hand wrote what the server does.
///
/// The same seeds each time. `DARAVEL_ODD_ENDS_SECONDS` draws others for that
/// long, `DARAVEL_ODD_ENDS_SEED` is the first of them, else one at random.
///
/// The names in [open] begin with `SQLite`, `PostgreSQL` or `MySQL`.
void oddEnds(Map<String, DatabaseManager Function()> open) {
  final environment = Platform.environment;
  final seconds = int.tryParse(environment['DARAVEL_ODD_ENDS_SECONDS'] ?? '');
  final first = int.tryParse(environment['DARAVEL_ODD_ENDS_SEED'] ?? '');
  final from = first ?? (seconds != null ? Random().nextInt(1 << 30) : 0);

  for (final MapEntry(key: name, value: make) in open.entries) {
    group('odd ends of a transaction, $name:', () {
      // Runs beside this one use the same database.
      final table = 'odd_ends_${pid}_${Random().nextInt(1 << 30)}';
      late DatabaseManager db;
      late _Server server;
      late List<_Text> texts;

      setUpAll(() async {
        db = make();
        server = await _serverOf(db, name);
        texts = _textsOf(server);
        for (final sql in _made(server)) {
          await db.unprepared(sql.replaceAll('{t}', table));
        }
      });
      tearDownAll(() async {
        for (final sql in _unmade(server)) {
          await db.unprepared(sql.replaceAll('{t}', table));
        }
        await db.closeAll();
      });

      test('each alone', () async {
        final faults = <String>[];
        final outcomes = <String, int>{};
        for (final text in texts) {
          for (final body in [
            _Body([(text, true)]),
            if (text.isOne) _Body([(text, false)]),
            _Body([(text, true)], isNested: true),
          ]) {
            if (await body.fault(db, table, server, outcomes)
                case final fault?) {
              faults.add(fault);
            }
          }
        }
        for (final all in _inARow(server)) {
          final body = _Body([
            for (final MapEntry(key: sql, value: acts) in all.entries)
              (_Text(sql, acts), true),
          ]);
          if (await body.fault(db, table, server, outcomes) case final fault?) {
            faults.add(fault);
          }
        }
        expect(faults, isEmpty, reason: '\n${faults.join('\n\n')}');
        expect(outcomes['done'], greaterThan(20), reason: '$outcomes');
        expect(outcomes['error'], greaterThan(50), reason: '$outcomes');
      }, timeout: const Timeout(Duration(minutes: 2)));

      test('some at random', () async {
        final faults = <String>[];
        final outcomes = <String, int>{};
        final watch = Stopwatch()..start();
        for (
          var seed = from;
          faults.length < 5 &&
              (seconds == null
                  ? seed < from + 300
                  : watch.elapsed.inSeconds < seconds);
          seed++
        ) {
          final body = _Body.drawn(Random(seed), texts);
          if (await body.fault(db, table, server, outcomes) case final fault?) {
            faults.add('DARAVEL_ODD_ENDS_SEED=$seed $fault');
          }
        }
        if (seconds != null) {
          print('$name: $outcomes');
        }
        expect(faults, isEmpty, reason: '\n${faults.join('\n\n')}');
        expect(outcomes['done'], greaterThan(20), reason: '$outcomes');
        expect(outcomes['error'], greaterThan(50), reason: '$outcomes');
      }, timeout: Timeout(Duration(seconds: (seconds ?? 0) * 2 + 120)));
    });
  }
}

/// Bodies whose fault takes more than one text: one fails, and the next goes on
/// where it left off.
List<Map<String, String>> _inARow(_Server server) => [
  // Two that fail, and nobody can tell whether either came to its COMMIT.
  if (!server.tellsEach)
    {
      '{m}; ROLLBACK; BEGIN; {m}': 'w r b w',
      'COMMIT; BEGIN; {m}; SELECT * FROM nowhere': 'c b w !',
      'COMMIT; BEGIN; {m}; {m}; SELECT * FROM nowhere': 'c b w w !',
    },
  if (server.isPostgres)
    {
      r"COMMIT; SELECT $A$x$A$, $a$y$a$; BEGIN; {m}; ROLLBACK; BEGIN; "
              'SAVEPOINT s; SELECT * FROM nowhere':
          'c . b w r b s !',
      'ROLLBACK TO s': 't',
    },
  if (server.isMySqlFamily) ...[
    {
      'SELECT 1 /*! + 0 */; {m}; ROLLBACK AND CHAIN; SELECT * FROM nowhere':
          '. w hR !',
      'SELECT 1': '.',
    },
    {
      '{m}; COMMIT; BEGIN; {m}': 'w c b w',
      'SELECT 1 /*! + 0 */; ROLLBACK AND CHAIN; SELECT * FROM nowhere':
          '. hR !',
      '{m}; COMMIT': 'w c',
    },
  ],
];

/// What answers, and through which client.
enum _Server {
  sqlite,
  postgres,

  /// PostgreSQL through the `postgres` package, which does not tell how far a
  /// script came that failed.
  postgresPackage,
  mysql,
  mariadb;

  bool get isPostgres => this == postgres || this == postgresPackage;
  bool get isMySqlFamily => this == mysql || this == mariadb;

  /// Whether the client learns the state behind each statement of a script.
  bool get tellsEach => this != sqlite && this != postgresPackage;
}

Future<_Server> _serverOf(DatabaseManager db, String name) async {
  if (name.startsWith('MySQL')) {
    final [{'v': version}] = await db.select('SELECT VERSION() AS v');
    return '$version'.contains('MariaDB') ? _Server.mariadb : _Server.mysql;
  }
  return name.startsWith('SQLite')
      ? _Server.sqlite
      : name.contains('package')
      ? _Server.postgresPackage
      : _Server.postgres;
}

/// One thing a server does.
enum _Act {
  /// A statement that ends nothing.
  runs('.'),

  /// Writes the next row.
  writes('w'),

  /// Is refused.
  fails('!'),

  /// `COMMIT`, and the same `AND CHAIN`.
  commits('c'),
  commitsAndBegins('C'),

  /// `ROLLBACK`, and the same `AND CHAIN`.
  rollsBack('r'),
  rollsBackAndBegins('R'),
  begins('b'),

  /// `SAVEPOINT`, `ROLLBACK TO` and `RELEASE`, always of the newest.
  saves('s'),
  goesBack('t'),
  releases('l'),

  /// MySQL and MariaDB: a `CREATE` and the like, at which they commit.
  changesSchema('d'),

  /// A `COMMIT` or `ROLLBACK` that a procedure does, or a text that the client
  /// does not read. Nobody tells it which of them it was, or, with nothing open,
  /// that there was one.
  hiddenCommit('hc'),
  hiddenRollback('hr'),
  hiddenRollbackAndBegin('hR'),

  /// SQLite: is refused, and what is open is rolled back with it.
  failsAndRollsBack('f'),

  /// PostgreSQL: a text with a `ROLLBACK` that is none, which a client cannot
  /// know that hears no tags. With nothing open it cannot say how it ended.
  seemsToRollBack('?'),

  /// PostgreSQL: a procedure that ends the transaction it runs in, which is
  /// refused where the caller has begun it.
  endsWithin('p');

  const _Act(this.sign);
  final String sign;

  static final Map<String, _Act> of = {for (final act in values) act.sign: act};
}

/// A text of a body, and what it does.
final class _Text {
  _Text(this.sql, String acts)
    : acts = [for (final sign in acts.split(' ')) _Act.of[sign]!];

  /// `{m}` writes a row; `{t}` is the name of the table.
  final String sql;
  final List<_Act> acts;

  /// Whether it can go through `DB.statement`.
  bool get isOne => acts.length == 1 && !sql.contains(';');

  @override
  String toString() =>
      '<${sql.replaceAll('\n', r'\n').replaceAll('\r', r'\r')}> '
      '${acts.map((act) => act.sign).join(' ')}';
}

const _write = '{m}';

/// The same on every server.
const _everywhere = {
  _write: 'w',
  'SELECT 1': '.',
  'ROLLBACK': 'r',
  'COMMIT': 'c',
  'rollback;': 'r',
  '{m}; ROLLBACK': 'w r',
  '{m}; ROLLBACK; BEGIN; {m}': 'w r b w',
  'COMMIT; BEGIN; {m}; ROLLBACK': 'c b w r',
  'COMMIT; {m}': 'c w',
  '{m}; COMMIT; BEGIN; {m}': 'w c b w',
  'COMMIT; ROLLBACK': 'c r',
  'ROLLBACK; COMMIT': 'r c',
  'ROLLBACK; BEGIN; {m}; COMMIT': 'r b w c',
  'COMMIT; BEGIN; {m}; COMMIT': 'c b w c',
  'BEGIN; {m}': 'b w',
  'BEGIN': 'b',
  // Quotes and comments.
  "SELECT '; COMMIT'; ROLLBACK": '. r',
  "SELECT 'it''s'; ROLLBACK": '. r',
  '-- x\r\nROLLBACK': 'r',
  '/* ; */ROLLBACK/* */': 'r',
  'SELECT 1 -- ;\n; ROLLBACK': '. r',
  'SELECT 1 AS "rollback"; ROLLBACK': '. r',
  'SELECT 1 AS "a;b"; ROLLBACK': '. r',
  "SELECT 1 AS \"it's\"; ROLLBACK; SELECT 1 AS \"it's\"": '. r .',
  'SELECT 1;ROLLBACK;SELECT 2': '. r .',
  'WITH x AS (SELECT 1) SELECT * FROM x; ROLLBACK': '. r',
  'UPDATE {t} SET n = n; ROLLBACK': '. r',
  '{m}; ROLLBACK -- open': 'w r',
  // Its small letter is two in some languages.
  "SELECT 'İİİİİİİİİİİİ'; ROLLBACK": '. r',
  "SELECT 'İstanbul, IĞDIR, ışık'; {m}": '. w',
  // Two backslashes are the same to all of them.
  r"SELECT '\\'; ROLLBACK": '. r',
  r"SELECT 'C:\\', '; ROLLBACK; BEGIN;'; {m}": '. w',
  // A name knows no backslash; a comment may stand in any place.
  'SAVEPOINT s; {m}; ROLLBACK /* x */ TO s; {m}': 's w t w',
  'SAVEPOINT s; {m}; ROLLBACK -- x\n TO s; {m}': 's w t w',
  // Savepoints of its own.
  'SAVEPOINT s; {m}; ROLLBACK TO s; {m}': 's w t w',
  'SAVEPOINT s; {m}; RELEASE SAVEPOINT s': 's w l',
  // Scripts that fail on their way.
  'INSERT INTO {t} VALUES (0)': '!',
  'SELECT * FROM nowhere; ROLLBACK': '! r',
  'COMMIT; SELECT * FROM nowhere': 'c !',
  'ROLLBACK; SELECT * FROM nowhere': 'r !',
  '{m}; COMMIT; SELECT * FROM nowhere; ROLLBACK': 'w c ! r',
  'COMMIT; BEGIN; {m}; SELECT * FROM nowhere': 'c b w !',
  'ROLLBACK; BEGIN; {m}; SELECT * FROM nowhere': 'r b w !',
  'ROLLBACK; BEGIN; SELECT * FROM nowhere; COMMIT': 'r b ! c',
  'SELECT * FROM nowhere; BEGIN; COMMIT; SELECT 1': '! b c .',
  'COMMIT; {m}; SELECT * FROM nowhere': 'c w !',
  'garbage': '!',
};

/// PostgreSQL and SQLite.
const _standard = {
  'END': 'c',
  '{m}; END; BEGIN; {m}': 'w c b w',
  'END TRANSACTION': 'c',
  '{m};;; rollback ;;': 'w r',
  'COMMIT TRANSACTION': 'c',
  'ROLLBACK TRANSACTION': 'r',
  'SELECT CASE WHEN 1=1 THEN 2 END; ROLLBACK': '. r',
  'SAVEPOINT s; ROLLBACK TRANSACTION TO SAVEPOINT s; {m}': 's t w',
  'SELECT 5--1; ROLLBACK\n': '.',
  'CREATE TABLE IF NOT EXISTS {t}_x (n INT); {m}': '. w',
  'CREATE TABLE IF NOT EXISTS {t}_x (n INT); {m}; ROLLBACK': '. w r',
  '\u00a0ROLLBACK': '!',
};

const _postgres = {
  // It reads the whole script before it runs any of it.
  '{m}; ROLLBACK; garbage': '!',
  'COMMIT; garbage': '!',
  '\uFEFFROLLBACK': '!',
  '-- x\rROLLBACK': 'r',
  'SELECT 1 /* /* */; ROLLBACK': '!',
  'SELECT 1 /* /* */; ROLLBACK; /* */ */': '.',
  'ABORT': 'r',
  '{m}; ABORT; BEGIN; {m}': 'w r b w',
  'SAVEPOINT s; ABORT; {m}': 's r w',
  r'SELECT $$; COMMIT $$; ROLLBACK': '. r',
  r'SELECT $a$ $$ $a$; ROLLBACK': '. r',
  r"SELECT U&'\0061'; ROLLBACK": '. r',
  r'SELECT 1 AS a$b$; ROLLBACK; SELECT 2 AS c$b$': '. r .',
  "SELECT E'a'\n'\\'; ROLLBACK; --'": '?',
  'SELECT 1 AS \u00e9rollback; ROLLBACK': '. r',
  r'DO $$ BEGIN PERFORM 1; END $$; ROLLBACK': '. r',
  r'DO $$ BEGIN ROLLBACK; END $$': 'p',
  // Which the client does not read.
  "SELECT '\\'; ROLLBACK; -- '": '. r',
  "SELECT 'a'\n'\\'; ROLLBACK; --'": '. r',
  r"SELECT '\'; ROLLBACK /* a /* b */ to */": '. r',
  r"SELECT '\'; ROLLBACK /* a /* b */ to */; BEGIN; {m}": '. r b w',
  r"COMMIT; {m}; SELECT '\'; ROLLBACK": 'c w . r',
  r"COMMIT; SELECT '\'; BEGIN; {m}; ROLLBACK": 'c . b w r',
  // It begins another where the client does not read any more.
  r"ROLLBACK; SELECT '\'; BEGIN; {m}": 'r . b w',
  r"{m}; ABORT; SELECT '\'; START TRANSACTION; {m}": 'w r . b w',
  r"COMMIT; SELECT '\'; BEGIN; {m}": 'c . b w',
  // Which it does, for a backslash in these is always one.
  r"SELECT E'\'; COMMIT; --'; ROLLBACK": '. r',
  r"SELECT E'\\'; {m}; COMMIT": '. w c',
  r"SELECT e'\\\'; ROLLBACK; BEGIN; '; {m}": '. w',
  r"SELECT E'it''s \''; ROLLBACK": '. r',
  r"SAVEPOINT s; SELECT E'\\'; {m}; ROLLBACK /* x */ TO s": 's . w t',
  r"SAVEPOINT s; SELECT '\'; {m}; ROLLBACK /* x */ TO s; -- '": 's . w t',
  r'SELECT 1 AS "a\"; ROLLBACK': '. r',
  // One statement, whose own do not run.
  'DROP RULE IF EXISTS r ON {t}_y; CREATE OR REPLACE RULE r AS '
          'ON DELETE TO {t}_y DO ALSO (SELECT 1; SELECT 2;); {m}; COMMIT':
      '. . w c',
  'SAVEPOINT s; CREATE OR REPLACE RULE r AS ON DELETE TO {t}_y DO ALSO '
          '(SELECT 1; SELECT 2); ROLLBACK TO s; COMMIT AND CHAIN; {m}':
      's . t C w',
  'CALL {t}_commit()': 'p',
  '{m}; CALL {t}_rollback()': 'w p',
  'COMMIT; CALL {t}_rollback()': 'c p',
  'CREATE OR REPLACE FUNCTION {t}_f() RETURNS int LANGUAGE sql '
          'BEGIN ATOMIC SELECT 1; END; ROLLBACK':
      '. r',
  'CREATE OR REPLACE FUNCTION {t}_f() RETURNS int LANGUAGE sql '
          'BEGIN ATOMIC SELECT 1; SELECT 2; END; COMMIT; BEGIN; {m}; ROLLBACK':
      '. c b w r',
  'COMMIT AND CHAIN': 'C',
  'COMMIT AND CHAIN; {m}': 'C w',
  'COMMIT AND NO CHAIN': 'c',
  'ROLLBACK AND CHAIN': 'R',
  'ROLLBACK AND CHAIN; {m}': 'R w',
  'SELECT 1/0': '!',
  '{m}; SELECT 1/0; COMMIT': 'w ! c',
  "SELECT 'İİİİİİİİİİİİ'; SELECT '\\'": '. .',
  // A name, and not the body of what is made.
  'CREATE OR REPLACE FUNCTION {t}_g(begin int) RETURNS int LANGUAGE sql '
          r'AS $$ SELECT begin $$; ROLLBACK; BEGIN; {m}':
      '. r b w',
  'CREATE OR REPLACE FUNCTION {t}_g(begin int) RETURNS int LANGUAGE sql '
          r'AS $$ SELECT begin $$; COMMIT':
      '. c',
  'CREATE OR REPLACE FUNCTION {t}_g(begin int) RETURNS int LANGUAGE sql '
          'BEGIN ATOMIC SELECT 1; SELECT begin; END; {m}':
      '. w',
  'DROP TRIGGER IF EXISTS begin ON {t}_y; CREATE TRIGGER begin AFTER INSERT '
          'ON {t}_y EXECUTE FUNCTION {t}_h(); ROLLBACK; BEGIN; {m}':
      '. . r b w',
  'CREATE OR REPLACE PROCEDURE {t}_p() LANGUAGE plpgsql AS '
          r'$$ BEGIN ROLLBACK; END $$; {m}; COMMIT':
      '. w c',
  'COMMIT; BEGIN; {m}; COMMIT; {m}; SELECT 1/0': 'c b w c w !',
};

const _sqlite = {
  "SELECT '\\'; ROLLBACK; -- '": '. r',
  // No backslash escapes there.
  r"SELECT 'C:\', '; ROLLBACK; BEGIN; '; {m}": '. w',
  r"SELECT 'C:\'; {m}; ROLLBACK": '. w r',
  r'SELECT 1 AS "a\"; ROLLBACK': '. r',
  // Values that nobody has bound.
  r'COMMIT; SELECT $x; BEGIN; {m}; ROLLBACK': 'c . b w r',
  r'SELECT $a, @rollback, :d, ?5; {m}; COMMIT': '. w c',
  r'SELECT :rollback; {m}': '. w',
  '{m}; SELECT 1 /* ; ROLLBACK': 'w .',
  '{m}; ROLLBACK; garbage': 'w r !',
  'COMMIT; garbage': 'c !',
  '\uFEFFROLLBACK': 'r',
  // Only a line feed ends the comment.
  '{m}; -- x\rROLLBACK': 'w',
  'SELECT 1 /* /* */; ROLLBACK': '. r',
  'ROLLBACK /* open': 'r',
  'INSERT OR ROLLBACK INTO {t} VALUES (0)': 'f',
  '{m}; INSERT OR ROLLBACK INTO {t} VALUES (0)': 'w f',
  'COMMIT; BEGIN; {m}; INSERT OR ROLLBACK INTO {t} VALUES (0)': 'c b w f',
  'DELETE FROM {t}_boom': 'f',
  '{m}; DELETE FROM {t}_boom': 'w f',
  'SELECT [a;b] FROM (SELECT 1 AS [a;b]); ROLLBACK': '. r',
  "SELECT 1 AS [it's]; ROLLBACK; SELECT 1 AS [it's]": '. r .',
  "SELECT 1 AS [it's]; {m}; SELECT 1 AS [it's]": '. w .',
  "SELECT 1 AS [it's]; ROLLBACK; BEGIN; {m}; SELECT 1 AS [it's]": '. r b w .',
  'SELECT 1 AS [; ROLLBACK; BEGIN; ]': '.',
  'SELECT 1 AS [a"b]; {m}; COMMIT': '. w c',
  'SELECT [begin] FROM (SELECT 1 AS [begin]); {m}': '. w',
  'SELECT 1 AS [a]]; ROLLBACK': '!',
  'SELECT 1 AS [open; ROLLBACK': '!',
  "SELECT 'İİİİİİİİİİİİ'; SELECT '\\'": '. .',
  'CREATE TRIGGER IF NOT EXISTS [{t} begin] AFTER INSERT ON [{t}_y] '
          'WHEN new.[n] > 5 BEGIN UPDATE {t}_y SET n = 5; END; {m}; COMMIT':
      '. w c',
  'SELECT 1 AS `x;y`; ROLLBACK': '. r',
  'EXPLAIN ROLLBACK': '.',
  'EXPLAIN COMMIT': '.',
  'COMMIT TRANSACTION; BEGIN IMMEDIATE; {m}': 'c b w',
  'CREATE TRIGGER IF NOT EXISTS {t}_a AFTER DELETE ON {t}_y '
          'BEGIN SELECT CASE WHEN 1 THEN 1 END; SELECT 2; END; ROLLBACK':
      '. r',
  'CREATE TEMP TRIGGER IF NOT EXISTS {t}_b AFTER DELETE ON {t}_y '
          'BEGIN SELECT 1; END; {m}':
      '. w',
  // There a savepoint begins a transaction where none is open.
  'COMMIT; SAVEPOINT a; {m}': 'c s w',
  'COMMIT; SAVEPOINT a; {m}; RELEASE a': 'c s w l',
  'COMMIT; SAVEPOINT a; {m}; ROLLBACK TO a; RELEASE a': 'c s w t l',
  'COMMIT; SAVEPOINT a; {m}; ROLLBACK': 'c s w r',
  'ROLLBACK; SAVEPOINT a; {m}; RELEASE a': 'r s w l',
  'ROLLBACK; SAVEPOINT a; {m}; ROLLBACK TO a; RELEASE a': 'r s w t l',
  'ROLLBACK; SAVEPOINT a; SAVEPOINT b; {m}; RELEASE b': 'r s s w l',
  'ROLLBACK; SAVEPOINT a; SAVEPOINT b; {m}; RELEASE b; RELEASE a':
      'r s s w l l',
  // Its RELEASE saves also where another begins at once.
  'ROLLBACK; SAVEPOINT a; {m}; RELEASE a; BEGIN; {m}': 'r s w l b w',
  'ROLLBACK; SAVEPOINT a; {m}; RELEASE A; SAVEPOINT b; {m}': 'r s w l s w',
  'ROLLBACK; SAVEPOINT "a"; {m}; RELEASE a; SAVEPOINT [b]; {m}': 'r s w l s w',
  "ROLLBACK; SAVEPOINT 'a'; {m}; RELEASE SAVEPOINT `a`; BEGIN; {m}":
      'r s w l b w',
  // Which names are the same.
  'SAVEPOINT s; {m}; RELEASE s; ROLLBACK TRANSACTION "to"': 's w l r',
  'ROLLBACK TRANSACTION "to"': 'r',
  'SAVEPOINT s; {m}; ROLLBACK TRANSACTION x TO SAVEPOINT s; {m}; COMMIT':
      's w t w c',
  'SAVEPOINT s; {m}; ROLLBACK TRANSACTION "x" TO [s]; {m}': 's w t w',
  'ROLLBACK; SAVEPOINT [a[b]; SAVEPOINT "a[[b"; {m}; RELEASE [a[[b]':
      'r s s w l',
  '{m}; ROLLBACK TRANSACTION [savepoint]; BEGIN; {m}': 'w r b w',
  'ROLLBACK; SAVEPOINT "Ä"; {m}; SAVEPOINT "ä"; RELEASE "Ä"; SAVEPOINT b':
      'r s w s l l s',
  'ROLLBACK; SAVEPOINT [a"b]; SAVEPOINT "a""b"; {m}; RELEASE [a"b]':
      'r s s w l',
  "ROLLBACK; SAVEPOINT 'a''b'; SAVEPOINT \"a'b\"; {m}; RELEASE 'a''b'":
      'r s s w l',
  'ROLLBACK; SAVEPOINT "to"; SAVEPOINT ""; {m}; RELEASE ""; RELEASE "to"':
      'r s s w l l',
  'ROLLBACK; SAVEPOINT a; SAVEPOINT a; {m}; RELEASE a; SAVEPOINT c; {m}':
      'r s s w l s w',
  'ROLLBACK; SAVEPOINT a; SAVEPOINT b; {m}; ROLLBACK TO b; RELEASE b; '
          'RELEASE a; BEGIN; {m}':
      'r s s w t l l b w',
  'SAVEPOINT a; RELEASE a; {m}': 's l w',
  'SAVEPOINT a; COMMIT; BEGIN; {m}': 's c b w',
};

/// The begin of a procedure that a script makes on MySQL and MariaDB.
const _drop = 'DROP PROCEDURE IF EXISTS {t}_new';
const _new = '$_drop; CREATE PROCEDURE {t}_new()';

/// MySQL and MariaDB. Not here, for nobody can see it: a procedure that rolls
/// back and begins another, so that one is open before and behind it.
const _mysqlFamily = {
  '{m}; ROLLBACK; garbage': 'w r !',
  'COMMIT; garbage': 'c !',
  // An empty statement is an error there.
  '{m};;; rollback ;;': 'w !',
  'SELECT 1 # ;\n; ROLLBACK': '. r',
  '# rollback\nCOMMIT': 'c',
  '#x\nROLLBACK': 'r',
  '{m} # ; ROLLBACK': 'w',
  'SELECT 1 AS `a\\`; ROLLBACK': '. r',
  r'SELECT "a\\"; {m}; COMMIT': '. w c',
  "SELECT 'a\\'; ROLLBACK; -- '": '.',
  'SELECT 1 AS `a``b;`; ROLLBACK': '. r',
  // Which the client does not read.
  'SELECT 1 /* /* */; ROLLBACK': '. hr',
  'SELECT "a\\"; COMMIT; BEGIN; "; ROLLBACK': '. hr',
  r"SELECT 'it\'s'; ROLLBACK /* ; */ AND CHAIN": '. hR',
  r"{m}; SELECT 'it\'s'; ROLLBACK AND # ;"
          '\n CHAIN; {m}':
      'w . hR w',
  'SELECT 1; {m}; COMMIT; -- the last': '. w c .',
  '{m}; ROLLBACK; /* the last */;': 'w r .',
  '{m}; ROLLBACK; /*!50000 SELECT 1 */': 'w r .',
  '{m}; COMMIT; /*!50000 SELECT 1 */': 'w c .',
  r"{m}; ROLLBACK; 'it\'s'": 'w r !',
  r"{m}; COMMIT; 'it\'s'": 'w c !',
  'SELECT 1 /*! + 0 */; ROLLBACK AND -- no\nCHAIN': '. hR',
  'SELECT 1 /*! + 0 */; {m}; ROLLBACK AND CHAIN; SELECT * FROM nowhere':
      '. w hR !',
  "COMMIT; SELECT 1 /*! + 0 */; ROLLBACK; SELECT 'chain'": 'c . hr .',
  '/*! ROLLBACK */': 'hr',
  '/*!50000 ROLLBACK */; {m}': 'hr w',
  '/*!50000 COMMIT */': 'hc',
  '/*!99999 ROLLBACK */; {m}': '!',
  '{m} /*!99999 ; ROLLBACK */': 'w',
  "EXECUTE IMMEDIATE 'garbage'": '!',
  "PREPARE s FROM 'ROLLBACK'; EXECUTE s": '. hr',
  "PREPARE s FROM 'COMMIT'; EXECUTE s": '. hc',
  "SET @q = 'ROLLBACK'; PREPARE s FROM @q; EXECUTE s": '. . hr',
  'CALL {t}_nothing()': '.',
  'CALL {t}_commit()': 'hc',
  'CALL {t}_commit(); {m}': 'hc w',
  'CALL {t}_rollback()': 'hr',
  '{m}; CALL {t}_rollback()': 'w hr',
  'COMMIT; CALL {t}_rollback()': 'c hr',
  'ROLLBACK; CALL {t}_commit()': 'r hc',
  'CALL {t}_ddl()': 'hc',
  // What commits, and what only looks as if.
  'CREATE TABLE IF NOT EXISTS {t}_x (n INT); {m}': 'd w',
  'CREATE TABLE IF NOT EXISTS {t}_x (n INT); {m}; ROLLBACK': 'd w r',
  'CREATE TABLE {t}_y (n INT)': 'd !',
  'CREATE TABLE {t}_y (n INT); {m}': 'd ! w',
  'DROP TEMPORARY TABLE IF EXISTS zz; {m}': '. w',
  'CREATE TEMPORARY TABLE IF NOT EXISTS zz (a INT); {m}; ROLLBACK': '. w r',
  'TRUNCATE TABLE {t}_y': 'd',
  'TRUNCATE {t}_y; {m}; ROLLBACK': 'd w r',
  'ALTER TABLE {t}_y COMMENT = "x"; {m}': 'd w',
  'ANALYZE TABLE {t}_y; {m}': 'd w',
  'BEGIN WORK; {m}': 'b w',
  'START TRANSACTION; {m}; ROLLBACK': 'b w r',
  'DROP PROCEDURE IF EXISTS {t}_new; '
          'CREATE PROCEDURE {t}_new() BEGIN SELECT 1; ROLLBACK; END; {m}':
      'd d w',
  'CREATE OR REPLACE VIEW {t}_v AS SELECT 1; ROLLBACK': 'd r',
  // A script goes on behind the body of what it makes.
  '$_new BEGIN SELECT 1; END; BEGIN; {m}; ROLLBACK; $_new BEGIN SELECT 1; END':
      'd d b w r d d',
  '$_new BEGIN SELECT 1; END; ROLLBACK; BEGIN; {m}': 'd d r b w',
  '$_new BEGIN ROLLBACK; END; $_new BEGIN IF 1 THEN ROLLBACK; END IF; END':
      'd d d d',
  '$_new IF 1 THEN ROLLBACK; END IF; {m}': 'd d w',
  '$_new SELECT 1; BEGIN; {m}; ROLLBACK; $_new BEGIN END': 'd d b w r d d',
  '''
$_drop;
CREATE PROCEDURE {t}_new(IN begin INT, OUT end INT)
  COMMENT 'moves; END'
BEGIN
  DECLARE done INT DEFAULT 0;
  DECLARE all_of CURSOR FOR SELECT n FROM {t};
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = 1;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLSTATE '23000'
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;
  START TRANSACTION;
  OPEN all_of;
  walk: LOOP
    FETCH all_of INTO end;
    IF (done = 1) THEN
      LEAVE walk;
    END IF;
    IF end > 3 THEN
      SET end = 3;
    ELSEIF end = 2 THEN
      inner_one: BEGIN SET end = 1; END inner_one;
    ELSE
      SET end = IF(begin > 1, 1, 2);
    END IF;
  END LOOP walk;
  CLOSE all_of;
  WHILE end > 0 DO SET end = end - 1; END WHILE;
  REPEAT SET end = end + 1; UNTIL end > 2 END REPEAT;
  CASE end WHEN 1 THEN SELECT 1; WHEN 2 THEN BEGIN ROLLBACK; END; ELSE BEGIN END;
  END CASE;
  SELECT CASE WHEN end = 1 THEN begin ELSE end END AS begin, begin AS end;
  COMMIT;
END;
{m};
''':
      'd d w',
  'DROP TRIGGER IF EXISTS {t}_tr; CREATE TRIGGER {t}_tr BEFORE INSERT ON {t}_y '
          'FOR EACH ROW BEGIN IF NEW.n > 5 THEN SET NEW.n = 5; END IF; END; '
          '{m}; COMMIT':
      'd d w c',
  'DROP TRIGGER IF EXISTS {t}_tr; CREATE TRIGGER {t}_tr BEFORE INSERT ON {t}_y '
          'FOR EACH ROW IF NEW.n > 5 THEN SET NEW.n = 5; END IF; '
          'BEGIN; {m}; ROLLBACK':
      'd d b w r',
  'DROP TRIGGER IF EXISTS {t}_tr; CREATE TRIGGER {t}_tr BEFORE INSERT ON {t}_y '
          'FOR EACH ROW SET NEW.n = IF(NEW.n > 5, 5, NEW.n); '
          '$_new BEGIN SELECT 1; END; BEGIN; {m}':
      'd d d d b w',
  'DROP FUNCTION IF EXISTS {t}_f; CREATE FUNCTION {t}_f(end INT) RETURNS INT '
          'DETERMINISTIC NO SQL RETURN CASE WHEN end = 1 THEN 1 ELSE 2 END; {m}':
      'd d w',
  'DROP FUNCTION IF EXISTS {t}_f; CREATE FUNCTION {t}_f() RETURNS CHAR(9) '
          'CHARACTER SET utf8mb4 NO SQL DETERMINISTIC BEGIN RETURN 1; END; '
          'BEGIN; {m}; ROLLBACK':
      'd d b w r',
  'DROP EVENT IF EXISTS {t}_e; CREATE EVENT {t}_e ON SCHEDULE EVERY 9 DAY '
          'DISABLE DO BEGIN DELETE FROM {t}_y; COMMIT; END; {m}':
      'd d w',
  // It cannot be read whether these chain, or what they do at all.
  'ROLLBACK /*!50000 AND CHAIN */': 'hR',
  'ROLLBACK # x\nAND CHAIN': 'R',
  '/*!50000 ROLLBACK */ AND CHAIN': 'hR',
  '/*!50000 ROLLBACK */ /* x */ AND /* x */ CHAIN; {m}': 'hR w',
  "SELECT 'İİİİİİİİİİİİ'; ROLLBACK; BEGIN; {m}; SELECT 'a\\''": '. r b w .',
  'COMMIT AND CHAIN': 'C',
  'COMMIT AND CHAIN; {m}': 'C w',
  'ROLLBACK AND CHAIN': 'R',
  'ROLLBACK AND CHAIN; {m}': 'R w',
  'ROLLBACK AND NO CHAIN': 'r',
  "SIGNAL SQLSTATE '45000'": '!',
  "{m}; ROLLBACK; SIGNAL SQLSTATE '45000'": 'w r !',
  'DO 1; ROLLBACK': '. r',
  '(SELECT 1); ROLLBACK': '. r',
  'DESC {t}; ROLLBACK': '. r',
};

/// Blocks and `END` belong to programs there.
const _mysql = {
  'END': '!',
  '{m}; END; {m}': 'w ! w',
  'BEGIN NOT ATOMIC ROLLBACK; END': '!',
  '{m} /*M! ; ROLLBACK */': 'w',
};

const _mariadb = {
  'END': '!',
  '{m}; END; {m}': 'w ! w',
  'BEGIN NOT ATOMIC ROLLBACK; END': 'hr',
  'BEGIN NOT ATOMIC {m}; END': 'w',
  'BEGIN NOT ATOMIC {m}; COMMIT; END': 'w hc',
  'IF 1 THEN ROLLBACK; END IF': 'hr',
  'IF 1=1 THEN SELECT 1; END IF; ROLLBACK': '. r',
  '/*M! ROLLBACK */; {m}': 'hr w',
  "EXECUTE IMMEDIATE 'ROLLBACK'": 'hr',
  "EXECUTE IMMEDIATE 'COMMIT'": 'hc',
  'SET STATEMENT max_statement_time = 5 FOR {m}': 'w',
  '$_new BEGIN SELECT 1; END; BEGIN; {m}; ROLLBACK; '
          'IF 1=1 THEN ROLLBACK; END IF':
      'd d b w r hr',
  '$_new BEGIN SELECT 1; END; BEGIN; {m}; ROLLBACK; '
          'BEGIN NOT ATOMIC SELECT 1; END':
      'd d b w r .',
  'ROLLBACK /*M!50000 AND CHAIN */': 'hR',
  'CREATE OR REPLACE PROCEDURE {t}_new() BEGIN FOR i IN 1..2 DO SELECT i; '
          'END FOR; ROLLBACK; END; {m}':
      'd w',
};

List<_Text> _textsOf(_Server server) => [
  for (final some in [
    _everywhere,
    if (!server.isMySqlFamily) _standard,
    if (server.isPostgres) _postgres,
    if (server.isMySqlFamily) _mysqlFamily,
    ...switch (server) {
      _Server.sqlite => [_sqlite],
      _Server.mysql => [_mysql],
      _Server.mariadb => [_mariadb],
      _ => const <Map<String, String>>[],
    },
  ])
    for (final MapEntry(:key, :value) in some.entries) _Text(key, value),
];

List<String> _made(_Server server) => [
  'CREATE TABLE {t} (n INT PRIMARY KEY)',
  'CREATE TABLE {t}_y (n INT)',
  'INSERT INTO {t} VALUES (0)',
  if (server == _Server.sqlite) ...[
    'CREATE TABLE {t}_boom (n INT)',
    'INSERT INTO {t}_boom VALUES (1)',
    'CREATE TRIGGER {t}_raise BEFORE DELETE ON {t}_boom '
        "BEGIN SELECT RAISE(ROLLBACK, 'boom'); END",
  ],
  if (server.isPostgres) ...[
    for (final end in ['commit', 'rollback'])
      'CREATE PROCEDURE {t}_$end() LANGUAGE plpgsql '
          'AS \$\$ BEGIN $end; END \$\$',
    'CREATE FUNCTION {t}_h() RETURNS trigger LANGUAGE plpgsql '
        r'AS $$ BEGIN RETURN NULL; END $$',
  ],
  if (server.isMySqlFamily)
    for (final MapEntry(:key, :value) in {
      'commit': 'COMMIT',
      'rollback': 'ROLLBACK',
      'nothing': 'DO 0',
      'ddl': 'CREATE TABLE IF NOT EXISTS {t}_y (n INT)',
    }.entries)
      'CREATE PROCEDURE {t}_$key() BEGIN $value; END',
];

List<String> _unmade(_Server server) => [
  if (server.isPostgres) ...[
    'DROP FUNCTION IF EXISTS {t}_f()',
    'DROP FUNCTION IF EXISTS {t}_g(int)',
    'DROP FUNCTION IF EXISTS {t}_h() CASCADE',
    'DROP PROCEDURE IF EXISTS {t}_p()',
    'DROP PROCEDURE IF EXISTS {t}_commit()',
    'DROP PROCEDURE IF EXISTS {t}_rollback()',
  ],
  if (server.isMySqlFamily) ...[
    for (final name in ['commit', 'rollback', 'nothing', 'ddl', 'new'])
      'DROP PROCEDURE IF EXISTS {t}_$name',
    'DROP VIEW IF EXISTS {t}_v',
    'DROP FUNCTION IF EXISTS {t}_f',
    'DROP EVENT IF EXISTS {t}_e',
  ],
  for (final name in ['', '_x', '_y', if (server == _Server.sqlite) '_boom'])
    'DROP TABLE IF EXISTS {t}$name',
];

/// How the last transaction ended that a body found or began.
enum _End { none, saved, savedUnseen, lost }

/// What a server has open and has saved, and what it makes of each [_Act].
final class _Model {
  _Model(this.server);

  final _Server server;
  final saved = <int>[];

  /// Written, and not saved yet: in a transaction, or on PostgreSQL in the one
  /// that a script is by itself.
  final _written = <int>[];
  final _savepoints = <int>[];
  var isOpen = true;

  /// PostgreSQL refuses all but an end after an error.
  var isFailed = false;

  /// SQLite: whether a savepoint has begun the transaction that is open.
  var _isOfSavepoint = false;
  var last = _End.none;

  /// Whether it has ended by more than a `CREATE` and the like.
  var _hasEndedBySql = false;

  /// Whether the client cannot know which end was the last.
  var isInDoubt = false;

  /// Whether the first row went with a rollback that the client cannot see.
  var isFirstLostUnseen = false;

  /// Whether the call has to fail although all may be saved: on SQLite after an
  /// error that left nothing open, and once Daravel's client for PostgreSQL has
  /// refused a text.
  var mustFail = false;

  /// The same on PostgreSQL after any error, until a transaction is open that
  /// takes statements.
  var _hasError = false;

  /// Notes that the client has not sent a text, since nothing is open. False
  /// when it has no reason to.
  bool refuse() {
    mustFail = mustFail || server == _Server.postgres;
    return !isOpen &&
        (server.tellsEach || server == _Server.sqlite && mustFail);
  }

  void write(int n) => (isOpen || server.isPostgres ? _written : saved).add(n);

  /// Runs [text], which writes [rows].
  void run(_Text text, Iterable<int> rows) {
    final next = rows.iterator;
    final ends = last;
    final wasOpen = isOpen;
    final wasInDoubt = isInDoubt;
    var hasFailed = false;
    for (final act in text.acts) {
      if (!_does(act, next, isAlone: text.acts.length == 1)) {
        hasFailed = true;
        if (server.isPostgres) {
          isFailed = isOpen;
          if (!isOpen) {
            _written.clear();
          }
        }
        break;
      }
    }
    if (!isOpen) {
      saved.addAll(_written);
      _written.clear();
    }
    mustFail = mustFail || hasFailed && !isOpen && server == _Server.sqlite;
    if (server.isPostgres) {
      _hasError = hasFailed || _hasError && (!isOpen || isFailed);
    }
    if (hasFailed && !server.tellsEach) {
      // With one open before and behind it, or none, nobody tells whether it
      // came to the ends in it.
      final mayEnd = wasOpen
          ? last != ends && text.acts.any(_mayBegin)
          : text.sql.contains(RegExp('ROLLBACK|ABORT')) ||
                ends == _End.lost && last != ends;
      // A doubt from before stays too: what is open now may be from then.
      final stays = wasInDoubt && text.acts.any(_mayBegin);
      isInDoubt = isInDoubt || mayEnd || stays;
    }
  }

  static bool _mayBegin(_Act act) => const {
    _Act.begins,
    _Act.saves,
    _Act.commitsAndBegins,
    _Act.rollsBackAndBegins,
  }.contains(act);

  /// False when it is refused.
  bool _does(_Act act, Iterator<int> rows, {required bool isAlone}) {
    final isSqlite = server == _Server.sqlite;
    if (isFailed &&
        !const {
          _Act.commits,
          _Act.commitsAndBegins,
          _Act.rollsBack,
          _Act.rollsBackAndBegins,
          _Act.goesBack,
        }.contains(act)) {
      return false;
    }
    switch (act) {
      case _Act.runs:
        break;
      case _Act.writes:
        rows.moveNext();
        write(rows.current);
      case _Act.fails:
        return false;
      case _Act.commits:
        if (isSqlite && !isOpen) {
          return false;
        }
        _commit(_End.saved);
      case _Act.commitsAndBegins:
        if (server.isPostgres && !isOpen) {
          return false;
        }
        _commit(_End.saved);
        isOpen = true;
      case _Act.rollsBack:
        final wasOpen = isOpen;
        _rollBack();
        return wasOpen || !isSqlite;
      case _Act.rollsBackAndBegins:
        if (server.isPostgres && !isOpen) {
          return false;
        }
        _rollBack();
        isOpen = true;
      case _Act.begins:
        if (isSqlite && isOpen) {
          return false;
        }
        if (server.isMySqlFamily) {
          _commit(_End.saved);
        }
        isOpen = true;
      case _Act.changesSchema:
        final hadEndedBySql = _hasEndedBySql;
        _commit(_End.saved);
        _hasEndedBySql = hadEndedBySql;
      case _Act.hiddenCommit:
        _commit(_End.savedUnseen);
      case _Act.seemsToRollBack:
        isInDoubt = isInDoubt || server == _Server.postgresPackage && !isOpen;
      case _Act.hiddenRollback:
        _rollBackUnseen();
      case _Act.hiddenRollbackAndBegin:
        _rollBackUnseen();
        isOpen = true;
      case _Act.failsAndRollsBack:
        _rollBackUnseen();
        return false;
      case _Act.endsWithin:
        return !isOpen && isAlone;
      case _Act.saves:
        if (!isOpen) {
          if (server.isMySqlFamily) {
            break; // Gone with the statement.
          }
          if (server.isPostgres) {
            return false;
          }
          isOpen = _isOfSavepoint = true;
        }
        _savepoints.add(_written.length);
      case _Act.goesBack:
        if (_savepoints.isEmpty) {
          return false;
        }
        _written.length = _savepoints.last;
        isFailed = false;
      case _Act.releases:
        if (_savepoints.isEmpty) {
          return false;
        }
        _savepoints.removeLast();
        if (_isOfSavepoint && _savepoints.isEmpty) {
          _commit(_End.saved);
        }
    }
    return true;
  }

  void _commit(_End how) {
    if (isOpen) {
      _hasEndedBySql = true;
      last = isFailed ? _End.lost : how;
      isInDoubt = false;
    }
    _close(isSaved: !isFailed);
  }

  void _rollBack() {
    _hasEndedBySql = true;
    last = _End.lost;
    isInDoubt = false;
    _close(isSaved: false);
  }

  void _rollBackUnseen() {
    if (isOpen) {
      isFirstLostUnseen = isFirstLostUnseen || _written.contains(1);
      _rollBack();
    }
  }

  void _close({required bool isSaved}) {
    if (isSaved) {
      saved.addAll(_written);
    }
    _written.clear();
    _savepoints.clear();
    isOpen = isFailed = _isOfSavepoint = false;
  }

  /// Whether the call must end well (true) or with an error (false); null when
  /// either is right.
  bool? isDone({required bool isNested}) {
    if (last == _End.lost ||
        _hasError ||
        mustFail ||
        isNested && _hasEndedBySql) {
      return false;
    }
    // The client cannot know that all is saved; or a savepoint went with a
    // CREATE, which the driver knows of one statement and not of a script.
    return last == _End.savedUnseen ||
            isInDoubt ||
            isNested && last != _End.none
        ? null
        : true;
  }
}

/// Texts that one body sends, each as a script or as one statement.
final class _Body {
  _Body(this.texts, {this.isNested = false});

  /// Two or three of [all]. Half of them only of those that lose nothing, or
  /// hardly any would end well.
  factory _Body.drawn(Random random, List<_Text> all) {
    final from = random.nextBool() ? all : [...all.where(_losesNothing)];
    return _Body([
      for (var i = 2 + random.nextInt(2); i > 0; i--)
        switch (from[random.nextInt(from.length)]) {
          final text => (text, !text.isOne || random.nextBool()),
        },
    ], isNested: random.nextInt(4) == 0);
  }

  static bool _losesNothing(_Text text) => text.acts.every(
    const {
      _Act.runs,
      _Act.writes,
      _Act.commits,
      _Act.commitsAndBegins,
      _Act.begins,
      _Act.saves,
      _Act.releases,
      _Act.changesSchema,
    }.contains,
  );

  final List<(_Text, bool isScript)> texts;

  /// Whether they run in a `DB.transaction` within the first.
  final bool isNested;

  /// A text that the client has not sent, for nothing is open.
  static final _refusal = RegExp(
    'nothing more of it is sent|was not sent|'
    'rolled the transaction back at an error before this statement',
  );

  /// Runs it on [db], and says what is not as [_Model] has it.
  Future<String?> fault(
    DatabaseManager db,
    String table,
    _Server server,
    Map<String, int> outcomes,
  ) async {
    await db.table(table).where('n', '>', 0).delete();
    final heard = <String>[];
    final caught = <String>[];
    final model = _Model(server)..write(1);
    var rows = 1;
    var runs = 0;
    var end = 'done';
    try {
      await db.transaction(() async {
        runs++;
        await db.afterCommit(() => heard.add('committed'));
        db.afterRollback(() => heard.add('undone'));
        await db.table(table).insert({'n': 1});
        Future<void> rest() async {
          for (final (text, isScript) in texts) {
            final from = rows;
            final sql = text.sql
                .replaceAllMapped(
                  _write,
                  (_) => 'INSERT INTO $table VALUES (${++rows})',
                )
                .replaceAll('{t}', table);
            var isRefused = false;
            try {
              await (isScript ? db.unprepared(sql) : db.statement(sql));
            } on Object catch (error) {
              caught.add('$error'.split('\n').first);
              isRefused = _refusal.hasMatch('$error');
            }
            if (!isRefused) {
              model.run(text, [for (var n = from + 1; n <= rows; n++) n]);
            } else if (!model.refuse()) {
              caught.add('REFUSED WITHOUT A REASON: $text');
            }
          }
        }

        isNested ? await db.transaction(rest) : await rest();
      }, attempts: 2);
    } on Object catch (error) {
      end = 'error';
      caught.add('$error'.split('\n').first);
    }
    outcomes[end] = (outcomes[end] ?? 0) + 1;
    final isDone = end == 'done';
    final expected = model.isDone(isNested: isNested);
    if (isDone && model.isOpen) {
      model._commit(_End.saved);
    }
    final there = [
      for (final row in await db.table(table).orderBy('n').get()) row['n'],
    ];
    // They were registered with the first row, and follow it.
    final callback = isDone && there.contains(1) ? 'committed' : 'undone';
    final faults = [
      if (expected != null && expected != isDone)
        'ended with "$end", and not ${expected ? 'done' : 'with an error'}',
      if ('$there' != '${[0, ...model.saved..sort()]}')
        'left $there, and not ${[0, ...model.saved]}',
      if ('$heard' != '[$callback]' &&
          !(isDone && model.isFirstLostUnseen && '$heard' == '[committed]'))
        'called $heard after "$end", and not $callback',
      if (runs != 1) 'ran $runs times',
      ...caught.where((error) => error.startsWith('REFUSED')),
    ];
    return faults.isEmpty
        ? null
        : '${isNested ? 'nested ' : ''}'
              '${[for (final (text, isScript) in texts) '${isScript ? 'script' : 'one'} $text'].join(', ')}\n'
              '  ${faults.join('\n  ')}\n  errors: $caught';
  }
}
