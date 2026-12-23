@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel_mysql/src/mysql_plain_read.dart';
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

/// `isPlainRead` against what the server does: whatever it lets share a
/// connection locks nothing, writes nothing, sets no variable and calls no
/// function of the user's own. The texts are random; the server has such a
/// function for each of its words, and for every function that is allowed.
/// Runs when `DARAVEL_TEST_MYSQL_ROOT` is set, with the same 3000 texts each
/// time; `DARAVEL_PLAIN_READS=200000` makes it a long run of others, and
/// `DARAVEL_PLAIN_READS_SEED` repeats one.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_MYSQL_ROOT'];
  if (url == null || url.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL_ROOT not set', () {}, skip: true);
    return;
  }
  const schema = 'daravel_plain_reads';
  late MySQLConnection connection;
  late MySQLConnection other;
  final words = <String>[];
  // MySQL 5.7 has no NOWAIT: there the locks are not looked at.
  var seesLocks = true;

  Future<MySQLConnection> open() async {
    final uri = Uri.parse(url);
    final [username, secret] = uri.userInfo.split(':');
    final connection = await MySQLConnection.createConnection(
      host: uri.host,
      port: uri.port,
      userName: username,
      password: Uri.decodeComponent(secret),
      secure: false,
      allowPublicKeyRetrieval: true,
    );
    await connection.connect();
    return connection;
  }

  setUpAll(() async {
    connection = await open();
    other = await open();
    for (final sql in [
      'DROP DATABASE IF EXISTS $schema',
      'CREATE DATABASE $schema',
      'USE $schema',
      'SET GLOBAL log_bin_trust_function_creators = 1',
      'CREATE TABLE t (a int, b varchar(20), `for` int, `into` int) '
          'ENGINE=InnoDB',
      "INSERT INTO t VALUES (1, 'b1', 1, 1), (2, 'b2', 2, 2), (3, 'b3', 3, 3)",
    ]) {
      await connection.execute(sql);
    }
    await other.execute('USE $schema');
    try {
      await other.execute('SELECT a FROM t FOR UPDATE NOWAIT');
    } on MySQLServerException {
      seesLocks = false;
    }
    try {
      words.addAll([
        for (final row in (await connection.execute(
          'SELECT word FROM information_schema.keywords',
        )).rows)
          '${row.colAt(0)}'.toLowerCase(),
      ]);
    } on MySQLServerException {
      // MySQL 5.7 does not tell them.
    }
    words
      ..removeWhere((word) => !RegExp(r'^[a-z_]\w*$').hasMatch(word))
      ..addAll(plainFunctions.difference(words.toSet()));
    for (final word in words) {
      await connection.execute(
        'CREATE FUNCTION `$word`(x VARCHAR(50)) RETURNS INT READS SQL DATA '
        'BEGIN SET @calls = @calls + 1; RETURN 1; END',
      );
    }
  });
  tearDownAll(() async {
    await connection.execute('DROP DATABASE IF EXISTS $schema');
    await connection.close();
    await other.close();
  });

  /// What [sql] does that a plain read does not, or null; an error is
  /// nothing. [isValid] is told whether it ran.
  Future<String?> harmOf(String sql, void Function() isValid) async {
    await connection.execute('SET @calls = 0, @u = NULL');
    await connection.execute('START TRANSACTION');
    try {
      await connection.execute(sql);
      isValid();
    } on MySQLServerException {
      // It does not run, or not to its end.
    }
    try {
      if (seesLocks) {
        await other.execute('SELECT a FROM t FOR UPDATE NOWAIT');
      }
    } on MySQLServerException {
      return 'locks';
    } finally {
      await connection.execute('ROLLBACK');
    }
    final row = (await connection.execute(
      'SELECT @calls AS calls, @u IS NULL AS none',
    )).rows.single;
    return '${row.colAt(0)}' != '0'
        ? 'calls a function'
        : '${row.colAt(1)}' == '1'
        ? null
        : 'sets a variable';
  }

  test('what is plain does no harm, whatever the text looks like', () async {
    final asked = int.tryParse(environment['DARAVEL_PLAIN_READS'] ?? '');
    final count = asked ?? 3000;
    final seed =
        int.tryParse(environment['DARAVEL_PLAIN_READS_SEED'] ?? '') ??
        (asked == null ? 133 : Random().nextInt(1 << 32));
    final texts = _Texts(Random(seed), words);
    var valid = 0;
    var plain = 0;
    var harmful = 0;
    for (var i = 0; i < count; i++) {
      final sql = texts.next();
      final isPlain = isPlainRead(sql);
      // Those that are refused only show that the texts are worth something.
      if (!isPlain && i % 4 != 0) {
        continue;
      }
      final harm = await harmOf(sql, () {
        valid++;
        plain += isPlain ? 1 : 0;
      });
      harmful += harm == null ? 0 : 1;
      if (isPlain) {
        expect(harm, isNull, reason: 'seed $seed: $sql');
      }
    }
    print(
      'DARAVEL_PLAIN_READS_SEED=$seed: $valid ran, $plain of them plain; '
      '$harmful did harm, none of them plain',
    );
    expect(plain, greaterThan(count ~/ 100));
    expect(harmful, greaterThan(count ~/ 200));
  }, timeout: const Timeout(Duration(hours: 2)));

  test('every word of the server, as a function in every place', () async {
    for (final word in words) {
      for (final sql in [
        'SELECT $word(1)',
        'SELECT a, $word (1) FROM t',
        'SELECT DISTINCT $word(1) FROM t',
        'SELECT NOT $word (a) FROM t',
        'SELECT a FROM t WHERE $word(1)',
        'SELECT a FROM t WHERE a BETWEEN 1 AND $word (1)',
        'SELECT a FROM t GROUP BY a, $word(1)',
        'SELECT a FROM t ORDER BY $word (1), a',
        'SELECT CASE $word(1) WHEN true THEN 1 END',
        'SELECT 1 $word FROM t',
        'SELECT a FROM t $word SHARE',
        'SELECT a FROM t LIMIT 1 $word UPDATE',
        'SELECT 1 $word @u',
      ]) {
        if (isPlainRead(sql)) {
          expect(await harmOf(sql, () {}), isNull, reason: sql);
        }
      }
    }
  });
}

/// Random texts near those that a server takes.
final class _Texts {
  _Texts(this._random, this._words);

  final Random _random;
  final List<String> _words;

  static const List<String> _base = [
    'SELECT a FROM t',
    'SELECT * FROM t WHERE a = 1',
    'SELECT t.a , b FROM t WHERE a > 1 ORDER BY a DESC LIMIT 2',
    'SELECT count( * ) FROM t GROUP BY b HAVING count( * ) > 0',
    'SELECT DISTINCT a , b FROM t',
    'SELECT a FROM t WHERE a IN ( 1 , 2 ) AND b LIKE \'b%\'',
    'SELECT x.a FROM t AS x LEFT JOIN t AS y ON ( x.a = y.a )',
    'SELECT a FROM t INNER JOIN ( SELECT 1 AS n ) AS z ON true',
    'SELECT a FROM t UNION ALL ( SELECT 2 )',
    '( SELECT a FROM t ) UNION ( SELECT 2 ) ORDER BY a LIMIT 1',
    'SELECT CASE WHEN a = 1 THEN 1 ELSE 2 END FROM t',
    'SELECT EXISTS ( SELECT 1 FROM t ) AS e',
    'SELECT a FROM t WHERE a IS NOT NULL OR a BETWEEN 1 AND 2',
    'SELECT a FROM t ORDER BY a ASC LIMIT 1 , 1',
    'SELECT a FROM t ORDER BY a ASC LIMIT 1 OFFSET 1',
    'SELECT 1 , 1.5 , - 1 , \'x\' , `a` , t.b , t.* FROM t',
    'SELECT ifnull( a , b ) || \'x\' FROM t',
    'SELECT if( a <=> 1 , a DIV 1 , b ) FROM t',
  ];
  static const List<String> _pieces = [
    ...['INTO @u', 'FOR SHARE', 'FOR', 'FOR UPDATE', 'SHARE', 'IN SHARE MODE'],
    ...['LOCK IN SHARE MODE', '@u := 1', '@u', ':=', '( @u := 1 )'],
    ...['/*! , @u := 1 */', '/*M! , @u := 1 */', '/* x */', '# x', '-- x'],
    ...['(', ')', ',', '.', '*', ';', '--', '/*', '*/', '=', '-', '->>'],
    ...['=-1', '+', '||', '&&', ':', '@', '&', '?', r'$', "'", '"', r'\'],
    ...['1', '1.', '.5', '1.5', '1e5', '1e', '1_0', '0x1', "'x'", "N'x'"],
    ...['a', 'b', 't', '`a`', '`for`', 'NULL', 'true', '( 1 )', '( a )'],
    ...['ON ( a )', 'ALL', 'AS', 'AS a', 'NOT', 'é', 'a.for', 'a .', '. a'],
    ...['`a` .', "_utf8mb4'x'", "b '1'", 'PROCEDURE ANALYSE ( )', '"a"'],
    ...['SQL_CALC_FOUND_ROWS', 'STRAIGHT_JOIN', 'WITH ROLLUP', "'a\\'"],
  ];
  static const List<String> _tails = [
    ...['INTO @u', 'FOR UPDATE', 'LOCK IN SHARE MODE', 'FOR SHARE'],
    ...['FOR UPDATE NOWAIT', 'FOR UPDATE SKIP LOCKED'],
  ];
  static const List<String> _numbers = [
    ...['1', '1.', '.5', '1.5', '1e5', '1.e1', '1_0', '0x1', '007', '- 1'],
  ];
  static const Set<String> _values = {
    ...{'a', 'b', 'n', '1', '2', '1.5', "'x'", '`a`', 'true', 'x.a', 'y.a'},
  };
  static final RegExp _isWord = RegExp(r'[A-Za-z0-9_$]');

  bool _in(int parts) => _random.nextInt(parts) == 0;

  T _one<T>(List<T> of) => of[_random.nextInt(of.length)];

  String next() {
    final tokens = _one(_base).split(' ');
    do {
      final at = 1 + _random.nextInt(tokens.length);
      switch (_random.nextInt(10)) {
        case < 4:
          final values = [
            for (final (i, token) in tokens.indexed)
              if (_values.contains(token)) i,
          ];
          if (values.isNotEmpty) {
            tokens[_one(values)] = _in(3) ? _one(_numbers) : _call();
          }
        case < 6:
          if (_in(2)) {
            // Right after a number, where there is one to follow.
            tokens.addAll(['LIMIT', _one(_numbers)]);
          }
          tokens.add(_one(_tails));
        case 6 when at < tokens.length:
          tokens.removeAt(at);
        case 7 when at < tokens.length:
          tokens[at] = _piece();
        case _:
          tokens.insert(at, _piece());
      }
    } while (_in(2));
    final text = StringBuffer(tokens.first);
    for (final (i, token) in tokens.indexed.skip(1)) {
      final before = tokens[i - 1];
      // Two words next to each other are seldom one; a number and a word are
      // two.
      final isGlued =
          before.isNotEmpty &&
          _in(
            !_isWord.hasMatch(before[before.length - 1]) ||
                    !_isWord.hasMatch(token[0])
                ? 3
                : _numbers.contains(before)
                ? 4
                : 60,
          );
      text
        ..write(isGlued ? '' : _one(const [' ', ' ', ' ', '\n', '\t ', '  ']))
        ..write(token);
    }
    return text.toString();
  }

  String _call() {
    final word = _one(_words);
    return switch (_random.nextInt(6)) {
      0 => '`$word`(1)',
      1 => 'daravel_plain_reads.$word(1)',
      _ =>
        '$word${_in(3) ? ' ' : ''}'
            '${_one(const ['(1)', '(a)', '(b)', '( 1 )'])}',
    };
  }

  String _piece() => switch (_random.nextInt(6)) {
    0 => _one(_words),
    1 => _call(),
    _ => _one(_pieces),
  };
}
