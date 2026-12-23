import '../query_executor.dart' show SqlDialect;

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
    if (statements == null || statements.length != 1) {
      return false;
    }
    final words = statements.single;
    if (!const {'select', 'show', 'with'}.contains(words.first.text)) {
      return false;
    }
    for (final (i, word) in words.indexed) {
      if (word.isCalled &&
          !_reading.contains(word.text) &&
          !(dialect.isMySqlFamily ? _readingMySql : _readingPostgres).contains(
            word.text,
          )) {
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

  /// Whether a transaction that is open when [sql] is sent is still open after
  /// it, so that all of it goes with the connection. A `COMMIT` ends it, and
  /// on MySQL and MariaDB every change of the schema does.
  static bool leavesTransactionOpen(String sql, SqlDialect dialect) {
    final statements = _statements(sql, dialect);
    if (statements == null) {
      return false;
    }
    if (statements.length == 1 && statements.single.first.text == 'rollback') {
      return true;
    }
    return statements.every((words) {
      final first = words.first.text;
      if (!dialect.isMySqlFamily) {
        return !const {
          'commit', 'end', 'rollback', 'abort', 'prepare', //
        }.contains(first);
      }
      return _onRows.contains(first) ||
          const {'savepoint', 'release', 'do', 'explain'}.contains(first) ||
          // MariaDB's `SET STATEMENT … FOR` runs another statement.
          first == 'set' &&
              !words.any((word) => word.text == 'statement') &&
              !sql.toLowerCase().contains('autocommit');
    });
  }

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
    final text = sql.toLowerCase();
    final isMySql = dialect.isMySqlFamily;
    final statements = <List<_Word>>[];
    var words = <_Word>[];
    var hasOther = false;
    var at = 0;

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
          final end = text.indexOf('\n', i);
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
        return null;
      }
      at = start;
      if (at >= text.length) {
        break;
      }
      final char = text[at];
      switch (char) {
        case ';':
          if (words.isEmpty && hasOther) {
            return null;
          }
          if (words.isNotEmpty) {
            statements.add(words);
          }
          words = [];
          hasOther = false;
          at++;
        case "'" || '"' || '`':
          final end = _quoted(text, at);
          if (end == null) {
            return null;
          }
          at = end;
          hasOther = true;
          // A function whose name is quoted.
          final next = skipBlank(at);
          if (next == null || char != "'" && text.startsWith('(', next)) {
            // After `INSERT INTO "orders"` it is the list of the columns.
            words.add(const _Word('', isCalled: true));
          }
        case '#' when isMySql:
          return null;
        case r'$':
          // `$1`, or the start of a text of PostgreSQL.
          final digits = RegExp(r'\d+').matchAsPrefix(text, at + 1);
          if (digits == null) {
            return null;
          }
          at = digits.end;
          hasOther = true;
        default:
          final match = _word.matchAsPrefix(text, at);
          if (match == null) {
            // A number with its letters (`1e5`), or one sign.
            at = RegExp(r'[0-9][\w.]*').matchAsPrefix(text, at)?.end ?? at + 1;
            // The query builder's unions begin with a parenthesis.
            hasOther = hasOther || char != '(';
            continue;
          }
          at = match.end;
          final next = skipBlank(at);
          if (next == null) {
            return null;
          }
          final isMember = match.start > 0 && text[match.start - 1] == '.';
          words.add(
            _Word(
              // `audit.count(…)` is not the server's `count`.
              isMember ? '' : match[0]!,
              isCalled: text.startsWith('(', next),
            ),
          );
      }
    }
    if (words.isNotEmpty) {
      statements.add(words);
    } else if (hasOther) {
      return null;
    }
    return statements.isEmpty ? null : statements;
  }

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
