import '../query_executor.dart' show SqlDialect;
import 'transaction_effect.dart';

/// What a statement whose answer was lost can have done, as far as its text
/// says. Asked only once the connection is gone, and careful in one
/// direction: what cannot be read for certain may have written. Not exported
/// from the barrel.
abstract final class SqlEffect {
  /// Whether [sql] only reads: one `SELECT`, `SHOW` or `WITH` that writes
  /// nowhere and calls no function but the known ones, for a function of the
  /// application may write.
  static bool onlyReads(String sql, SqlDialect dialect) {
    final statements = _statements(sql, dialect);
    return statements != null &&
        statements.length == 1 &&
        _onlyReads(statements.single, dialect);
  }

  static bool _onlyReads(List<_Word> words, SqlDialect dialect) {
    if (!const {'select', 'show', 'with'}.contains(words.first.text)) {
      return false;
    }
    for (final (i, word) in words.indexed) {
      if (word.isCalled &&
          !_reading.contains(word.text) &&
          !(switch (dialect) {
            SqlDialect.sqlite => _readingSqlite,
            SqlDialect.postgres => _readingPostgres,
            SqlDialect.mysql || SqlDialect.mariadb => _readingMySql,
          }).contains(word.text)) {
        return false;
      }
      if (_writing.contains(word.text)) {
        return false;
      }
      if (word.text == 'update' && !_isLock(words, i)) {
        return false;
      }
    }
    return true;
  }

  /// Whether [sql], which ran in no transaction or in one that commits, saved
  /// something as far as its text says. Not so for a savepoint, or a setting of
  /// the session.
  static bool saves(String sql, SqlDialect dialect) {
    if (_plainWord(sql)
        case 'insert' || 'update' || 'delete' || 'replace' || 'merge') {
      return true; // Some are very long.
    }
    final statements = _statements(sql, dialect);
    if (statements == null || statements.length != 1) {
      return true;
    }
    final words = statements.single;
    return switch (words.first.text) {
      'savepoint' || 'release' || 'rollback' => false,
      'set' =>
        words.skip(1).firstOrNull?.text == 'statement' ||
            words.any((word) => word.isCalled) ||
            onTransaction(sql, dialect, isScript: false).maySave,
      _ => !_onlyReads(words, dialect),
    };
  }

  /// Whether [sql], which ran in no transaction or in one that commits, may
  /// have saved something although it failed: a script whose statements before
  /// that are done, or a procedure. PostgreSQL runs a script in a transaction,
  /// unless it has a `COMMIT`.
  static bool failsInPart(String sql, SqlDialect dialect) {
    if (_plainWord(sql) != null && !sql.contains(';')) {
      return false;
    }
    final isPostgres = dialect == SqlDialect.postgres;
    final statements = _statements(sql, dialect);
    if (statements == null || statements.length > 1) {
      return !isPostgres || onTransaction(sql, dialect, isScript: true).maySave;
    }
    return switch (statements.single.first.text) {
      'call' => true,
      'execute' => !isPostgres,
      'do' => isPostgres && sql.toLowerCase().contains('commit'),
      _ => false,
    };
  }

  /// Whether the `UPDATE` at [at] is the lock of a read: `FOR UPDATE` or
  /// `FOR NO KEY UPDATE`. `key` is also the name of a column, `for` is not.
  static bool _isLock(List<_Word> words, int at) =>
      at >= 1 && words[at - 1].text == 'for' ||
      at >= 3 &&
          words[at - 1].text == 'key' &&
          words[at - 2].text == 'no' &&
          words[at - 3].text == 'for';

  /// Whether nothing is left of [sql] when the server says that it ended it:
  /// one statement on rows. A script or a procedure may have committed before,
  /// and so may a change of the schema.
  static bool isAllOrNothing(String sql, SqlDialect dialect) {
    final statements = _statements(sql, dialect);
    return statements != null &&
        statements.length == 1 &&
        _onRows.contains(statements.single.first.text);
  }

  /// Whether nothing of a transaction that is open when [sql] is sent is saved
  /// by it, so that all of it goes with the connection. A `COMMIT` ends it, and
  /// on MySQL and MariaDB every change of the schema does.
  static bool leavesTransactionOpen(String sql, SqlDialect dialect) =>
      !onTransaction(sql, dialect, isScript: true).maySave;

  /// See [TransactionEffect.of].
  static TransactionEffect onTransaction(
    String sql,
    SqlDialect dialect, {
    required bool isScript,
  }) {
    if (!isScript && _plainWord(sql) != null) {
      return TransactionEffect.none; // Nearly all, and some are long.
    }
    final (statements, :isCertain) = _read(sql, dialect);
    if (statements.isEmpty || isScript && !isCertain) {
      return TransactionEffect.unknown;
    }
    // Of one statement its first word says it, though a text in it is one that
    // cannot be read.
    final effects = [
      for (final words in isScript ? statements : statements.take(1))
        _effectOf(
          words,
          sql,
          dialect,
          isCertain: isCertain || statements.length > 1,
        ),
    ];
    if (effects.length == 1) {
      return effects.single;
    }
    if (effects.contains(TransactionEffect.rollsBack) ||
        !dialect.isMySqlFamily && effects.any((effect) => effect.maySave) ||
        effects.contains(TransactionEffect.unknown) &&
            effects.any((effect) => effect.commits)) {
      // What comes after it in the script runs outside or begins another.
      return TransactionEffect.mayReplace;
    }
    return effects.reduce((a, b) => a.index > b.index ? a : b);
  }

  /// The first statement of [sql] that ends the transaction it is sent in, or
  /// may; null when none does. With [isScript] the text may hold several.
  static TransactionEnd? firstEnd(
    String sql,
    SqlDialect dialect, {
    required bool isScript,
  }) {
    if (_plainWord(sql) != null && (!isScript || !sql.contains(';'))) {
      return null; // Nearly all, and some are long.
    }
    final (statements, :isCertain) = _read(sql, dialect);
    TransactionEnd? possible;
    for (final (i, words)
        in (isScript ? statements : statements.take(1)).indexed) {
      final isRead = isCertain || i + 1 < statements.length;
      final [first, ...rest] = [for (final word in words) word.text];
      if (first == 'rollback' || first == 'abort') {
        if (_effectOf(words, sql, dialect, isCertain: isRead) !=
            TransactionEffect.none) {
          return TransactionEnd(
            rollback: [
              first,
              ...rest.takeWhile(_ofRollback.contains),
            ].join(' ').toUpperCase(),
            isCertain: isRead,
            isFirst: i == 0,
          );
        }
        continue;
      }
      // What follows is the body of what it makes, or of a block.
      final holdsOthers =
          (first == 'create' || first == 'alter') &&
              rest.any(_withBody.contains) ||
          first == 'begin' && rest.firstOrNull == 'not';
      if (!holdsOthers &&
          (first == 'commit' ||
              first == 'end' ||
              dialect.isMySqlFamily &&
                  (first == 'begin' ||
                      first == 'start' && rest.firstOrNull == 'transaction' ||
                      _changingSchema.contains(first) &&
                          !rest.contains('temporary')))) {
        return TransactionEnd(isCertain: isRead, isFirst: i == 0);
      }
      if (_effectOf(words, sql, dialect, isCertain: isRead) !=
          TransactionEffect.none) {
        possible ??= TransactionEnd(isCertain: false, isFirst: i == 0);
      }
      if (holdsOthers) {
        break;
      }
    }
    return possible;
  }

  static const Set<String> _ofRollback = {
    'work', 'transaction', 'and', 'no', 'chain', 'release', //
  };

  static const Set<String> _withBody = {
    'procedure', 'function', 'trigger', 'event', 'package', //
  };

  static const Set<String> _changingSchema = {
    'create', 'alter', 'drop', 'truncate', 'rename', //
  };

  /// The first word of [sql] when it is one of [_onRows], with nothing but
  /// spaces before it and one after it. Asked for each statement of a
  /// transaction, so without a regular expression; null says nothing.
  static String? _plainWord(String sql) {
    var at = 0;
    while (at < sql.length && sql.codeUnitAt(at) <= 0x20) {
      at++;
    }
    if (at == sql.length) {
      return null;
    }
    final word = switch (sql.codeUnitAt(at) | 0x20) {
      0x73 => _isWordAt(sql, at, 'select') ? 'select' : 'show',
      0x75 => 'update',
      0x69 => 'insert',
      0x64 => 'delete',
      0x77 => 'with',
      0x72 => 'replace',
      0x76 => 'values',
      0x6d => 'merge',
      _ => null,
    };
    return word != null && _isWordAt(sql, at, word) ? word : null;
  }

  /// Whether [word], in lower case, stands at [at] in any case, and a space
  /// after it.
  static bool _isWordAt(String sql, int at, String word) {
    final end = at + word.length;
    if (end >= sql.length || sql.codeUnitAt(end) > 0x20) {
      return false;
    }
    for (var i = 0; i < word.length; i++) {
      // Only a letter becomes a small letter by this bit.
      if (sql.codeUnitAt(at + i) | 0x20 != word.codeUnitAt(i)) {
        return false;
      }
    }
    return true;
  }

  /// That of the statement with [words], one of [sql].
  static TransactionEffect _effectOf(
    List<_Word> words,
    String sql,
    SqlDialect dialect, {
    required bool isCertain,
  }) {
    final first = words.first.text;
    bool has(String word) => words.any((one) => one.text == word);
    bool names(String word) => sql.toLowerCase().contains(word);
    if (first == 'rollback' || first == 'abort') {
      // `ROLLBACK TO SAVEPOINT a`, `ROLLBACK WORK TO a`.
      final next = words.skip(1).map((word) => word.text);
      return next.firstOrNull == 'to' || next.skip(1).firstOrNull == 'to'
          ? TransactionEffect.none
          : isCertain
          ? TransactionEffect.rollsBack
          : TransactionEffect.unknown;
    }
    if (first == 'commit' || first == 'end') {
      // MySQL's `completion_type` may make a chain of any.
      return dialect.isMySqlFamily || !isCertain || has('chain')
          ? TransactionEffect.mayReplace
          : TransactionEffect.mayCommit;
    }
    if (!dialect.isMySqlFamily) {
      // Not even a procedure can end the transaction it is called in, and
      // PREPARE TRANSACTION leaves it to be committed by anybody.
      return first == 'prepare' &&
              (isCertain ? has('transaction') : names('transaction'))
          ? TransactionEffect.mayCommit
          : TransactionEffect.none;
    }
    if (first == 'set' &&
        words.length > 1 &&
        words[1].text == 'statement' &&
        isCertain) {
      // MariaDB's `SET STATEMENT … FOR` runs another statement.
      final at = words.indexWhere((word) => word.text == 'for');
      return at < 0 ||
              at + 1 >= words.length ||
              words.take(at).any((word) => word.text == 'select')
          ? TransactionEffect.unknown
          : _effectOf(words.sublist(at + 1), sql, dialect, isCertain: true);
    }
    if (first == 'set') {
      return !isCertain && names('statement')
          ? TransactionEffect.unknown
          : names('autocommit')
          ? TransactionEffect.mayReplace
          : names('password')
          ? TransactionEffect.mayCommit
          : TransactionEffect.none;
    }
    return _onRows.contains(first) || _harmlessMySql.contains(first)
        ? TransactionEffect.none
        : _committingMySql.contains(first)
        ? TransactionEffect.mayCommit
        : _replacingMySql.contains(first)
        ? TransactionEffect.mayReplace
        : TransactionEffect.unknown;
  }

  static const Set<String> _replacingMySql = {'begin', 'start', 'xa'};

  static const Set<String> _harmlessMySql = {
    'savepoint',
    'release',
    'do',
    'explain',
    'describe',
    'desc',
    'use',
  };

  /// What commits before it does its work, and so also when it fails.
  static const Set<String> _committingMySql = {
    'create', 'alter', 'drop', 'truncate', 'rename', 'analyze', 'optimize', //
    'check', 'checksum', 'repair', 'grant', 'revoke', 'lock', 'unlock', //
    'flush', 'reset', 'load', 'cache', 'install', 'uninstall',
  };

  static const Set<String> _onRows = {
    'select', 'show', 'with', 'values', 'insert', 'update', 'delete', //
    'replace', 'merge',
  };

  static const Set<String> _writing = {
    'insert', 'delete', 'merge', 'into', 'call', 'execute', 'commit', //
    'truncate', 'create', 'alter', 'drop',
  };

  /// What may stand before a parenthesis in a statement that only reads: words
  /// of the language, types, and functions of the servers that write nothing.
  static const Set<String> _reading = {
    // The language.
    'select', 'from', 'where', 'and', 'or', 'not', 'in', 'exists', 'as', //
    'on', 'join', 'using', 'any', 'all', 'some', 'over', 'filter', 'by', //
    'union', 'intersect', 'except', 'having', 'between', 'like', 'when', //
    'then', 'else', 'case', 'distinct', 'lateral', 'values', 'row', //
    'limit', 'offset', 'is', 'group', 'interval',
    // Types.
    'char', 'varchar', 'binary', 'decimal', 'numeric', 'float', 'time', //
    'timestamp', 'bit',
    // Aggregates and windows.
    'count', 'sum', 'min', 'max', 'avg', 'stddev', 'variance', //
    'row_number', 'rank', 'dense_rank', 'percent_rank', 'ntile', 'lag', //
    'lead', 'first_value', 'last_value',
    // Values and text.
    'coalesce', 'nullif', 'greatest', 'least', 'cast', 'abs', 'round', //
    'floor', 'ceil', 'ceiling', 'mod', 'power', 'sqrt', 'sign', //
    'lower', 'upper', 'trim', 'ltrim', 'rtrim', 'length', 'char_length', //
    'octet_length', 'concat', 'concat_ws', 'substring', 'substr', 'left', //
    'right', 'replace', 'position', 'lpad', 'rpad', 'reverse', 'repeat', //
    'md5', 'now', 'current_timestamp', 'extract', 'version',
  };

  /// Those of MySQL and MariaDB. Elsewhere the name is free for a function of
  /// the application.
  static const Set<String> _readingMySql = {
    'regexp', 'rlike', 'xor', 'div', 'datetime', 'varbinary', 'vector', //
    'group_concat', 'json_arrayagg', 'json_objectagg', 'any_value', //
    'ifnull', 'if', 'convert', 'rand', 'instr', 'locate', 'hex', 'match', //
    'against', 'curdate', 'curtime', 'utc_timestamp', 'date', 'year', //
    'month', 'week', 'day', 'hour', 'minute', 'second', 'date_format', //
    'date_add', 'date_sub', 'datediff', 'timestampdiff', 'unix_timestamp', //
    'from_unixtime', 'json_extract', 'json_unquote', 'json_contains', //
    'json_contains_path', 'json_length', 'json_value', 'json_object', //
    'json_array', 'json_type', 'database', 'schema', 'sleep',
  };

  /// Those of PostgreSQL.
  static const Set<String> _readingSqlite = {
    'materialized', 'group_concat', 'string_agg', 'total', 'ifnull', 'iif', //
    'if', 'typeof', 'instr', 'printf', 'format', 'hex', 'unhex', 'quote', //
    'random', 'randomblob', 'zeroblob', 'unicode', 'char', 'likely', //
    'unlikely', 'glob', 'changes', 'total_changes', 'last_insert_rowid', //
    'date', 'time', 'datetime', 'julianday', 'unixepoch', 'strftime', //
    'timediff', 'json', 'jsonb', 'json_array', 'json_array_length', //
    'json_each', 'json_tree', 'json_extract', 'json_object', 'json_patch', //
    'json_quote', 'json_remove', 'json_replace', 'json_set', 'json_type', //
    'json_valid', 'json_group_array', 'json_group_object', //
  };

  static const Set<String> _readingPostgres = {
    'ilike', 'within', 'materialized', 'array', 'similar', 'to', //
    'character', 'varying', 'timestamptz', //
    'bool_and', 'bool_or', 'every', 'string_agg', 'array_agg', 'json_agg', //
    'jsonb_agg', 'json_object_agg', 'jsonb_object_agg', //
    'random', 'btrim', 'strpos', 'split_part', 'date', 'date_trunc', //
    'date_part', 'age', 'to_char', 'to_date', 'to_timestamp', //
    'to_tsvector', 'to_tsquery', 'plainto_tsquery', 'phraseto_tsquery', //
    'websearch_to_tsquery', 'ts_rank', 'ts_rank_cd', //
    'json_array_length', 'jsonb_array_length', 'json_build_object', //
    'jsonb_build_object', 'jsonb_typeof', 'row_to_json', 'to_json', //
    'to_jsonb', 'unnest', 'generate_series', 'current_database', //
    'current_schema', 'pg_sleep',
  };

  static final RegExp _word = RegExp(r'[a-z_\u0080-\uffff][\w$\u0080-\uffff]*');

  /// The unquoted words of each statement of [sql] in lower case, or null
  /// when it is not certain where a text or a comment in it ends, which the
  /// settings of the session decide too.
  static List<List<_Word>>? _statements(String sql, SqlDialect dialect) {
    final (statements, :isCertain) = _read(sql, dialect);
    return isCertain && statements.isNotEmpty ? statements : null;
  }

  /// The words of [_statements] up to where they stop being certain.
  static (List<List<_Word>>, {bool isCertain}) _read(
    String sql,
    SqlDialect dialect,
  ) {
    final text = sql.toLowerCase();
    final isMySql = dialect.isMySqlFamily;
    final statements = <List<_Word>>[];
    var words = <_Word>[];
    // Whether the last sign was a dot: `audit . count(…)` is not the server's
    // `count`.
    var isMember = false;
    var at = 0;

    (List<List<_Word>>, {bool isCertain}) end({required bool isCertain}) =>
        ([...statements, if (words.isNotEmpty) words], isCertain: isCertain);

    /// After blanks and comments; null for a comment that may be more.
    int? skipBlank(int from) {
      var i = from;
      while (i < text.length) {
        if (text.codeUnitAt(i) <= 0x20) {
          i++;
        } else if (text.startsWith('--', i)) {
          // Two minus signs to MySQL when no blank follows.
          if (isMySql && i + 2 < text.length && text.codeUnitAt(i + 2) > 0x20) {
            return null;
          }
          // A carriage return ends it too on PostgreSQL.
          final end = text.indexOf(isMySql ? '\n' : _lineEnd, i);
          i = end < 0 ? text.length : end + 1;
        } else if (text.startsWith('/*', i)) {
          final end = text.indexOf('*/', i + 2);
          // `/*!` and `/*M!` are run, and PostgreSQL's comments nest.
          if (end < 0 ||
              text.startsWith('!', i + 2) ||
              text.startsWith('m!', i + 2) ||
              text.substring(i + 2, end).contains('/*')) {
            return null;
          }
          i = end + 2;
        } else {
          break;
        }
      }
      return i;
    }

    while (true) {
      final start = skipBlank(at);
      if (start == null) {
        return end(isCertain: false);
      }
      at = start;
      if (at >= text.length) {
        return end(isCertain: true);
      }
      final char = text[at];
      final wasDot = isMember;
      isMember = char == '.';
      if (char == ';') {
        if (words.isNotEmpty) {
          statements.add(words);
        }
        words = [];
        at++;
        continue;
      }
      if (_word.matchAsPrefix(text, at) case final match?) {
        at = match.end;
        final next = skipBlank(at);
        words.add(
          _Word(
            wasDot ? '' : match[0]!,
            isCalled: next == null || text.startsWith('(', next),
          ),
        );
        continue;
      }
      // The query builder's unions begin with a parenthesis; else a statement
      // begins with a word.
      if (words.isEmpty && char != '(') {
        return end(isCertain: false);
      }
      switch (char) {
        case "'" || '"' || '`':
          final close = _quoted(text, at);
          if (close == null) {
            return end(isCertain: false);
          }
          at = close;
          // A function whose name is quoted.
          final next = skipBlank(at);
          if (next == null || char != "'" && text.startsWith('(', next)) {
            // After `INSERT INTO "orders"` it is the list of the columns.
            words.add(const _Word('', isCalled: true));
          }
        case '#' when isMySql:
          return end(isCertain: false);
        case r'$':
          // `$1`, or a text of PostgreSQL between two `$tag$`.
          final close =
              RegExp(r'\d+').matchAsPrefix(text, at + 1)?.end ??
              (isMySql ? null : _dollarQuoted(sql, text, at));
          if (close == null) {
            return end(isCertain: false);
          }
          at = close;
        default:
          // A number with its letters (`1e5`), or one sign.
          at = _number.matchAsPrefix(text, at)?.end ?? at + 1;
      }
    }
  }

  static final RegExp _lineEnd = RegExp(r'[\r\n]');
  static final RegExp _number = RegExp(r'[0-9][\w.]*');
  static final RegExp _dollarTag = RegExp(
    r'\$(?:[a-z_\u0080-\uffff][\w\u0080-\uffff]*)?\$',
  );

  /// The end of the text that `$$` or `$tag$` opens at [start] in [text], which
  /// is [sql] in lower case, or null when it is not certain.
  static int? _dollarQuoted(String sql, String text, int start) {
    final tag = _dollarTag.matchAsPrefix(text, start)?[0];
    if (tag == null ||
        // `$A$` does not end what `$a$` began.
        tag.length > 2 &&
            {for (final one in _sameTag(tag).allMatches(sql)) one[0]}.length >
                1) {
      return null;
    }
    final end = text.indexOf(tag, start + tag.length);
    return end < 0 ? null : end + tag.length;
  }

  static RegExp _sameTag(String tag) =>
      RegExp(RegExp.escape(tag), caseSensitive: false);

  /// The end of what is quoted at [start] in [text], or null when that is not
  /// certain: a backslash before a quote is one more letter, or not, as the
  /// session has it.
  static int? _quoted(String text, int start) {
    final quote = text[start];
    var at = start + 1;
    while (true) {
      final end = text.indexOf(quote, at);
      if (end < 0 || text[end - 1] == r'\' && end - 1 > start) {
        return null;
      }
      if (!text.startsWith(quote, end + 1)) {
        return end + 1;
      }
      at = end + 2;
    }
  }
}

/// A word of a statement, `''` for one whose name says nothing, and whether a
/// parenthesis follows it.
final class _Word {
  const _Word(this.text, {required this.isCalled});

  final String text;
  final bool isCalled;
}

/// A statement that ends the transaction it is sent in ([SqlEffect.firstEnd]).
final class TransactionEnd {
  /// One that rolls back is named by [rollback].
  const TransactionEnd({
    required this.isCertain,
    required this.isFirst,
    this.rollback,
  });

  /// The words of a `ROLLBACK`, in capitals; null for what commits.
  final String? rollback;

  /// Whether the transaction has ended for certain once the text has run.
  final bool isCertain;

  /// Whether no other statement stands before it.
  final bool isFirst;
}
