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
  /// unless it has a `COMMIT`. SQLite keeps the rows of an `INSERT OR FAIL`
  /// before the one that failed.
  static bool failsInPart(String sql, SqlDialect dialect) {
    if (dialect == SqlDialect.sqlite && _orFail.hasMatch(sql)) {
      return true;
    }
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

  /// Also in a text or a comment, where it does no harm: a write is then taken
  /// for one that may have saved something.
  static final RegExp _orFail = RegExp(r'\bor\s+fail\b', caseSensitive: false);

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
    final (statements, :isCertain, restAt: _, ended: _) = _read(sql, dialect);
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

  /// Whether [sql] can neither end a transaction nor begin one, as its first
  /// word says: nearly all can not, and some are long. [isScript] as in
  /// [endSteps].
  static bool isPlain(String sql, {required bool isScript}) =>
      _plainWord(sql) != null && (!isScript || !sql.contains(';'));

  /// What each statement of [sql] does to the transaction it is sent in. With
  /// [isScript] the text may hold several.
  ///
  /// Where the text cannot be read any further, the last one stands for all
  /// that is left ([EndSteps.rest]).
  static EndSteps endSteps(
    String sql,
    SqlDialect dialect, {
    required bool isScript,
  }) {
    final (statements, :isCertain, :restAt, :ended) = _read(sql, dialect);
    final steps = <EndStep>[];
    var isInBody = false;
    for (final (i, words)
        in (isScript ? statements : statements.take(1)).indexed) {
      if (isInBody) {
        // The body of a trigger or a function, up to its END.
        isInBody = words.first.text != 'end';
        continue;
      }
      final isRead = isCertain || i < ended;
      if (!isRead && isScript) {
        break;
      }
      if (!dialect.isMySqlFamily && _makesBody(words, dialect)) {
        isInBody = true;
        steps.add(const EndStep(EndStepKind.none));
        continue;
      }
      steps.add(_stepOf(words, sql, dialect, isCertain: isRead));
    }
    if (!isCertain && (isScript || statements.isEmpty)) {
      final rest = sql.substring(restAt);
      steps.add(
        EndStep(
          _rollingBack.hasMatch(rest)
              ? EndStepKind.mayEnd
              : dialect.isMySqlFamily
              ? EndStepKind.maySave
              : EndStepKind.none,
          // Elsewhere one with nothing open undoes nothing.
          hasRollback:
              dialect == SqlDialect.postgres && EndSteps._hasRollback(rest),
          mayChain: dialect.isMySqlFamily && EndSteps._mayChain(rest),
        ),
      );
      return EndSteps(steps, rest: rest);
    }
    return EndSteps(
      dialect.isMySqlFamily
          ? [
              ..._withoutBlocks(steps, statements),
              if (isScript && _isComment(sql.substring(restAt), dialect))
                const EndStep(EndStepKind.none),
            ]
          : steps,
      // `ROLLBACK /*!50000 AND CHAIN */`.
      rest: !isCertain && dialect.isMySqlFamily && statements.length == 1
          ? sql.substring(restAt)
          : null,
    );
  }

  /// Whether [text], all that is behind the last statement of a script, is
  /// nothing but comments: MySQL and MariaDB answer that as one more.
  static bool _isComment(String text, SqlDialect dialect) {
    if (!_openingComment.hasMatch(text)) {
      return false;
    }
    final (statements, :isCertain, restAt: _, ended: _) = _read(text, dialect);
    return isCertain && statements.isEmpty;
  }

  static final RegExp _openingComment = RegExp(r'^\s*(?:#|--|/\*)');

  /// Whether a statement of [words] is about something that has statements of
  /// its own, which do not run now.
  static bool _makesProgram(List<_Word> words) {
    final [first, ...rest] = [for (final word in words) word.text];
    return (first == 'create' || first == 'alter') && _holdsStatements(rest);
  }

  /// Whether they are here, up to an `END`.
  static bool _makesBody(List<_Word> words, SqlDialect dialect) =>
      _makesProgram(words) &&
      (dialect == SqlDialect.postgres
          // Else the body is a text, and `begin` the name of something.
          ? words.indexed.any(
              (one) =>
                  one.$2.text == 'begin' &&
                  !one.$2.isWithin &&
                  _textAt(words, one.$1 + 1) == 'atomic' &&
                  _textAt(words, one.$1 + 2) != 'end',
            )
          : words.any((word) => word.text == 'begin'));

  static String? _textAt(List<_Word> words, int index) =>
      index < words.length ? words[index].text : null;

  /// [steps] of MySQL or MariaDB, with one step for each block: a procedure
  /// that is made, or `BEGIN NOT ATOMIC ... END` and `IF ... END IF` of
  /// MariaDB. One without a word that rolls back can only save.
  static List<EndStep> _withoutBlocks(
    List<EndStep> steps,
    List<List<_Word>> statements,
  ) {
    if (steps.length < statements.length) {
      return steps;
    }
    final result = <EndStep>[];
    var depth = 0;
    for (final (i, words) in statements.indexed) {
      final step = steps[i];
      if (depth > 0) {
        depth += _depthOf(words, 0);
        if (result.last.kind == EndStepKind.maySave && _mayRollBack(words)) {
          result.last = EndStep(EndStepKind.mayEnd, name: result.last.name);
        }
      } else if (_makesProgram(words)) {
        depth = _depthOf(words, _bodyIn(words));
        result.add(EndStep(EndStepKind.changesSchema, name: step.name));
      } else {
        depth = step.kind == EndStepKind.begins ? 0 : _depthOf(words, 0);
        result.add(
          depth > 0 && !_mayRollBack(words)
              ? EndStep(EndStepKind.maySave, name: step.name)
              : step,
        );
      }
      if (depth < 0) {
        break;
      }
    }
    return depth == 0 ? result : _withoutUnread(steps, statements);
  }

  static bool _mayRollBack(List<_Word> words) =>
      words.any((word) => _wordsBack.contains(word.text));

  /// How many blocks the statement of a program opens, or closes when it is
  /// less than 0, that stands at [from] in [words].
  static int _depthOf(List<_Word> words, int from) {
    var depth = 0;
    var at = from;
    int behind(Set<String> ends) {
      final end = words.indexWhere((word) => ends.contains(word.text), at);
      return end < 0 ? words.length : end + 1;
    }

    while (at < words.length) {
      if (_textAt(words, at + 1) == ':') {
        at += 2; // Its label.
        continue;
      }
      switch (words[at].text) {
        case 'begin' || 'loop' || 'repeat':
          depth++;
          at++;
        case 'if' || 'case' || 'while' || 'for':
          depth++;
          at = behind(const {'then', 'do'});
        case 'elseif' || 'when':
          at = behind(const {'then'});
        case 'else' || 'not' || 'atomic' || ':':
          at++;
        case 'declare' when words.any((word) => word.text == 'handler'):
          at = behind(const {'begin'});
          depth += at < words.length || words.last.text == 'begin' ? 1 : 0;
        case 'end' || 'until':
          return depth - 1;
        default:
          return depth;
      }
    }
    return depth;
  }

  /// Where the body begins in [words], a `CREATE` of a procedure and the like,
  /// if it is a block; else behind them.
  static int _bodyIn(List<_Word> words) {
    for (var i = 1; i < words.length; i++) {
      final word = words[i];
      if (word.isWithin || _beforeName.contains(words[i - 1].text)) {
        continue;
      }
      if (_blocks.contains(word.text)) {
        return i;
      }
      if (_withoutBlock.contains(word.text)) {
        break;
      }
    }
    return words.length;
  }

  static const Set<String> _blocks = {
    'begin', 'if', 'case', 'loop', 'repeat', 'while', //
  };

  /// Before a name, a type or `IF NOT EXISTS`.
  static const Set<String> _beforeName = {
    'procedure', 'function', 'trigger', 'event', 'on', 'follows', //
    'precedes', 'returns', 'character', //
  };

  /// In a body of one statement.
  static const Set<String> _withoutBlock = {
    'set', 'return', 'select', 'call', 'with', 'into', 'from', 'values', //
  };

  /// [_withoutBlocks] where it is not plain which `END` belongs to which: one
  /// step from the first to the last of them.
  static List<EndStep> _withoutUnread(
    List<EndStep> steps,
    List<List<_Word>> statements,
  ) {
    final last = statements.lastIndexWhere(
      (words) => words.first.text == 'end',
    );
    if (last < 0) {
      return steps;
    }
    final first = steps.indexWhere(
      (step) =>
          step.kind == EndStepKind.mayEnd || step.kind == EndStepKind.maySave,
    );
    final from = first < 0 || first > last ? 0 : first;
    return [
      ...steps.take(from),
      EndStep(
        _makesProgram(statements[from]) ||
                !statements.getRange(from, last + 1).any(_mayRollBack)
            ? EndStepKind.maySave
            : EndStepKind.mayEnd,
        name: steps[from].name,
      ),
      ...steps.skip(last + 1),
    ];
  }

  /// That of the statement with [words], one of [sql].
  static EndStep _stepOf(
    List<_Word> words,
    String sql,
    SqlDialect dialect, {
    required bool isCertain,
  }) {
    final isMySql = dialect.isMySqlFamily;
    final [first, ...rest] = [for (final word in words) word.text];
    final named = rest.takeWhile(_ofEnd.contains).toList();
    // Only words that this knows: nothing of a text goes into an error.
    final name = [first, ...named].join(' ').toUpperCase();
    final chains = named.contains('chain') && !named.contains('no');
    if (first == 'rollback' || first == 'abort') {
      return switch (_effectOf(words, sql, dialect, isCertain: isCertain)) {
        TransactionEffect.none => EndStep(
          EndStepKind.goesBack,
          savepoint: rest.lastOrNull,
        ),
        TransactionEffect.rollsBack => EndStep(
          chains ? EndStepKind.rollsBackAndBegins : EndStepKind.rollsBack,
          name: name,
        ),
        _ => EndStep(
          EndStepKind.mayEnd,
          name: name,
          mayChain: isMySql && EndSteps._mayChain(sql),
        ),
      };
    }
    if (first == 'commit' || first == 'end' && !isMySql) {
      return EndStep(
        !isCertain
            ? EndStepKind.maySave
            : chains
            ? EndStepKind.savesAndBegins
            : EndStepKind.saves,
        name: name,
      );
    }
    if (first == 'begin' && rest.firstOrNull != 'not' ||
        first == 'start' && rest.firstOrNull == 'transaction') {
      return EndStep(EndStepKind.begins, name: name);
    }
    if (dialect == SqlDialect.sqlite) {
      return switch (first) {
        'savepoint' => EndStep(
          EndStepKind.setsSavepoint,
          savepoint: rest.lastOrNull,
        ),
        'release' => EndStep(
          EndStepKind.releases,
          name: 'RELEASE',
          savepoint: rest.lastOrNull,
        ),
        _ => const EndStep(EndStepKind.none),
      };
    }
    if (isMySql &&
        isCertain &&
        _changingSchema.contains(first) &&
        !rest.contains('temporary') &&
        !_makesBody(words, dialect)) {
      return EndStep(EndStepKind.changesSchema, name: first.toUpperCase());
    }
    final effect = _effectOf(words, sql, dialect, isCertain: isCertain);
    return effect == TransactionEffect.none
        ? const EndStep(EndStepKind.none)
        : EndStep(
            // `BEGIN NOT ATOMIC` runs a block, and XA can roll back.
            effect.commits &&
                    first != 'begin' &&
                    !(first == 'xa' && rest.contains('rollback'))
                ? EndStepKind.maySave
                : EndStepKind.mayEnd,
            name: first.toUpperCase(),
          );
  }

  /// The words of what can roll back.
  static const Set<String> _wordsBack = {
    'rollback', 'abort', 'call', 'execute', //
  };

  static final RegExp _rollingBack = RegExp(
    '\\b(?:${_wordsBack.join('|')})\\b',
    caseSensitive: false,
  );

  static const Set<String> _ofEnd = {
    'work', 'transaction', 'and', 'no', 'chain', 'release', //
  };

  /// Whether what a `CREATE` or `ALTER` with [rest] behind it is about has
  /// statements of its own: a word behind that, `event`, may be a column.
  static bool _holdsStatements(List<String> rest) => _withBody.contains(
    rest.contains('definer')
        ? rest.firstWhere(
            (word) => word == 'view' || _withBody.contains(word),
            orElse: () => '',
          )
        : rest.where((word) => !_beforeKind.contains(word)).firstOrNull,
  );

  static const Set<String> _withBody = {
    'procedure', 'function', 'trigger', 'event', 'package', //
  };

  static const Set<String> _beforeKind = {
    'or', 'replace', 'temporary', 'temp', 'aggregate', 'constraint', //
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
      // `ROLLBACK TO SAVEPOINT a`, `ROLLBACK WORK TO a`, and SQLite's
      // `ROLLBACK TRANSACTION name TO a`.
      final next = words.skip(1).map((word) => word.text);
      return next.take(dialect == SqlDialect.sqlite ? 3 : 2).contains('to')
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
    final (statements, :isCertain, restAt: _, ended: _) = _read(sql, dialect);
    return isCertain && statements.isNotEmpty ? statements : null;
  }

  /// The words of [_statements] up to where they stop being certain, and where
  /// the statement begins in which they do, or what is behind the last.
  static (List<List<_Word>>, {bool isCertain, int restAt, int ended}) _read(
    String sql,
    SqlDialect dialect,
  ) {
    // SQLite has `Ä` and `ä` as two names.
    final text = dialect == SqlDialect.sqlite && _notAscii.hasMatch(sql)
        ? sql.replaceAllMapped(_capitals, (some) => some[0]!.toLowerCase())
        : sql.toLowerCase();
    final isMySql = dialect.isMySqlFamily;
    final statements = <List<_Word>>[];
    var words = <_Word>[];
    // Whether the last sign was a dot: `audit . count(…)` is not the server's
    // `count`.
    var isMember = false;
    var parentheses = 0;
    var at = 0;

    var restAt = 0;

    (List<List<_Word>>, {bool isCertain, int restAt, int ended}) end({
      required bool isCertain,
    }) => (
      [...statements, if (words.isNotEmpty) words],
      isCertain: isCertain,
      restAt: restAt,
      ended: statements.length,
    );

    /// After blanks and comments; null for a comment that may be more.
    int? skipBlank(int from) {
      var i = from;
      while (i < text.length) {
        if (text.codeUnitAt(i) <= 0x20 ||
            // A byte order mark, as an editor puts it in front of a dump.
            text.codeUnitAt(i) == 0xfeff && dialect == SqlDialect.sqlite) {
          i++;
        } else if (isMySql && text.startsWith('#', i)) {
          final end = text.indexOf('\n', i);
          i = end < 0 ? text.length : end + 1;
        } else if (text.startsWith('--', i)) {
          // Two minus signs to MySQL when no blank follows.
          if (isMySql && i + 2 < text.length && text.codeUnitAt(i + 2) > 0x20) {
            return null;
          }
          // A carriage return ends it too, but on PostgreSQL only.
          final end = text.indexOf(
            dialect == SqlDialect.postgres ? _lineEnd : '\n',
            i,
          );
          i = end < 0 ? text.length : end + 1;
        } else if (text.startsWith('/*', i)) {
          final end = dialect == SqlDialect.postgres
              ? _commentEnd(text, i)
              : text.indexOf('*/', i + 2) + 2;
          if (end < 2 && dialect == SqlDialect.sqlite) {
            return text.length; // It needs no end there.
          }
          // `/*!` and `/*M!` are run.
          if (end < 2 ||
              isMySql &&
                  (text.startsWith('!', i + 2) ||
                      text.startsWith('m!', i + 2) ||
                      text.substring(i + 2, end - 2).contains('/*'))) {
            return null;
          }
          i = end;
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
        if (parentheses > 0 && _makesRule(words, dialect)) {
          at++; // Between the actions of the rule, which do not run now.
          continue;
        }
        at++;
        if (words.isNotEmpty) {
          statements.add(words);
          restAt = at;
        }
        words = [];
        parentheses = 0;
        continue;
      }
      if (_word.matchAsPrefix(text, at) case final match?) {
        at = match.end;
        if (dialect == SqlDialect.postgres &&
            match[0] == 'e' &&
            text.startsWith("'", at)) {
          final close = _escaped(text, at);
          if (close == null) {
            return end(isCertain: false);
          }
          at = close;
          continue;
        }
        final next = skipBlank(at);
        words.add(
          _Word(
            wasDot ? '' : match[0]!,
            isCalled: next == null || text.startsWith('(', next),
            isWithin: parentheses > 0,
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
        case '[' when dialect == SqlDialect.sqlite:
          final close = char == '['
              ? _behind(text, ']', at)
              : _quoted(text, at, dialect);
          if (close == null) {
            return end(isCertain: false);
          }
          if (dialect == SqlDialect.sqlite &&
              _onSavepoints.contains(words.firstOrNull?.text) &&
              _beforeSavepoint.contains(words.last.text)) {
            final name = text.substring(at + 1, close - 1);
            // Brackets know no doubled sign.
            words.add(
              _Word(char == '[' ? name : name.replaceAll('$char$char', char)),
            );
          }
          at = close;
          // A function whose name is quoted.
          final next = skipBlank(at);
          if (next == null || char != "'" && text.startsWith('(', next)) {
            // After `INSERT INTO "orders"` it is the list of the columns.
            words.add(const _Word('', isCalled: true));
          }
        case r'$' || '@' || ':' when dialect == SqlDialect.sqlite:
          final close = _parameter.matchAsPrefix(text, at)?.end;
          if (close == null) {
            return end(isCertain: false);
          }
          at = close;
        case r'$':
          // `$1`, or a text of PostgreSQL between two `$tag$`.
          final close =
              RegExp(r'\d+').matchAsPrefix(text, at + 1)?.end ??
              (isMySql ? null : _dollarQuoted(sql, text, at));
          if (close == null) {
            return end(isCertain: false);
          }
          at = close;
        case ':' when isMySql && !text.startsWith('=', at + 1):
          words.add(const _Word(':')); // Behind a label.
          at++;
        default:
          parentheses += switch (char) {
            '(' => 1,
            ')' => -1,
            _ => 0,
          };
          // A number with its letters (`1e5`), or one sign.
          at = _number.matchAsPrefix(text, at)?.end ?? at + 1;
      }
    }
  }

  /// The end of the [sign] that comes first behind [start]; null when none does.
  static int? _behind(String text, String sign, int start) {
    final at = text.indexOf(sign, start);
    return at < 0 ? null : at + sign.length;
  }

  /// The end of the comment that begins at [start]: PostgreSQL's nest. 0 when
  /// it has none.
  static int _commentEnd(String text, int start) {
    var depth = 0;
    for (final sign in _commentSign.allMatches(text, start)) {
      depth += sign[0] == '/*' ? 1 : -1;
      if (depth == 0) {
        return sign.end;
      }
    }
    return 0;
  }

  /// SQLite's `$name`, `@name` and `:name`, with what may follow a name of Tcl.
  static final RegExp _parameter = RegExp(
    r'[$@:](?:[\w$\u0080-\uffff]|::)+(?:\([^\t\n\f\r )]*\))?',
  );

  static const Set<String> _onSavepoints = {'savepoint', 'release', 'rollback'};

  /// The words that the name of a savepoint follows, which may be quoted.
  static const Set<String> _beforeSavepoint = {'savepoint', 'release', 'to'};

  static final RegExp _notAscii = RegExp(r'[^\x00-\x7f]');
  static final RegExp _capitals = RegExp('[A-Z]+');

  /// Whether [words] begin PostgreSQL's `CREATE RULE`, which can have several
  /// statements in parentheses.
  static bool _makesRule(List<_Word> words, SqlDialect dialect) =>
      dialect == SqlDialect.postgres &&
      words.firstOrNull?.text == 'create' &&
      words
              .skip(1)
              .where((word) => !_beforeKind.contains(word.text))
              .firstOrNull
              ?.text ==
          'rule';

  static final RegExp _commentSign = RegExp(r'/\*|\*/');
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
  /// session has it. Two of them are the same to both, and SQLite and names
  /// know none.
  static int? _quoted(String text, int start, SqlDialect dialect) {
    final quote = text[start];
    final mayEscape = switch (dialect) {
      SqlDialect.sqlite => false,
      SqlDialect.postgres => quote == "'",
      SqlDialect.mysql || SqlDialect.mariadb => quote != '`',
    };
    var at = start + 1;
    while (true) {
      final end = text.indexOf(quote, at);
      if (end < 0) {
        return null;
      }
      if (mayEscape) {
        var from = end;
        while (from - 1 > start && text[from - 1] == r'\') {
          from--;
        }
        if ((end - from).isOdd) {
          return null;
        }
      }
      if (!text.startsWith(quote, end + 1)) {
        return end + 1;
      }
      at = end + 2;
    }
  }

  /// The end of PostgreSQL's `E'...'`, whose quote is at [start] in [text]: a
  /// backslash takes the next letter along, whatever the session has. Null when
  /// it has none.
  static int? _escaped(String text, int start) {
    var at = start + 1;
    while (at < text.length) {
      if (text[at] == r'\') {
        at += 2;
      } else if (text[at] != "'") {
        at++;
      } else if (text.startsWith("'", at + 1)) {
        at += 2;
      } else {
        return at + 1;
      }
    }
    return null;
  }
}

/// A word of a statement, `''` for one whose name says nothing, and whether a
/// parenthesis follows it, or is open around it.
final class _Word {
  const _Word(this.text, {this.isCalled = false, this.isWithin = false});

  final String text;
  final bool isCalled;
  final bool isWithin;
}

/// What a statement does to the transaction it is sent in, as its text says
/// ([SqlEffect.endSteps]).
enum EndStepKind {
  /// Nothing.
  none,

  /// `COMMIT`; with none open it does nothing.
  saves,

  /// `COMMIT AND CHAIN`.
  savesAndBegins,

  /// `ROLLBACK`.
  rollsBack,

  /// `ROLLBACK AND CHAIN`.
  rollsBackAndBegins,

  /// `ROLLBACK TO` a savepoint.
  goesBack,

  /// `BEGIN`: MySQL and MariaDB commit what is open first.
  begins,

  /// A `CREATE` and the like on MySQL and MariaDB: it commits what is open.
  changesSchema,

  /// SQLite's `SAVEPOINT`, which begins a transaction where none is open.
  setsSavepoint,

  /// SQLite's `RELEASE`, which saves and ends the transaction that a savepoint
  /// began.
  releases,

  /// It may end the transaction, and saves it then.
  maySave,

  /// It may end the transaction in either way: a procedure, or what cannot be
  /// read.
  mayEnd,
}

/// One statement of [EndSteps].
final class EndStep {
  /// See the fields.
  const EndStep(
    this.kind, {
    this.name,
    this.savepoint,
    this.hasRollback = false,
    this.mayChain = false,
  });

  final EndStepKind kind;

  /// Its words in capitals; null when they cannot be read.
  final String? name;

  /// The savepoint it sets, releases or goes back to, in lower case; null when
  /// it cannot be read. Not for an error: the application has named it.
  final String? savepoint;

  /// Whether this is text that cannot be read, in which a `ROLLBACK` seems to
  /// stand as a statement: the last end, also with nothing open before it.
  final bool hasRollback;

  /// Whether this is text that cannot be read, in which a `ROLLBACK AND CHAIN`
  /// seems to stand: a transaction is open before that and behind it, and not
  /// the same.
  final bool mayChain;

  /// Whether it neither ends a transaction nor begins one.
  bool get endsNothing =>
      kind == EndStepKind.none || kind == EndStepKind.goesBack;

  /// Whether a transaction may be open behind it that was not before.
  bool get mayBegin => switch (kind) {
    EndStepKind.savesAndBegins ||
    EndStepKind.rollsBackAndBegins ||
    EndStepKind.begins ||
    EndStepKind.setsSavepoint ||
    EndStepKind.maySave ||
    EndStepKind.mayEnd => true,
    _ => false,
  };

  /// Whether it can end a transaction in a way that saves nothing.
  bool get mayRollBack => switch (kind) {
    EndStepKind.rollsBack ||
    EndStepKind.rollsBackAndBegins ||
    EndStepKind.mayEnd => true,
    _ => false,
  };
}

/// See [SqlEffect.endSteps].
final class EndSteps {
  /// See the fields.
  const EndSteps(this.all, {this.rest});

  /// One for each statement, without those that are empty; a last one for
  /// [rest].
  final List<EndStep> all;

  /// What could not be read; null when all was.
  final String? rest;

  /// Whether none of [all] ends a transaction or begins one.
  bool get endNothing => all.every((step) => step.endsNothing);

  /// How many of [all] stand for one statement each.
  int get read => all.length - (rest == null ? 0 : 1);

  /// That of the statement at [index], when it was read.
  EndStep? at(int index) => index < read ? all[index] : null;

  /// Whether the statement at [index] went back to a savepoint only, when the
  /// server has answered it with the tag of a `ROLLBACK`. Null when nobody can
  /// say.
  bool? isRollbackTo(int index) {
    if (at(index) case final step?) {
      return step.kind == EndStepKind.goesBack;
    }
    // Mostly all that are left are of one kind.
    final kinds = {
      for (final one in _rollback.allMatches(rest ?? '')) one[1] != null,
    };
    return kinds.length == 1 ? kinds.single : null;
  }

  /// Whether a transaction may be open behind [rest] that was not before it.
  bool get restMayBegin => _opening.hasMatch(rest ?? '');

  /// Whether [rest] looks as if it rolled back and began another transaction,
  /// so that one is open before it and after it.
  bool get mayReplace => _isBehindRollback(_opening, rest ?? '');

  /// The same in one statement, where the state behind each is known.
  static bool _mayChain(String text) => _isBehindRollback(_chain, text);

  static bool _hasRollback(String text) => _isBehindRollback(_any, text);

  /// Whether [what] stands behind a `ROLLBACK` that is not one to a savepoint.
  static bool _isBehindRollback(RegExp what, String text) {
    for (final one in _rollback.allMatches(text)) {
      if (one[1] == null) {
        return what.hasMatch(text.substring(one.end));
      }
    }
    return false;
  }

  /// A `ROLLBACK` at the begin of a statement: behind the end of another or of
  /// a comment, or within a comment that MySQL runs. Group 1 is there for one
  /// that goes back to a savepoint; one behind a comment in a comment does not
  /// count as that, for PostgreSQL has another end for it than MySQL.
  static final RegExp _rollback = RegExp(
    r'(?:^|;|\*/|[\r\n]|/\*M?!\d*)\s*(?:rollback|abort)\b'
    '($_blank+(?:(?:work|transaction)$_blank+)?to\\b)?',
    caseSensitive: false,
  );

  static const String _blank =
      r'(?:\s|/\*(?:[^*/]|\*(?!/)|/(?!\*))*\*/|(?:--|#)[^\r\n]*[\r\n])';

  /// Wherever it stands, and also as `NO CHAIN`: a semicolon or a `no` before it
  /// may be one of a comment, for this is about a text that cannot be read.
  static final RegExp _chain = RegExp(r'\bchain\b', caseSensitive: false);

  static final RegExp _any = RegExp('');

  static final RegExp _opening = RegExp(
    r'\b(?:chain|begin|start|savepoint)\b',
    caseSensitive: false,
  );
}
