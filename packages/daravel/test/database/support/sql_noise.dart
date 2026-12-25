import 'dart:math';

import 'package:daravel/daravel.dart';

/// Draws scripts for a transaction of a server: statements that end it, begin
/// another or do neither, and in and between them all that a reader of SQL can
/// take for something else. Quotes of every kind with quotes, backslashes,
/// semicolons and a `COMMIT` in them, comments in every gap, names that are
/// words of SQL.
///
/// It does not say what a script does: the server does. A script that the
/// server refuses is none of the test, so most have to be right.
final class SqlNoise {
  SqlNoise(this.random, this.dialect, {this.table = 't'});

  final Random random;
  final SqlDialect dialect;

  /// The table that gets a row from each [_insert], and with `_y` behind it one
  /// for all else.
  final String table;

  bool get _isSqlite => dialect == SqlDialect.sqlite;
  bool get _isPostgres => dialect == SqlDialect.postgres;
  bool get _isMySql => dialect.isMySqlFamily;

  /// The number of the next row.
  var row = 100;

  /// Whether a transaction is open, and the names of its savepoints, as far as
  /// this can tell.
  var _isOpen = true;
  final List<String> _savepoints = [];

  bool _chance(int percent) => random.nextInt(100) < percent;
  T _one<T>(List<T> from) => from[random.nextInt(from.length)];

  /// The parts of a script, to be joined: a shorter one that shows the same can
  /// be found by leaving some out.
  List<String> script({int most = 6}) {
    _isOpen = true;
    _savepoints.clear();
    return [
      if (_isSqlite && _chance(2)) '\uFEFF',
      for (var i = 1 + random.nextInt(most); i > 0; i--) ...[
        ..._maybeGap(),
        ..._statement(),
        ..._maybeGap(),
        ';',
        if (!_isMySql && _chance(4)) ';',
      ],
      if (_chance(20)) ..._gap(),
    ];
  }

  List<String> _statement() => switch (random.nextInt(20)) {
    0 || 1 || 2 => _insert(),
    3 || 4 || 5 || 6 || 7 || 8 || 9 => _ends(),
    10 => _makes(),
    11 => _other(),
    // Refused, and nothing behind it runs.
    12 when _chance(25) => const ['SELECT * FROM nowhere'],
    // A comment that is run: nothing behind it is read any more.
    12 when _isMySql && _chance(60) => [
      _one(const ['/*! ', '/*!50000 ']),
      ..._chance(50) ? _select() : _ends(),
      ' */',
    ],
    _ => _select(),
  };

  List<String> _insert() => [
    'INSERT INTO $table VALUES (${row++})',
    if (_isPostgres && _chance(20)) ...[..._gap(), 'RETURNING', ' ', 'n'],
  ];

  List<String> _ends() {
    if (_isOpen ? _chance(12) : _chance(55)) {
      // One within another is an error on SQLite and a warning on PostgreSQL.
      if (!_isOpen || !_isSqlite) {
        _isOpen = true;
        _savepoints.clear();
        return [
          if (_isMySql && _chance(40)) ...[
            _word('START'),
            ..._gap(),
            _word('TRANSACTION'),
          ] else ...[
            _word('BEGIN'),
            if (_isSqlite && _chance(25)) ...[
              ..._gap(),
              _word(_one(['DEFERRED', 'IMMEDIATE', 'EXCLUSIVE'])),
            ],
            if (_isMySql ? _chance(20) : _chance(30)) ...[
              ..._gap(),
              _word(_isSqlite ? 'TRANSACTION' : 'WORK'),
              if (_isSqlite && _chance(30)) ..._named(_name()),
            ],
          ],
        ];
      }
    }
    if (!_isOpen && !_isSqlite && _chance(70)) {
      return _select();
    }
    if (_savepoints.isNotEmpty && _chance(55)) {
      final at = random.nextInt(_savepoints.length);
      final name = _savepoints[at];
      if (_chance(50)) {
        _savepoints.length = at + 1;
        return [
          _word('ROLLBACK'),
          ..._work(),
          ..._gap(),
          _word('TO'),
          if (_chance(40)) ...[..._gap(), _word('SAVEPOINT')],
          ..._named(name),
        ];
      }
      _savepoints.length = at;
      return [
        _word('RELEASE'),
        if (_isMySql || _chance(40)) ...[..._gap(), _word('SAVEPOINT')],
        ..._named(name),
      ];
    }
    if (_chance(45) && (_isOpen || _isSqlite)) {
      final name = _name();
      _isOpen = true;
      _savepoints.add(name);
      return [_word('SAVEPOINT'), ..._named(name)];
    }
    if (!_isOpen && _isSqlite) {
      return _select(); // SQLite refuses an end with nothing open.
    }
    _savepoints.clear();
    final commits = _chance(50);
    final chains = !_isSqlite && _chance(20);
    _isOpen = chains;
    return [
      _word(
        commits
            ? (_isMySql ? 'COMMIT' : _one(['COMMIT', 'COMMIT', 'END']))
            : (_isPostgres ? _one(['ROLLBACK', 'ABORT']) : 'ROLLBACK'),
      ),
      ..._work(),
      if (chains) ...[
        ..._gap(),
        _word('AND'),
        ..._gap(),
        _word('CHAIN'),
      ] else if (!_isSqlite && _chance(10)) ...[
        ..._gap(),
        _word('AND'),
        ..._gap(),
        _word('NO'),
        ..._gap(),
        _word('CHAIN'),
      ],
    ];
  }

  /// `WORK` or `TRANSACTION`, which has a name on SQLite.
  List<String> _work() => [
    if (_chance(25)) ...[
      ..._gap(),
      _word(
        _isSqlite
            ? 'TRANSACTION'
            : _isMySql
            ? 'WORK'
            : _one(['WORK', 'TRANSACTION']),
      ),
      if (_isSqlite && _chance(40)) ..._named(_name()),
    ],
  ];

  /// Statements that make something with statements of its own.
  List<String> _makes() => switch (random.nextInt(4)) {
    0 when _isSqlite => [
      _word('CREATE'),
      if (_chance(50)) ...[
        ..._gap(),
        _word(_one(['TEMP', 'TEMPORARY'])),
      ],
      ..._gap(),
      _word('TRIGGER'),
      ' IF NOT EXISTS',
      ..._named(_name()),
      ' AFTER DELETE ON ',
      '${table}_y',
      if (_chance(40)) ...[' WHEN ', ..._expression(isBound: false)],
      ..._gap(),
      _word('BEGIN'),
      for (var i = 1 + random.nextInt(3); i > 0; i--) ...[
        ..._gap(),
        if (_chance(50))
          ..._select(isBound: false)
        else ...[
          'UPDATE ${table}_y SET n = ',
          ..._case(isBound: false),
        ],
        ..._maybeGap(),
        ';',
      ],
      ..._gap(),
      _word('END'),
    ],
    1 => _createTable(),
    2 when _isPostgres => [
      _word('CREATE'),
      ' OR REPLACE ',
      _word('RULE'),
      ' r AS ON DELETE TO ',
      '${table}_y',
      ' DO ALSO ',
      '(',
      for (var i = 1 + random.nextInt(3); i > 0; i--) ...[
        ..._maybeGap(),
        ..._select(isBound: false),
        ..._maybeGap(),
        if (i > 1 || _chance(50)) ';',
      ],
      ')',
    ],
    3 when _isPostgres => [
      _word('DO'),
      ..._gap(),
      _dollarQuoted('BEGIN PERFORM 1; END'),
    ],
    _ => _select(),
  };

  /// MySQL and MariaDB commit what is open.
  List<String> _createTable() {
    if (_isMySql) {
      _isOpen = false;
      _savepoints.clear();
    }
    return [
      _word('CREATE'),
      ..._gap(),
      _word('TABLE'),
      ' IF NOT EXISTS ',
      '${table}_y',
      ' (n INT)',
    ];
  }

  List<String> _other() => switch (random.nextInt(6)) {
    0 => ['UPDATE ${table}_y SET n = ', ..._case()],
    1 => ['DELETE FROM ${table}_y WHERE ', ..._text(), ' = ', "'x'"],
    2 when _isSqlite => [
      _word('EXPLAIN'),
      ..._gap(),
      if (_chance(30)) ...[
        'QUERY PLAN',
        ..._gap(),
        ..._select(),
      ] else
        _word(_one(['COMMIT', 'ROLLBACK', 'BEGIN', 'END'])),
    ],
    3 when !_isMySql => [
      'WITH ',
      'x',
      ' AS ',
      '(',
      ..._select(isBound: false),
      ')',
      ' SELECT 1 FROM x',
    ],
    4 => ['(', ..._select(), ')'],
    _ => ['VALUES ', _isMySql ? 'ROW' : '', '(', ..._expression(), ')'],
  };

  List<String> _select({bool isBound = true}) => [
    _word('SELECT'),
    ..._gap(),
    for (var i = random.nextInt(3); i >= 0; i--) ...[
      ..._expression(isBound: isBound),
      if (_chance(35)) ...[..._gap(), _word('AS'), ..._named(_name())],
      if (i > 0) ...[..._maybeGap(), ',', ..._maybeGap()],
    ],
    if (_chance(15)) ...[' FROM ', table, if (_chance(50)) ' WHERE n < 0'],
  ];

  List<String> _case({bool isBound = true}) => [
    _word('CASE'),
    ..._gap(),
    _word('WHEN'),
    ' 1 = 1 ',
    _word('THEN'),
    ' 1',
    if (_chance(50)) ...[..._gap(), _word('ELSE'), ' 2'],
    ..._gap(),
    _word('END'),
  ];

  List<String> _expression({bool isBound = true}) =>
      switch (random.nextInt(12)) {
        0 => [
          _one(['1', '0', '1.5', '.5', '2.', '1e5', '1E-5', '0x1F']),
        ],
        1 => _case(isBound: isBound),
        2 => ['(', ..._expression(isBound: isBound), ')'],
        3 => [
          '5',
          _one([' - ', '*', ' / ', ' + ', '-', '% ']),
          '3',
        ],
        4 when _isSqlite && isBound => [
          _one([r'$', '@', ':', '?']) + _one(['1', '2']),
        ],
        5 when _isSqlite && isBound => [
          _one([r'$', '@', ':']) +
              _one(['a', 'rollback', '_x', 'Ä', r'a$b', 'a1', '\u00a0', r'$']),
        ],
        6 when _isPostgres => ['1::int', if (_chance(50)) ' - -1'],
        7 when _isMySql => [
          _one(['@a', '@`a;b`', "@'a;b'", '@"a;b"', '@@autocommit', '@a := 1']),
        ],
        8 when !_isMySql => [
          'NULL',
          _one([' IS NULL', '', '']),
        ],
        _ => _text(),
      };

  /// Something in quotes that is a value.
  List<String> _text() => [
    ...switch (random.nextInt(8)) {
      0 when !_isSqlite || _chance(50) => [
        _one(['x', 'X']) + _one(["'00ff'", "''"]),
      ],
      1 || 2 when _isPostgres => [_escaped()],
      3 when _isPostgres => [_dollarQuoted(_pieces())],
      4 when _isPostgres => [
        "U&'${_pieces(without: r'\').replaceAll("'", "''")}'",
      ],
      5 when _isMySql => ['"${_mySqlText('"')}"'],
      6 when _isMySql => [
        "${_one(['_utf8mb4', 'N'])}'${_mySqlText("'")}'",
      ],
      _ when _isMySql => ["'${_mySqlText("'")}'"],
      _ => ["'${_pieces().replaceAll("'", "''")}'"],
    },
    if (_isPostgres && _chance(6)) ...[
      '\n',
      "'${_pieces().replaceAll("'", "''")}'",
    ],
  ];

  /// PostgreSQL's `E'...'`.
  String _escaped() {
    final text = StringBuffer(_one(['E', 'e']))..write("'");
    for (final sign in _pieces().split('')) {
      text.write(switch (sign) {
        r'\' => r'\\',
        "'" => _one([r"\'", "''"]),
        _ => _chance(4) && RegExp('[;"#, -]').hasMatch(sign) ? '\\$sign' : sign,
      });
    }
    return (text..write("'")).toString();
  }

  String _mySqlText(String quote) => [
    for (final sign in _pieces().split(''))
      sign == r'\'
          ? r'\\'
          : sign == quote
          ? _one(['\\$quote', '$quote$quote'])
          : _chance(4) && RegExp('[;"\'#, -]').hasMatch(sign)
          ? '\\$sign'
          : sign,
  ].join();

  String _dollarQuoted(String text) {
    final tag = _one([r'$$', r'$a$', r'$A$', r'$ä$', r'$rollback$', r'$_1$']);
    return text.contains(r'$') ? '$tag;$tag' : '$tag$text$tag';
  }

  /// The gap in front of a name, which a quoted one does not need, and [name].
  List<String> _named(String name) {
    final written = _written(name);
    return [
      if (!RegExp('^["`\\[\']').hasMatch(written) || _chance(70)) ..._gap(),
      written,
    ];
  }

  /// A name, as it is without quotes.
  String _name() => _chance(70)
      ? _one([
          'a', 'b', 'A', 's1', '_x', r'a$1', 'to', 'savepoint', 'rollback', //
          'transaction', 'release', 'begin', 'end', 'commit', 'Ä', 'ä', 'é', //
          '\u00a0', '\u212a', 'k', 'a b', 'a;b', "it's", 'a"b', 'a`b', //
          'a[b', 'a[[b', 'a]b', r'a\', r'a\\', '--', '/*', '*/', r'$x',
          '; ROLLBACK; ', '; COMMIT; ', '#', ' ', if (_isSqlite) '',
        ])
      : _isSqlite
      ? _pieces()
      : _pieces(most: 2, without: ' ').padRight(1, 'x');

  /// [name] as SQL, in one of the ways that mean it.
  String _written(String name) {
    final isPlain =
        RegExp(r'^[A-Za-z_\u0080-\uffff][\w$\u0080-\uffff]*$').hasMatch(name) &&
        !_words.contains(name.toLowerCase());
    if (isPlain && _chance(60)) {
      if (_isPostgres && name != name.toLowerCase()) {
        return '"$name"';
      }
      return _isSqlite || _isPostgres ? _word(name) : name;
    }
    final quotes = _isSqlite
        ? ['"', '`', "'", if (!name.contains(']')) '[']
        : [_isPostgres ? '"' : '`'];
    return switch (_one(quotes)) {
      '[' => '[$name]',
      final quote => '$quote${name.replaceAll(quote, '$quote$quote')}$quote',
    };
  }

  /// Those that are no name without quotes everywhere.
  Set<String> get _words => {
    'to', 'commit', 'transaction', //
    if (!_isSqlite) ...['savepoint', 'rollback', 'release', 'begin', 'end'],
    if (_isSqlite && _chance(50)) ...['savepoint', 'end', 'begin'],
  };

  /// [word] in capitals, small letters or both, as far as they are of ASCII.
  String _word(String word) => switch (random.nextInt(6)) {
    0 || 1 => _ascii(word, (some) => some.toLowerCase()),
    2 => [
      for (final sign in word.split(''))
        _ascii(
          sign,
          (one) => _chance(50) ? one.toLowerCase() : one.toUpperCase(),
        ),
    ].join(),
    _ => word,
  };

  static String _ascii(String text, String Function(String) change) =>
      text.replaceAllMapped(RegExp('[A-Za-z]+'), (some) => change(some[0]!));

  List<String> _maybeGap() => _chance(25) ? _gap() : const [];

  /// Blanks and comments, at least one.
  List<String> _gap() => [
    if (_chance(75))
      _one([' ', ' ', ' ', '\n', '\t', '\r\n', '  ', '\r', '\f']),
    for (var i = _chance(80) ? 0 : 1 + random.nextInt(2); i > 0; i--)
      _comment(),
  ].orBlank;

  String _comment() {
    switch (random.nextInt(_isMySql ? 3 : 2)) {
      case 0:
        final text = _pieces(without: _isPostgres ? '\n\r' : '\n');
        return '--${_isMySql ? ' ' : ''}$text\n';
      case 2:
        return '#${_pieces(without: '\n')}\n';
      default:
        var text = _pieces().replaceAll('*/', '* /');
        if (!_isSqlite) {
          text = text.replaceAll('/*', '/ *');
        }
        // A sign that would begin or end one with those around it.
        text = ' $text ';
        return _isPostgres && _chance(25)
            ? '/*$text/*$text*/$text*/'
            : '/*$text*/';
    }
  }

  static const List<String> _signs = [
    ';', ';', '; ', ';\n', "'", "'", '"', '"', '`', '[', ']', r'\', r'\', //
    r'\\', '--', '-- ', '#', '/*', '*/', r'$', r'$$', r'$a$', r'$x', '@', //
    ':', '?', '(', ')', ',', '.', '=', '*', '/', '!', '/*!', '/*!50000 ', //
    'COMMIT', 'ROLLBACK', 'rollback', 'ROLLBACK TO a', 'BEGIN', 'END', //
    'SAVEPOINT a', 'RELEASE a', 'TO', 'CREATE', 'AND CHAIN', 'E', 'U&', 'x', //
    ' ', '\n', '\r', '\t', '\u00a0', 'Ä', 'İ', '\u212a', 'ß', '😀', '0', 'a', //
  ];

  String _pieces({int most = 5, String without = ''}) {
    final text = [
      for (var i = random.nextInt(most + 1); i > 0; i--) _one(_signs),
    ].join();
    return without.isEmpty
        ? text
        : text.replaceAll(RegExp('[${RegExp.escape(without)}]'), '');
  }
}

extension on List<String> {
  List<String> get orBlank => isEmpty ? const [' '] : this;
}

/// [parts] without those that [isStill] does not need.
List<String> shortest(List<String> parts, bool Function(List<String>) isStill) {
  var best = parts;
  for (var size = max(1, best.length ~/ 2); size >= 1; size ~/= 2) {
    for (var at = 0; at < best.length;) {
      final tried = [
        ...best.take(at),
        ...best.skip(min(at + size, best.length)),
      ];
      if (isStill(tried)) {
        best = tried;
      } else {
        at += size;
      }
    }
  }
  return best;
}
