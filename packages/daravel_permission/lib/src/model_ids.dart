import 'package:daravel/daravel.dart';

/// A whole number as `model_id` holds it: another text (`007`, `+7`) is no
/// such number, though a database reads it as one.
final RegExp _whole = RegExp(r'^(?:0|-?[1-9][0-9]*)$');

/// A text that SQLite stores as a number in a column of numbers; it keeps
/// every other text as it is.
final RegExp _numeric = RegExp(
  r'^\s*[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\s*$',
);

/// The types of columns that hold numbers, on every database.
final RegExp _numbers = RegExp('int|serial|num|dec|real|double|float');

/// Whether [column] is one of numbers.
bool holdsNumbers(ColumnInfo column) =>
    _numbers.hasMatch(column.type.toLowerCase());

/// The tables of each database whose `model_id` is a text.
final Expando<Set<String>> _texts = Expando<Set<String>>();

/// The tables of each database that were warned about.
final Expando<Set<String>> _warned = Expando<Set<String>>();

/// Whether the `model_id` of [table] can hold [id], the key of a model.
///
/// It is a column of whole numbers unless the application made it a text.
/// A text key would be another model's there: MySQL keeps the digits it
/// begins with (`9b1deb4d-…` is 9, and so is `9c1deb4d-…`), and every
/// database takes `007` for 7. So a model with such a key holds nothing in
/// [table], whatever a comparison finds; said once in the log.
Future<bool> canHoldModelId(String table, Object? id) async {
  if (id is! String) {
    return true;
  }
  final db = DB.manager;
  final isSqlite = db.dialectOf() == .sqlite;
  // SQLite keeps a number of more than 64 bits as a double, which is that of
  // its neighbours too.
  if (_whole.hasMatch(id) && (!isSqlite || int.tryParse(id) != null)) {
    return true;
  }
  if (isSqlite && !_numeric.hasMatch(id)) {
    return true;
  }
  final texts = _texts[db] ??= <String>{};
  if (texts.contains(table)) {
    return true;
  }
  for (final column in await (await Schema.builder()).getColumns(table)) {
    if (column.name.toLowerCase() != 'model_id') {
      continue;
    }
    if (!holdsNumbers(column)) {
      texts.add(table);
      return true;
    }
    if ((_warned[db] ??= <String>{}).add(table)) {
      Log.warning('Permission: ${_cannotHold(table)}');
    }
    return false;
  }
  // Without the table, the statement that needs it says so.
  return true;
}

/// Throws [ArgumentError] when a row for the model [id] cannot be written
/// to [table] ([canHoldModelId]).
Future<void> ensureHoldsModelId(String table, Object? id) async {
  if (!await canHoldModelId(table, id)) {
    throw ArgumentError(_cannotHold(table));
  }
}

String _cannotHold(String table) =>
    '$table.model_id is a column of whole numbers, which would take the text '
    "that is the key of a model asked about for another model's key. Such a "
    'model holds nothing there and can be given nothing. Make the column a '
    "text: table.string('model_id', length: 36).change().";

/// Inserts [row] into the pivot [table] unless a unique index has it, which
/// leaves the row that is there as it is. Anything else that is wrong with
/// it is an error, which MySQL's `INSERT IGNORE` would pass over: a role
/// that is gone, a value the column cannot hold.
Future<int> insertPivot(String table, Map<String, Object?> row) =>
    DB.manager.dialectOf().isMySqlFamily
    ? DB.table(table).upsert(row, [row.keys.first], const [])
    : DB.table(table).insertOrIgnore(row);

/// Inserts [rows] by [insertPivot]: all of them, or none when one is refused.
Future<void> insertPivots(String table, List<Map<String, Object?>> rows) {
  Future<void> insert() async {
    for (final row in rows) {
      await insertPivot(table, row);
    }
  }

  return rows.length > 1 ? DB.transaction(insert) : insert();
}
