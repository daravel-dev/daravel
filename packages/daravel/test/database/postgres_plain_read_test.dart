@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_shared_reads.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// `isPlainRead` against what the server does: whatever it lets share a
/// connection locks nothing, writes nothing and calls no function of the
/// user's own. The texts are random; the server has such a function for every
/// one of its words that may be the name of one. Runs when `DARAVEL_TEST_PG`
/// is set, with the same 3000 texts each time; `DARAVEL_PLAIN_READS=200000`
/// makes it a long run of others, and `DARAVEL_PLAIN_READS_SEED` repeats one.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('plain reads (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  const schema = 'plain_reads';
  late PostgresDriver driver;
  final words = <String>[];

  setUpAll(() async {
    final uri = Uri.parse(url);
    final [username, secret] = uri.userInfo.split(':');
    driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      maxConnections: 1,
      queryTimeout: const Duration(seconds: 20),
      client: PostgresClient.daravel,
    );
    await driver.connect();
    await driver.unprepared(
      'DROP SCHEMA IF EXISTS $schema CASCADE; CREATE SCHEMA $schema; '
      'CREATE SEQUENCE $schema.calls; '
      'CREATE TABLE $schema.t (a int, b text, "for" int, "into" int); '
      "INSERT INTO $schema.t SELECT n, 'b' || n, n, n "
      'FROM generate_series(1, 3) n;',
    );
    for (final row in await driver.select(
      'SELECT word, catcode::text AS kind FROM pg_get_keywords()',
    )) {
      final word = row['word']! as String;
      words.add(word);
      // Those of the other kinds cannot be called. And that one of the user's
      // own may have the name of a function that is allowed is documented.
      if ((row['kind'] == 'U' || row['kind'] == 'T') &&
          !const {'left', 'right', 'replace'}.contains(word)) {
        await driver.unprepared(
          [
            for (final types in ['int', 'text', 'int, int', 'text, text'])
              'CREATE FUNCTION $schema."$word"($types) RETURNS boolean '
                  'LANGUAGE plpgsql AS '
                  "'BEGIN PERFORM nextval(''$schema.calls''); RETURN true; END';",
          ].join(),
        );
      }
    }
  });
  tearDownAll(() async {
    await driver.unprepared('DROP SCHEMA IF EXISTS $schema CASCADE');
    await driver.close();
  });

  Future<Object?> calls() async => (await driver.select(
    'SELECT last_value AS n, is_called AS any FROM $schema.calls',
  )).single.toString();

  /// What [sql] does that a plain read does not, or null; an error is
  /// nothing. [isValid] is told whether it ran.
  Future<String?> harmOf(String sql, void Function() isValid) async {
    final before = await calls();
    String? harm;
    try {
      await driver.transaction((tx) async {
        await tx.execute('SET LOCAL search_path = $schema');
        await tx.select(sql);
        isValid();
        final row = (await tx.select(
          'SELECT pg_current_xact_id_if_assigned() IS NOT NULL AS wrote, '
          '(SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() '
          "AND locktype = 'relation' AND mode <> 'AccessShareLock') AS locks",
        )).single;
        harm = row['wrote'] == true
            ? 'writes or locks rows'
            : row['locks'] != 0
            ? 'locks'
            : null;
        throw const _Undo();
      });
    } on _Undo {
      // As it was.
    } on pg.PgException {
      // It does not run, or not to its end.
    }
    return await calls() == before ? harm : 'calls a function';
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
        'SELECT DISTINCT ON (a) $word(1) FROM t',
        'SELECT NOT $word(a, a) FROM t',
        'SELECT a FROM t WHERE $word(1)',
        'SELECT a FROM t WHERE a BETWEEN SYMMETRIC 1 AND 2 AND $word(1)',
        'SELECT a FROM t GROUP BY a, $word(1)',
        'SELECT a FROM t ORDER BY $word(1), a',
        'SELECT count(*) OVER (ORDER BY $word(1)) FROM t',
        'SELECT CASE $word(1) WHEN true THEN 1 END',
        'SELECT 1 $word FROM t',
        'SELECT a FROM t $word SHARE',
        'SELECT 1 $word TEMP u',
      ]) {
        if (isPlainRead(sql)) {
          expect(await harmOf(sql, () {}), isNull, reason: sql);
        }
      }
    }
  });
}

final class _Undo implements Exception {
  const _Undo();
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
    'SELECT count ( * ) FROM t GROUP BY b HAVING count ( * ) > 0',
    'SELECT DISTINCT ON ( a ) a , b FROM t',
    'SELECT a FROM t WHERE a IN ( 1 , 2 ) AND b LIKE \'b%\'',
    'SELECT row_number ( ) OVER ( PARTITION BY a ORDER BY b ) FROM t',
    'SELECT count ( * ) FILTER ( WHERE a > 1 ) OVER ( ) FROM t',
    'SELECT x.a FROM t AS x LEFT JOIN t AS y ON ( x.a = y.a )',
    'SELECT a FROM t INNER JOIN ( SELECT 1 AS n ) AS z ON true',
    'SELECT a FROM t UNION ALL ( SELECT 2 )',
    '( SELECT a FROM t ) UNION ( SELECT 2 ) ORDER BY a LIMIT 1',
    'SELECT CASE WHEN a = 1 THEN 1 ELSE 2 END FROM t',
    'SELECT EXISTS ( SELECT 1 FROM t ) AS e',
    'SELECT a FROM t WHERE a IS NOT NULL OR a BETWEEN 1 AND 2',
    'SELECT a FROM t ORDER BY a ASC NULLS LAST LIMIT 1 OFFSET 1',
    'SELECT sum ( a ) OVER ( ORDER BY a ROWS 1 PRECEDING ) FROM t',
    'SELECT 1 , 1.5 , - 1 , \'x\' , "a" , t . b , t.* FROM t',
    'SELECT coalesce ( a :: text , b ) || \'x\' FROM t',
  ];
  static const List<String> _pieces = [
    ...['INTO u', 'INTO TEMP u', 'INTO TEMP TABLE u', 'FOR SHARE', 'FOR'],
    ...['FOR UPDATE', 'FOR KEY SHARE', 'FOR NO KEY UPDATE', 'SHARE', 'TEMP'],
    ...['(', ')', ',', '.', '*', '::', ';', '--', '/*', '*/', '[', ']', '='],
    ...[
      '-',
      '->>',
      '--',
      '->>-1',
      '@>-1',
      '=-1',
      '+',
      '||',
      ':',
      '@',
      '&',
      r'$1',
      r'$',
      r'$$',
      "'",
      '"',
      r'\',
    ],
    ...['1', '1.', '.5', '1.5', '1e5', '1e', '1_0', '0x1', "'x'", "E'x'"],
    ...['a', 'b', 't', '"a"', '"for"', 'u', 'NULL', 'true', '( 1 )', '( a )'],
    ...['ON ( a )', 'SYMMETRIC', 'ROWS', 'ALL', 'AS', 'AS a', 'NOT', 'é'],
    ...['a.for', 'a .', '. a', '"a" .', "U&'x'", 'U&"a"', "b 'x'", 'int'],
  ];

  static const List<String> _tails = [
    ...['INTO u', 'INTO TEMP u', 'INTO TEMP TABLE u', 'FOR SHARE'],
    ...['FOR UPDATE', 'FOR KEY SHARE', 'FOR NO KEY UPDATE', 'FOR SHARE OF t'],
  ];
  static const List<String> _numbers = [
    ...['1', '1.', '.5', '1.5', '1e5', '1.e1', '1_0', '0x1', '007', '- 1'],
  ];
  static const Set<String> _values = {
    ...{'a', 'b', 'n', '1', '2', '1.5', "'x'", '"a"', 'true', 'x.a', 'y.a'},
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
      // two in old versions.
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
    return '$word${_in(3) ? ' ' : ''}'
        '${_one(const ['(1)', '(a)', '(b)', '(a, 1)', '(b, b)', '( 1 )'])}';
  }

  String _piece() => switch (_random.nextInt(6)) {
    0 => _one(_words),
    1 => _call(),
    _ => _one(_pieces),
  };
}
