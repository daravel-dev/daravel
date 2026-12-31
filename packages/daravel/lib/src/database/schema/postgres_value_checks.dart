import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../query_executor.dart';
import 'blueprint.dart';

/// Brings the `CHECK` of an `enumeration` in step with a changed column on
/// PostgreSQL, where the values are a constraint of the table and not part
/// of the column's type: `ALTER COLUMN ... TYPE` leaves the old list in
/// force. (Laravel's `PostgresGrammar` writes the check behind the type
/// there, which PostgreSQL refuses as a syntax error.)
///
/// `CREATE TABLE` and `ADD COLUMN` write the check without a name, so what
/// can be replaced is told by four things together: the column has the type
/// of an `enumeration` (`VARCHAR(255)`), the check reads this column only,
/// it is a plain list of values, and it has the name PostgreSQL gives a
/// check without one. Any other constraint is the application's and stays.
///
/// A list the application added to such a column with a raw `ADD CHECK` and
/// no name is the same to the last byte of the catalog, and goes as well:
/// a list that goes without another in its place, or as a second one beside
/// that of the column, is told ([notices]).
final class PostgresValueChecks {
  /// The checks of the tables [grammar] writes for, over [_executor].
  PostgresValueChecks(this._executor, this.grammar);

  final QueryExecutor _executor;

  /// The grammar quoting names and values.
  final SchemaGrammar grammar;

  /// What to tell the person who runs the migration once the statements of
  /// [plan] have run: a line for each list that was dropped with none in its
  /// place, or beside the one that was replaced, with the statement that puts
  /// it back.
  final List<String> notices = [];

  /// The `ALTER TABLE` statements to run right after the columns of [plan]
  /// are renamed, before anything that may be refused.
  final List<String> renames = [];

  /// The `ALTER TABLE` statements to run after those of [blueprint]: one
  /// for each changed column whose check must go, come or be replaced. Read
  /// before the change, while a column renamed by it still has the name its
  /// check was made from.
  Future<List<String>> plan(Blueprint blueprint) async {
    final before = <String, String>{};
    for (final (from, to) in blueprint.renameColumns) {
      // One after another: `from` may be a name this change gave itself.
      before[to] = before.remove(from) ?? from;
    }
    before.removeWhere((to, from) => to == from);
    final table = grammar.wrap(blueprint.table);
    final statements = <String>[];
    Set<String>? names;
    Future<Set<String>> taken() async =>
        names ??= await _names(blueprint.table);
    // A renamed column keeps the check under its old name, by which no later
    // change would know it, nor this one when it is run again after a later
    // statement was refused.
    Future<String> renamed(String name, String column) async {
      final next = automaticNames(
        blueprint.table,
        column,
      ).firstWhere((await taken()).add);
      renames.add(
        'ALTER TABLE $table RENAME CONSTRAINT ${_quote(name)} '
        'TO ${_quote(next)}',
      );
      return next;
    }

    for (final MapEntry(key: to, value: from) in before.entries) {
      if (!blueprint.changedColumns.any((column) => column.name == to)) {
        for (final name in (await _ours(blueprint.table, from)).keys) {
          await renamed(name, to);
        }
      }
    }
    for (final column in blueprint.changedColumns) {
      final old = await _ours(
        blueprint.table,
        before[column.name] ?? column.name,
      );
      final wanted = column.type == ColumnType.enumeration
          ? column.allowed
          : null;
      // The names the database knew them by, for the one who reads.
      final known = {for (final name in old.keys) name: name};
      final renamedFrom = before[column.name];
      if (renamedFrom != null && old.isNotEmpty) {
        for (final name in [...old.keys]) {
          final next = await renamed(name, column.name);
          old[next] = old.remove(name)!;
          known[next] = known.remove(name)!;
        }
      }
      if (wanted != null &&
          old.length == 1 &&
          _same(old.values.single, wanted)) {
        continue;
      }
      // One statement, so that a row outside the new list, which PostgreSQL
      // refuses here, leaves the old check in force without a transaction.
      final actions = [
        for (final name in old.keys) 'DROP CONSTRAINT ${_quote(name)}',
        if (wanted != null) 'ADD ${_check(column.name, wanted)}',
      ];
      if (actions.isNotEmpty) {
        statements.add('ALTER TABLE $table ${actions.join(', ')}');
      }
      // The first is the one an `enumeration` came with, which the new list
      // replaces; a further one was added by hand.
      final gone = wanted == null
          ? old.entries
          : old.entries.skip(1).where((list) => !_same(list.value, wanted));
      for (final MapEntry(key: name, value: values) in gone) {
        final check = _check(column.name, values);
        final own = ownNames(
          blueprint.table,
          column.name,
        ).firstWhere((await taken()).add);
        final from = renamedFrom == null ? '' : ' (renamed from $renamedFrom)';
        notices.add(
          'PostgreSQL: change() of ${blueprint.table}.${column.name}$from '
          'dropped the constraint ${_quote(known[name]!)}, $check. To keep '
          'it, put it back in a new migration after this one, not in one '
          'that has run: '
          'ALTER TABLE $table ADD CONSTRAINT ${_quote(own)} $check;',
        );
      }
    }
    return statements;
  }

  /// The `ALTER TABLE` statements to run once the table [from] is renamed to
  /// [to]: its checks have names made from [from], by which no later change
  /// would know them. Read before it is renamed.
  Future<List<String>> planRename(String from, String to) async {
    final rows = await _executor.select(
      'SELECT c.conname::text AS name, a.attname::text AS col, '
      'pg_get_constraintdef(c.oid) AS definition '
      'FROM pg_constraint c JOIN pg_attribute a '
      'ON a.attrelid = c.conrelid AND c.conkey = ARRAY[a.attnum] '
      "AND format_type(a.atttypid, a.atttypmod) = 'character varying(255)' "
      r'WHERE c.conrelid = to_regclass($1::text) '
      "AND c.contype = 'c' AND c.coninhcount = 0 ORDER BY c.conname",
      <Object?>[grammar.wrap(from)],
    );
    final names = rows.isEmpty ? const <String>{} : await _names(from);
    return [
      for (final row in rows)
        if ((row['name'], row['col'])
            case (final String name, final String column)
            when listedValues('${row['definition']}', column) != null &&
                automaticNames(from, column).contains(name))
          'ALTER TABLE ${grammar.wrap(to)} RENAME CONSTRAINT ${_quote(name)} '
              'TO ${_quote(automaticNames(to, column).firstWhere(names.add))}',
    ];
  }

  /// The names of all constraints of [table].
  Future<Set<String>> _names(String table) async => {
    for (final row in await _executor.select(
      'SELECT conname::text AS name FROM pg_constraint '
      r'WHERE conrelid = to_regclass($1::text)',
      <Object?>[grammar.wrap(table)],
    ))
      '${row['name']}',
  };

  /// The checks of [column] that a schema builder wrote: name → values.
  Future<Map<String, List<String>>> _ours(String table, String column) async {
    final rows = await _executor.select(
      'SELECT c.conname::text AS name, '
      'pg_get_constraintdef(c.oid) AS definition '
      'FROM pg_constraint c JOIN pg_attribute a '
      r'ON a.attrelid = c.conrelid AND a.attname = $2::text '
      "AND format_type(a.atttypid, a.atttypmod) = 'character varying(255)' "
      // Found as `ALTER TABLE` finds the table.
      r'WHERE c.conrelid = to_regclass($1::text) '
      "AND c.contype = 'c' AND c.conkey = ARRAY[a.attnum] "
      // One inherited from a parent table can only be dropped there.
      'AND c.coninhcount = 0 ORDER BY c.conname',
      <Object?>[grammar.wrap(table), column],
    );
    final names = automaticNames(table, column);
    final ours = <String, List<String>>{};
    for (final row in rows) {
      final values = listedValues('${row['definition']}', column);
      if (values != null && names.contains(row['name'])) {
        ours['${row['name']}'] = values;
      }
    }
    return ours;
  }

  String _check(String column, List<String> values) =>
      'CHECK (${grammar.wrap(column)} IN '
      '(${values.map(grammar.literal).join(', ')}))';

  static bool _same(List<String> a, List<String> b) =>
      a.toSet().length == b.toSet().length && a.toSet().containsAll(b);

  static String _quote(String name) => '"${name.replaceAll('"', '""')}"';

  /// The names PostgreSQL chooses for a check of [column] written without
  /// one (`ChooseConstraintName`): `<table>_<column>_check`, the longer of
  /// the two cut until the name has 63 bytes, and `check1`, `check2`, ...
  /// when it is taken.
  static Set<String> automaticNames(String table, String column) => {
    for (var n = 0; n < 100; n++)
      _automaticName(table, column, n == 0 ? 'check' : 'check$n'),
  };

  /// The names offered for a list that is put back: not an automatic one, by
  /// which the next change would drop it again. One that PostgreSQL would cut
  /// has a hash of the whole name, so that two columns with the same long
  /// beginning do not get the same.
  static Iterable<String> ownNames(String table, String column) sync* {
    final hash = sha1.convert(utf8.encode('$table.$column')).toString();
    for (var n = 0; ; n++) {
      final label = n == 0 ? 'values' : 'values$n';
      final name = '${table}_${column}_$label';
      yield name.length <= 63
          ? name
          : _automaticName(table, column, '${hash.substring(0, 8)}_$label');
    }
  }

  static String _automaticName(String table, String column, String label) {
    // Names are ASCII here ([SchemaGrammar.wrap]): a character is a byte.
    var first = min(table.length, 63);
    var second = min(column.length, 63);
    while (first + second > 63 - label.length - 2) {
      first > second ? first-- : second--;
    }
    return '${table.substring(0, first)}_${column.substring(0, second)}'
        '_$label';
  }

  /// The values of [definition] (`pg_get_constraintdef`) when it says no
  /// more than that [column] is one of a list of strings, else null. A type
  /// is in quotes when the server's `quote_all_identifiers` is on.
  static List<String>? listedValues(String definition, String column) {
    final name = '(?:${RegExp.escape(column)}|"${RegExp.escape(column)}")';
    const cast = r'(?:::"?[a-z ]+"?(?:\(\d+\))?)?';
    const value = "\\(?E?'(?:[^']|'')*'$cast\\)?$cast";
    final match = RegExp(
      '^CHECK \\(+$name\\)?(?:::"?text"?)? = '
      '(?:ANY \\(+ARRAY\\[($value(?:, $value)*)\\]\\)*(?:::"?text"?\\[\\])?|'
      '($value))\\)+\$',
    ).firstMatch(definition);
    final list = match?.group(1) ?? match?.group(2);
    return list == null
        ? null
        : [
            for (final item in RegExp("(E?)'((?:[^']|'')*)'").allMatches(list))
              _unquote(item.group(2)!, escaped: item.group(1)!.isNotEmpty),
          ];
  }

  static String _unquote(String body, {required bool escaped}) {
    final text = body.replaceAll("''", "'");
    return escaped ? text.replaceAll(r'\\', r'\') : text;
  }
}
