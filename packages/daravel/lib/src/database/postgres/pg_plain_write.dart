import 'pg_statement.dart';

/// Has the server choose the plan of one statement as it does by itself, on a
/// connection that has it plan each one for its values
/// (`PostgresDriver._planEachTime`): in front of the statement and before the
/// same Sync, with which it ends, whatever becomes of the statement.
///
/// `auto` and not `force_generic_plan`, for the queries of triggers and foreign
/// keys run under it too. It gives no row, so there is none to read.
///
/// Only a trigger can carry it past that Sync: one that reads the setting and
/// puts it back for the session (`set_config(..., false)`, not `SET LOCAL`).
/// The session then stays at `auto` until it is reset, as one of a client that
/// sets nothing.
final PgStatement pgPlanAsUsual = PgStatement.ofWire(
  "SELECT 1 WHERE pg_catalog.set_config('plan_cache_mode', 'auto', true) "
  'IS NULL',
);

/// A write for which one plan is as good for any values: an `INSERT` of values,
/// or an `UPDATE` or `DELETE` of the row with one primary key. To plan it each
/// time costs the server more than to run it.
final class PgPlainWrite {
  PgPlainWrite._(this.keyCheck);

  /// [sql] as one, when it is what the query builder and the models write:
  /// quoted names, placeholders, and `RETURNING` with names. Null for anything
  /// else: what is not known here is not plain.
  static PgPlainWrite? of(String sql) {
    // A longer one is an insert of very many rows; the expression below keeps
    // a place for each of them.
    if (sql.length > _longest) {
      return null;
    }
    if (_insert.hasMatch(sql)) {
      return PgPlainWrite._(null);
    }
    final match = _byColumn.firstMatch(sql);
    if (match == null) {
      return null;
    }
    final table = match.namedGroup('updated') ?? match.namedGroup('deleted')!;
    final column = match.namedGroup('key')!;
    return PgPlainWrite._(
      PgStatement.ofWire(
        'SELECT 1 FROM pg_catalog.pg_index i JOIN pg_catalog.pg_attribute a '
        'ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0] '
        'JOIN pg_catalog.pg_class t ON t.oid = i.indrelid '
        "WHERE i.indrelid = pg_catalog.to_regclass('$table') "
        'AND i.indisprimary AND i.indnkeyatts = 1 '
        // The key of a table that others inherit from does not hold in those,
        // and the write goes to them too. That of a partitioned one does.
        "AND (t.relkind = 'p' OR NOT t.relhassubclass) "
        "AND a.attname = '${column.substring(1, column.length - 1)}'",
      ),
    );
  }

  /// Gives a row when the column compared is the primary key of the table. The
  /// text does not tell, and with a column that is not, a plan for any value
  /// can take a hundred times as long. Null for an insert.
  final PgStatement? keyCheck;

  /// What [keyCheck] gave, and in which `PgStatements.generation`.
  ///
  /// When another process drops the key later, this stays as it is until this
  /// one changes a table, forgets the statement or ends. The write still finds
  /// the right rows. At worst it is as slow as with a client that sets nothing:
  /// after five runs under `auto` the server may take one plan for all values
  /// where one for each would be better.
  bool _isByKey = false;
  int _checked = -1;

  /// The server answered [keyCheck], which was sent in [generation].
  void checked(int generation, {required bool isByKey}) {
    _checked = generation;
    _isByKey = isByKey;
  }

  /// What goes in front of it in [generation]: [pgPlanAsUsual], [keyCheck] as
  /// long as that has no answer, or nothing.
  List<PgStatement> front(int generation) {
    final check = keyCheck;
    if (check != null) {
      if (_checked != generation) {
        return [check];
      }
      if (!_isByKey) {
        return const [];
      }
    }
    return _asUsual;
  }

  static final List<PgStatement> _asUsual = [pgPlanAsUsual];

  static const int _longest = 8 * 1024;

  // Without a quote or a backslash, for [keyCheck] holds them in a text.
  static const String _name = r'''"[^"'\\]+"''';
  static const String _table = '$_name(?:\\.$_name)?';
  static const String _names = '$_name(?:, $_name)*';
  static const String _value = r'(?:\$[0-9]+|NULL|TRUE|FALSE)';
  static const String _row = '\\($_value(?:, $_value)*\\)';
  static const String _returning = '(?: RETURNING $_names)?\$';

  static final RegExp _insert = RegExp(
    // Without a placeholder among its values it has one plan anyway.
    '^INSERT INTO $_table \\($_names\\) VALUES (?=[^"\$]*\\\$)'
    '$_row(?:, $_row)*$_returning',
  );
  static final RegExp _byColumn = RegExp(
    '^(?:UPDATE (?<updated>$_table) SET $_name = $_value'
    '(?:, $_name = $_value)*|DELETE FROM (?<deleted>$_table))'
    // The models write the table in front of their key.
    ' WHERE (?:$_table\\.)?(?<key>$_name) = \\\$[0-9]+$_returning',
  );
}
