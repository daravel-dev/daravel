import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:daravel_lints/src/ignore_comments.dart';
import 'package:test/test.dart';

/// Where `// daravel-lint-ignore: <rule>` silences a finding (#511): on the
/// finding's own line, on the line above it, and, as a `//` comment on a
/// line of its own, directly above the statement that holds it (or, for a
/// finding in no statement, above the declaration that holds it).
///
/// Each row is a source as `dart format` writes it (the rows that are not
/// say so), the lines its findings are on without the comment, and the
/// lines still reported with it.
void main() {
  const sql = <LintRule>[NoSqlStringInterpolation(), NoPrintInApp()];

  void placement(
    String name,
    String source, {
    required List<int> findings,
    required List<int> reported,
    List<LintRule> rules = sql,
  }) {
    test(name, () {
      List<int> lines(String text) => [
        for (final issue in lintSource(text, 'lib/app/repo.dart', rules: rules))
          issue.line,
      ]..sort();
      expect(source, contains('daravel-lint-ignore:'));
      // The findings are there without the comment: the row tests the
      // comment, not a rule that found nothing.
      expect(
        lines(source.replaceAll('daravel-lint-ignore:', 'daravel-lint-off:')),
        findings,
        reason: 'findings without the comment',
      );
      expect(lines(source), reported, reason: 'reported with the comment');
    });
  }

  group('placements that worked before #511', () {
    placement(
      "at the end of the finding's line",
      r'''
Future<void> f(String table) async {
  await DB.raw('a $b'); // daravel-lint-ignore: no_sql_string_interpolation
}
''',
      findings: [2],
      reported: [],
    );

    placement(
      'on the line above a statement of one line',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement('DROP TABLE $table');
}
''',
      findings: [3],
      reported: [],
    );

    placement(
      'on the line above the finding, inside a call of several lines',
      r'''
Future<void> f(String table) async {
  await DB.statement(
    // daravel-lint-ignore: no_sql_string_interpolation
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'at the end of the line above the finding (not as dart format writes '
          'it: it moves the comment to a line of its own)',
      r'''
Future<void> f(String table) async {
  await DB.statement( // daravel-lint-ignore: no_sql_string_interpolation
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [3],
      reported: [],
    );

    placement(
      'several rules in one comment',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_print_in_app, no_sql_string_interpolation
  print(await DB.select('SELECT id FROM $table'));
}
''',
      findings: [3, 3],
      reported: [],
    );

    // The older placements read the whole line: the marker counts after
    // other words, in a block comment and in a comment of three slashes.
    // The placement above a statement of several lines takes none of these.
    placement(
      'on the line above the finding, after other words, in a block '
          'comment, in a comment of three slashes',
      r'''
Future<void> f(String table) async {
  // The table is a constant. daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement('DROP TABLE $table');
  /* daravel-lint-ignore: no_sql_string_interpolation */
  await DB.statement('DROP TABLE $table');

  /// daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement('DROP TABLE $table');
}
''',
      findings: [3, 5, 8],
      reported: [],
    );

    // The old placement at work, not the new one: the comment that dart
    // format moved to the end of a statement it split stands on the line
    // above the next statement's finding when that statement is one line,
    // and "the line above the finding" reads the whole line. The split
    // statement's own finding, two lines above the comment, is reported.
    placement(
      'at the end of the statement before, for a statement of one line '
          'below it (the line above the finding)',
      r'''
Future<void> up(dynamic c, String b) async {
  await DB.statement(
    'ALTER TABLE `${c.table}` DROP COLUMN `${c.column}`, DROP COLUMN x',
  ); // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement('DROP TABLE $b');
}
''',
      findings: [3, 5],
      reported: [3],
    );
  });

  group('above the statement that holds the finding', () {
    placement(
      'a call of several lines (the example of #511)',
      r'''
final class DropLegacyColumns extends Migration {
  @override
  Future<void> down() async {
    for (final c in columns) {
      if (await Schema.hasColumn(c.table, c.column)) {
        // daravel-lint-ignore: no_sql_string_interpolation
        await DB.statement(
          'ALTER TABLE `${c.table}` DROP COLUMN `${c.column}`',
        );
      }
    }
  }
}
''',
      findings: [8],
      reported: [],
    );

    placement(
      'a return statement',
      r'''
Future<void> f(String table) {
  // daravel-lint-ignore: no_sql_string_interpolation
  return DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'a local variable declaration',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  final rows = await DB.select(
    'SELECT id, name, email FROM $table WHERE active = 1',
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'an if with the finding in its condition; a statement of its body is '
          'a statement of its own',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  if ((await DB.select(
    'SELECT id FROM $table WHERE deleted_at IS NOT NULL LIMIT 1',
  )).isEmpty) {
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
  }
}
''',
      findings: [4, 7],
      reported: [7],
    );

    placement(
      'a for with the finding in its iterable; a statement of its body is '
          'a statement of its own',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  for (final row in await DB.select(
    'SELECT id, name, email FROM $table WHERE active = 1',
  )) {
    await DB.statement('DELETE FROM $table WHERE id = ?', [row]);
  }
}
''',
      findings: [4, 6],
      reported: [6],
    );

    placement(
      'a do statement, for the condition at its end',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  do {
    await step();
  } while ((await DB.select(
    'SELECT id FROM $table WHERE deleted_at IS NOT NULL',
  )).isEmpty);
}
''',
      findings: [6],
      reported: [],
    );

    placement(
      'an assert statement',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  assert(
    (await DB.select('SELECT id FROM $table WHERE deleted_at IS NOT NULL'))
        .isEmpty,
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'a yield and a yield* statement',
      r'''
Stream<Object?> f(String table) async* {
  // daravel-lint-ignore: no_sql_string_interpolation
  yield await DB.select(
    'SELECT id, name, email FROM $table WHERE active = 1 ORDER BY id',
  );
  // daravel-lint-ignore: no_sql_string_interpolation
  yield* DB.cursor(
    DB.raw('SELECT id, name, email FROM $table WHERE active = 1 ORDER BY id'),
  );
}
''',
      findings: [4, 8],
      reported: [],
    );

    placement(
      'a pattern variable declaration',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  final (rows, count) = (
    await DB.select('SELECT id, name, email FROM $table WHERE active = 1'),
    2,
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'a statement with a label on a line of its own: the comment counts '
          'between the label and the statement, not above the label',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  outer:
  for (final row in await DB.select(
    'SELECT id, name, email FROM $table WHERE active = 1',
  )) {
    break outer;
  }
  inner:
  // daravel-lint-ignore: no_sql_string_interpolation
  for (final row in await DB.select(
    'SELECT id, name, email FROM $table WHERE active = 0',
  )) {
    break inner;
  }
}
''',
      findings: [5, 12],
      reported: [5],
    );

    placement(
      'the comment gives a reason after the rule; no space after the '
          'slashes',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation (the table name is a constant of the migration)
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x5',
  );
  //daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x6',
  );
}
''',
      findings: [4, 8],
      reported: [],
    );

    placement(
      'a closure with an expression body has no statement of its own: the '
          'statement it is passed in holds the finding',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB.transaction(
    () => DB.statement('ALTER TABLE $table DROP COLUMN legacy_code'),
  );
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'the statement in a closure body, above that statement',
      r'''
Future<void> f(String table) async {
  await DB.transaction(() async {
    // daravel-lint-ignore: no_sql_string_interpolation
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
  });
}
''',
      findings: [5],
      reported: [],
    );

    placement(
      'a cascade is one statement',
      r'''
void f(Query query, String a, String b) {
  // daravel-lint-ignore: no_sql_string_interpolation
  query
    ..whereRaw('lower(email) = $a')
    ..whereRaw('lower(name) = $b');
}
''',
      findings: [4, 5],
      reported: [],
    );

    placement(
      'a chain of calls is one statement',
      r'''
Future<void> f(String a, String b) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB
      .table('users')
      .whereRaw('lower(email) = $a')
      .whereRaw('lower(name) = $b')
      .get();
}
''',
      findings: [5, 6],
      reported: [],
    );

    placement(
      'several rules in one comment',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_print_in_app, no_sql_string_interpolation
  print(
    await DB.select('SELECT name FROM $table WHERE deleted_at IS NOT NULL'),
  );
}
''',
      findings: [3, 4],
      reported: [],
    );

    placement(
      'findings of two rules in one statement, the comment names one: the '
          'answer is kept for each rule',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_print_in_app
  await DB.transaction(
    () async => print(
      await DB.select('SELECT name FROM $table WHERE deleted_at IS NULL'),
    ),
  );
}
''',
      findings: [4, 5],
      reported: [5],
    );

    placement(
      'the comment follows another comment line',
      r'''
Future<void> f(String table) async {
  // The table name comes from the migration itself.
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [5],
      reported: [],
    );

    placement(
      'only that statement: the next one is still reported',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_name, DROP COLUMN x2',
  );
}
''',
      findings: [4, 7],
      reported: [7],
    );

    placement(
      'a finding inside a string of several lines (reported at its place '
          'in the string)',
      r"""
String card(String id, String label) {
  // daravel-lint-ignore: no_inline_js_interpolation
  return '''
<div class="card">
  <button onclick="join('$id')">$label</button>
</div>
''';
}
""",
      findings: [5],
      reported: [],
      rules: const [NoInlineJsInterpolation()],
    );
  });

  group('above the declaration that holds a finding in no statement', () {
    placement(
      'a top-level variable',
      r'''
// daravel-lint-ignore: no_sql_string_interpolation
final Future<List<Object?>> rows = DB.select(
  'SELECT id, name, email FROM $usersTable WHERE active = 1',
);
''',
      findings: [3],
      reported: [],
    );

    placement(
      'a field, and only that field',
      r'''
final class Repo {
  // daravel-lint-ignore: no_sql_string_interpolation
  final Future<List<Object?>> rows = DB.select(
    'SELECT id, name, email FROM $usersTable WHERE active = 1',
  );

  final Future<List<Object?>> all = DB.select(
    'SELECT id, name, email FROM $usersTable WHERE deleted_at IS NULL',
  );
}
''',
      findings: [4, 8],
      reported: [8],
    );

    placement(
      'a method with an expression body',
      r'''
final class Repo {
  // daravel-lint-ignore: no_sql_string_interpolation
  Future<void> drop(String table) =>
      DB.statement('ALTER TABLE $table DROP COLUMN legacy_code, x');
}
''',
      findings: [4],
      reported: [],
    );

    placement(
      'a function with an expression body (a finding inside a string of '
          'several lines)',
      r"""
// daravel-lint-ignore: no_inline_js_interpolation
String link(String id) =>
    '''
<a onclick="go('$id')">Open</a>
''';
""",
      findings: [4],
      reported: [],
      rules: const [NoInlineJsInterpolation()],
    );

    placement(
      'a constructor: its initializers, not the statements of its body',
      r'''
final class Repo {
  // daravel-lint-ignore: no_sql_string_interpolation
  Repo(String table)
    : rows = DB.select('SELECT id, name, email FROM $table WHERE active = 1') {
    DB
        .statement('ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1')
        .ignore();
  }
}
''',
      findings: [4, 6],
      reported: [6],
    );

    placement(
      'an enum constant, and only that constant',
      r'''
enum Report {
  // daravel-lint-ignore: no_sql_string_interpolation
  active(
    RawExpression(
      'SELECT id, name, email FROM $usersTable WHERE active = 1 ORDER BY 1',
    ),
  ),
  all(
    RawExpression(
      'SELECT id, name, email FROM $usersTable WHERE deleted_at IS NULL',
    ),
  );

  const Report(this.sql);
  final Object sql;
}
''',
      findings: [5, 10],
      reported: [10],
    );

    placement(
      'above its first annotation, above its doc comment, and between the '
          'doc comment and the first annotation; not between two annotations',
      r'''
final class Counter {
  // daravel-lint-ignore: no_mutable_static_in_app
  @visibleForTesting
  static int hits = 0;

  // daravel-lint-ignore: no_mutable_static_in_app
  /// How many requests this isolate served.
  static int served = 0;

  /// How many requests failed.
  // daravel-lint-ignore: no_mutable_static_in_app
  @visibleForTesting
  static int failed = 0;

  /// How many requests were retried.
  @visibleForTesting
  // daravel-lint-ignore: no_mutable_static_in_app
  @protected
  static int retried = 0;
}
''',
      findings: [4, 8, 13, 19],
      reported: [19],
      rules: const [NoMutableStaticInApp()],
    );

    placement(
      'between its doc comment or its annotations and the declaration '
          'itself',
      r'''
final class Repo {
  /// The users that can sign in.
  // daravel-lint-ignore: no_sql_string_interpolation
  final Future<List<Object?>> rows = DB.select(
    'SELECT id, name, email FROM $usersTable WHERE active = 1',
  );

  @visibleForTesting
  // daravel-lint-ignore: no_sql_string_interpolation
  final Future<List<Object?>> all = DB.select(
    'SELECT id, name, email FROM $usersTable WHERE deleted_at IS NULL',
  );
}
''',
      findings: [5, 11],
      reported: [],
    );

    placement(
      'a directive, between its doc comment or its annotation and the '
          'directive itself',
      r'''
/// Reflection, for the generator.
// daravel-lint-ignore: no_dart_mirrors
import 'dart:mirrors';
@Deprecated('x')
// daravel-lint-ignore: no_dart_mirrors
import 'dart:mirrors' show reflect;

void main() {}
''',
      findings: [1, 4],
      reported: [],
      rules: const [NoDartMirrors()],
    );

    placement(
      'above its doc comment when the doc comment follows an annotation',
      r'''
final class Repo extends Base {
  @override
  // daravel-lint-ignore: no_sql_string_interpolation
  /// The users that can sign in.
  Future<List<Object?>> get rows =>
      DB.select('SELECT id, name, email FROM $usersTable WHERE active = 1');
}
''',
      findings: [6],
      reported: [],
    );

    placement(
      'above its doc comment when the doc comment stands between two '
          'annotations',
      r'''
@visibleForTesting
// daravel-lint-ignore: no_sql_string_interpolation
/// The users that can sign in.
@Deprecated('Use users')
final Future<List<Object?>> rows = DB.select(
  'SELECT id, name, email FROM $usersTable WHERE active = 1',
);
''',
      findings: [6],
      reported: [],
    );

    placement(
      'an enum constant of several lines, between its annotation and its '
          'name',
      r'''
enum Report {
  @Deprecated('Use all')
  // daravel-lint-ignore: no_sql_string_interpolation
  active(
    RawExpression(
      'SELECT id, name, email FROM $usersTable WHERE active = 1 ORDER BY 1',
    ),
  ),
  all(RawExpression('SELECT id FROM users'));

  const Report(this.sql);
  final Object sql;
}
''',
      findings: [6],
      reported: [],
    );

    placement(
      'a local function with an expression body, between its annotation '
          'and the function (the function, not the statement that declares '
          'it, holds the finding)',
      r'''
Future<void> f(String table) async {
  @pragma('vm:prefer-inline')
  // daravel-lint-ignore: no_sql_string_interpolation
  Future<Object?> rows() =>
      DB.select('SELECT id, name, email FROM $table WHERE active = 1');
  await rows();
}
''',
      findings: [5],
      reported: [],
    );
  });

  // The comment above a statement or declaration is read from the tokens:
  // a `//` comment on a line of its own that begins with the marker. A
  // line that only holds the text, or a comment that belongs to the code
  // before, silences nothing below it. Each row has the finding of the
  // statement or declaration under the text and, where there is one, the
  // finding beside the text.
  group('not honoured above a statement or declaration: not a comment of '
      'its own line', () {
    placement(
      'the comment at the end of the statement before, where dart format '
          'puts the trailing comment of a statement it splits',
      r'''
Future<void> up(dynamic c) async {
  await DB.statement(
    'ALTER TABLE `${c.table}` DROP COLUMN `${c.column}`, DROP COLUMN x',
  ); // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE `${c.table}` DROP COLUMN `${c.column}`, DROP COLUMN y',
  );
}
''',
      findings: [3, 6],
      reported: [3, 6],
    );

    placement(
      'the comment at the end of a field, above a member with an '
          'expression body',
      r'''
final class Repo {
  final a = DB.raw('$e'); // daravel-lint-ignore: no_sql_string_interpolation
  Future<void> drop(String table) =>
      DB.statement('ALTER TABLE $table DROP COLUMN legacy_code, x');
}
''',
      findings: [2, 4],
      reported: [4],
    );

    placement(
      'the comment at the end of the last statement of a block, above '
          '`} else if (`',
      r'''
Future<void> f(String table, bool skip) async {
  if (skip) {
    await DB.raw('a $b'); // daravel-lint-ignore: no_sql_string_interpolation
  } else if ((await DB.select(
    'SELECT id FROM $table WHERE deleted_at IS NOT NULL',
  )).isEmpty) {
    return;
  }
}
''',
      findings: [3, 5],
      reported: [5],
    );

    placement(
      'a comment on the last line of a block, above `} else if (`: the '
          'else-if starts after the brace, the comment stands before it',
      r'''
Future<void> f(String table, bool skip) async {
  if (skip) {
    return;
    // daravel-lint-ignore: no_sql_string_interpolation
  } else if ((await DB.select(
    'SELECT id FROM $table WHERE deleted_at IS NOT NULL',
  )).isEmpty) {
    return;
  }
}
''',
      findings: [6],
      reported: [6],
    );

    placement(
      'the comment at the end of a top-level variable, above a function '
          'with an expression body',
      r'''
final a = DB.raw('$e'); // daravel-lint-ignore: no_sql_string_interpolation
Future<void> drop(String table) =>
    DB.statement('ALTER TABLE $table DROP COLUMN legacy_code, col2');
''',
      findings: [1, 3],
      reported: [3],
    );

    placement(
      'the comment at the end of an enum constant, above the next one',
      r'''
enum Report {
  one(RawExpression('$a')), // daravel-lint-ignore: no_sql_string_interpolation
  all(
    RawExpression(
      'SELECT id, name, email FROM $usersTable WHERE deleted_at IS NULL',
    ),
  );

  const Report(this.sql);
  final Object sql;
}
''',
      findings: [2, 5],
      reported: [5],
    );

    placement(
      'a string that holds the text',
      r'''
Future<void> f(String table) async {
  log('daravel-lint-ignore: no_sql_string_interpolation');
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'the last line of a string of several lines',
      r"""
Future<void> f(String table) async {
  final help = '''
Use
daravel-lint-ignore: no_sql_string_interpolation''';
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
""",
      findings: [6],
      reported: [6],
    );

    placement(
      'a doc comment that names the syntax; a note above a doc comment '
          'that names it in a sentence',
      r'''
final class Repo {
  /// Runs raw SQL. Callers silence the lint with
  /// `// daravel-lint-ignore: no_sql_string_interpolation`.
  Future<void> drop(String table) =>
      DB.statement('ALTER TABLE $table DROP COLUMN legacy_code, x');

  // An old note: daravel-lint-ignore: no_sql_string_interpolation was used.
  /// Runs raw SQL.
  Future<void> dropAll(String table) =>
      DB.statement('ALTER TABLE $table DROP COLUMN legacy_name, x');
}
''',
      findings: [5, 10],
      reported: [5, 10],
    );

    placement(
      'code that is commented out and ends in the comment',
      r'''
Future<void> f(String table) async {
  // await DB.raw('x $table'); // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'a block comment on a line of its own',
      r'''
Future<void> f(String table) async {
  /* daravel-lint-ignore: no_sql_string_interpolation */
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x2',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'a comment of three slashes',
      r'''
Future<void> f(String table) async {
  /// daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x3',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'the comment after a block comment on the same line',
      r'''
Future<void> f(String table) async {
  /* The table is a constant. */ // daravel-lint-ignore: no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x4',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'CRLF line endings and tabs (not as dart format writes it): above '
          'the statement it counts, at the end of the statement before not',
      'Future<void> f(String table) async {\r\n'
          '\t// daravel-lint-ignore: no_sql_string_interpolation\r\n'
          '\tawait DB.statement(\r\n'
          "\t\t'DROP TABLE \$table',\r\n"
          '\t);\r\n'
          '\tawait DB.statement(\r\n'
          "\t\t'DROP TABLE \$table',\r\n"
          '\t); // daravel-lint-ignore: no_sql_string_interpolation\r\n'
          '\tawait DB.statement(\r\n'
          "\t\t'DROP TABLE \$table',\r\n"
          '\t);\r\n'
          '}\r\n',
      findings: [4, 7, 10],
      reported: [7, 10],
    );
  });

  group('not honoured', () {
    placement(
      'two lines above a statement of one line',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  final kept = <String>[];
  await DB.statement('DROP TABLE $table');
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'a blank line between the comment and the statement',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation

  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [5],
      reported: [5],
    );

    placement(
      'another comment line between the comment and the statement',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  // The table name comes from the migration itself.
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [5],
      reported: [5],
    );

    placement(
      'above the method, for the statements of its body',
      r'''
final class Repo {
  // daravel-lint-ignore: no_sql_string_interpolation
  Future<void> drop(String table) async {
    await DB.statement('DROP TABLE $table');
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
  }
}
''',
      findings: [4, 6],
      reported: [4, 6],
    );

    placement(
      'above the class, for a field',
      r'''
// daravel-lint-ignore: no_sql_string_interpolation
final class Repo {
  final Future<List<Object?>> rows = DB.select(
    'SELECT id, name, email FROM $usersTable WHERE active = 1',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      'above the statement a closure is passed in, for a statement of the '
          'closure body',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  await DB.transaction(() async {
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
  });
}
''',
      findings: [5],
      reported: [5],
    );

    placement(
      'above an if without braces, for the statement it runs',
      r'''
Future<void> f(String table, bool go) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  if (go)
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
}
''',
      findings: [5],
      reported: [5],
    );

    placement(
      'above a try, for a statement of its body',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  try {
    await DB.statement(
      'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
    );
  } on QueryException {
    rethrow;
  }
}
''',
      findings: [5],
      reported: [5],
    );

    placement(
      'above a switch, for a statement of a case',
      r'''
Future<void> f(String table, int kind) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  switch (kind) {
    case 1:
      await DB.statement(
        'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
      );
  }
}
''',
      findings: [6],
      reported: [6],
    );

    placement(
      'above an if, for the condition of its else-if',
      r'''
Future<void> f(String table, bool skip) async {
  // daravel-lint-ignore: no_sql_string_interpolation
  if (skip) {
    return;
  } else if ((await DB.select(
    'SELECT id FROM $table WHERE deleted_at IS NOT NULL',
  )).isEmpty) {
    return;
  }
}
''',
      findings: [6],
      reported: [6],
    );

    placement(
      'the name of another rule (which silences its own finding)',
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_print_in_app
  print(
    await DB.select('SELECT name FROM $table WHERE deleted_at IS NOT NULL'),
  );
}
''',
      findings: [3, 4],
      reported: [4],
    );

    placement(
      "a longer name that contains the rule's name",
      r'''
Future<void> f(String table) async {
  // daravel-lint-ignore: no_sql_string_interpolation_in_tests
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
  // daravel-lint-ignore: prefer_no_sql_string_interpolation
  await DB.statement(
    'ALTER TABLE $table DROP COLUMN legacy_name, DROP COLUMN x2',
  );
}
''',
      findings: [4, 8],
      reported: [4, 8],
    );

    placement(
      "at the end of the statement's first line, for a finding two lines "
          'below (not as dart format writes it)',
      r'''
Future<void> f(String table) async {
  await DB.statement( // daravel-lint-ignore: no_sql_string_interpolation
    // The table name comes from the migration itself.
    'ALTER TABLE $table DROP COLUMN legacy_code, DROP COLUMN x1',
  );
}
''',
      findings: [4],
      reported: [4],
    );

    placement(
      "at the end of the statement's last line, below the finding (where "
          'dart format puts the comment of a line it splits)',
      r'''
Future<void> f(String table) async {
  await DB.statement(
    'DROP TABLE $table',
  ); // daravel-lint-ignore: no_sql_string_interpolation
}
''',
      findings: [3],
      reported: [3],
    );

    placement(
      'above a block that stands for itself, for a finding in the block '
          'and in none of its statements',
      r'''
void f() {
  // daravel-lint-ignore: closing_brace
  {
    g();
  }
}
''',
      findings: [5, 6],
      reported: [5, 6],
      rules: const [_ClosingBrace()],
    );

    placement(
      'above a function, for a finding in its block and in none of its '
          'statements: a block never counts as the statement',
      r'''
// daravel-lint-ignore: closing_brace
void f() {
  g();
}
''',
      findings: [4],
      reported: [4],
      rules: const [_ClosingBrace()],
    );

    placement(
      'above an if, for a finding in its block and in none of its '
          'statements',
      r'''
void f(bool go) {
  // daravel-lint-ignore: closing_brace
  if (go) {
    g();
  }
} // daravel-lint-ignore: closing_brace
''',
      findings: [5, 6],
      reported: [5],
      rules: const [_ClosingBrace()],
    );
  });

  group('fixSource leaves alone what lintSource does not report', () {
    const source = '''
import 'package:daravel/daravel.dart';

Future<void> f(Request request) async {
  // daravel-lint-ignore: string_validation_rule
  await request.validate({
    'name': 'required',
    'email': 'email',
    'nickname': 'max:50',
  });
  await request.validate({'c': 'max:5'});
}
''';
    const rules = <LintRule>[StringValidationRule()];

    test('a comment above the statement', () {
      expect(
        [
          for (final issue in lintSource(
            source,
            'lib/app/a.dart',
            rules: rules,
          ))
            issue.line,
        ],
        [10],
      );
      final fixed = fixSource(source, 'lib/app/a.dart', rules: rules)!;
      expect(fixed.messages, ['lib/app/a.dart:10: Write as Rules.max(5)']);
      expect(fixed.source, contains("'name': 'required',"));
      expect(fixed.source, contains("'email': 'email',"));
      expect(fixed.source, contains("'nickname': 'max:50',"));
      expect(fixed.source, contains("{'c': Rules.max(5)}"));
    });
  });

  // The rows above are examples. Here the comment is put, on a line of its
  // own, before each line of a sample in turn, with a finding on every
  // token; what is silenced must be what an oracle says. The oracle finds
  // the statement or declaration of a token by walking up from the node
  // that covers it (the library reads all of them in one pass and searches
  // their ranges), and takes the comment for the one above a start when
  // no token stands between the two (the library reads the comments that
  // hang on the token).
  test('a comment before each line of a sample, a finding on each token: '
      'it silences the tokens of the next line and of the statement or '
      'declaration that starts there, and no other', () {
    final lines = _sample.split('\n');
    var silencedByHolder = 0;
    for (var at = 0; at < lines.length; at++) {
      final variant = [
        ...lines.take(at),
        '// daravel-lint-ignore: every_token',
        ...lines.skip(at),
      ].join('\n');
      final comment = at + 1; // its line, from 1
      final unit = parseString(
        content: variant,
        throwIfDiagnostics: false,
      ).unit;
      int lineOf(int offset) => unit.lineInfo.getLocation(offset).lineNumber;
      final inserted = unit.lineInfo.getOffsetOfLine(at);
      final tokens = [
        for (Token? t = unit.beginToken; t != null && !t.isEof; t = t.next) t,
      ];
      // The inserted line is the comment above [start] when the start is on
      // the next line and the token before the start ends before the
      // comment: no code stands between them, and the line is not inside a
      // string.
      bool isAbove(int start) {
        if (lineOf(start) - 1 != comment) {
          return false;
        }
        Token? before;
        for (final t in tokens) {
          if (t.offset >= start) {
            break;
          }
          before = t;
        }
        return before == null || before.end <= inserted;
      }

      final expected = <int>{};
      for (final t in tokens) {
        final above = lineOf(t.offset) - 1 == comment;
        final holder = _startsOf(unit, t.offset).any(isAbove);
        if (!above && !holder) {
          expected.add(t.offset);
        } else if (!above) {
          silencedByHolder++;
        }
      }
      final reported = {
        for (final issue in lintSource(
          variant,
          'lib/app/a.dart',
          rules: const [_EveryToken()],
        ))
          unit.lineInfo.getOffsetOfLine(issue.line - 1) + issue.column - 1,
      };
      expect(reported, expected, reason: 'the comment on line $comment');
    }
    // The oracle is not vacuous: tokens below the first line of their
    // statement or declaration were silenced.
    expect(silencedByHolder, greaterThan(200));
  });

  // The statement or declaration of an offset is searched in ranges read
  // in one pass over the unit (StatementHolders). The oracle walks up from
  // the node that covers the offset. The two must name the same node at
  // every offset, also outside the source and in sources cut off anywhere.
  test('the statement of every offset is the one a walk up from its node '
      'finds, in sources that try the lookup, whole and cut off after '
      'every character', () {
    final sources = <String, String>{'the sample': _sample};
    for (final MapEntry(key: name, value: text) in _adversarial.entries) {
      for (var cut = 0; cut <= text.length; cut++) {
        sources['$name, cut after $cut'] = text.substring(0, cut);
      }
    }
    var held = 0;
    var unparsed = 0;
    for (final MapEntry(key: name, value: source) in sources.entries) {
      final CompilationUnit unit;
      try {
        unit = parseString(content: source, throwIfDiagnostics: false).unit;
      } on AssertionError {
        // The parser fails an assertion of its own on this broken source.
        unparsed++;
        continue;
      }
      final holders = StatementHolders(unit);
      for (var offset = -2; offset <= source.length + 2; offset++) {
        final expected = _holderByWalk(unit, offset);
        if (expected != null) {
          held++;
        }
        final found = holders.of(offset);
        if (!identical(found, expected)) {
          fail(
            '$name, offset $offset of ${source.length}: the walk finds '
            '${expected.runtimeType} [${expected?.offset}, ${expected?.end}), '
            'the lookup ${found.runtimeType} '
            '[${found?.offset}, ${found?.end})',
          );
        }
      }
    }
    // Not vacuous, and nearly every broken source was read.
    expect(held, greaterThan(20000));
    expect(unparsed, lessThan(sources.length ~/ 20));
  });

  // One statement that is a chain of 2,000 calls, with a finding in each.
  // When the statement of each finding was looked up by going down the
  // chain from the unit, this took 30 s on the machine that measured it
  // (0.3 s for 500 calls, 3 s for 1,000: the cube of the length); with the
  // statements read in one pass it takes a few milliseconds there. The
  // bound is not a fixed time: it is 20 times the time of the same 2,000
  // findings in statements of their own (never dependent on nesting), plus
  // half a second for a machine that stalls. A slow machine slows both
  // sides, so the bound holds there; the old lookup missed it by more
  // than ten times.
  //
  // The findings come from a rule that reads the tokens: the rules that
  // visit the tree go as deep as the chain is long and run out of stack on
  // a chain not much longer than this one, which is not what is measured.
  test('a chain of 2,000 calls with a finding in each is linted in about '
      'the time of 2,000 statements', () {
    String chain(int calls) => [
      'Future<void> f(String a) async {',
      "  await DB.table('t')",
      for (var i = 0; i < calls; i++) "    .flagged('x \$a')",
      '    .get();',
      '}',
      '',
    ].join('\n');
    String statements(int count) => [
      'Future<void> f(String a) async {',
      for (var i = 0; i < count; i++) "  await DB.flagged('DROP \$a');",
      '}',
      '',
    ].join('\n');

    // Once each before measuring, so neither side pays for the first run.
    _time(chain(50), 50);
    _time(statements(50), 50);
    final apart = _time(statements(2000), 2000);
    final chained = _time(chain(2000), 2000);
    expect(
      chained,
      lessThan(apart * 20 + const Duration(milliseconds: 500)),
      reason: '2,000 statements took $apart, the chain $chained',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));

  // One declaration that holds 8,000 findings, with 8,000 comment lines
  // directly above it. Whether a comment above the declaration silences a
  // rule is the same for each of its findings; when the comments were read
  // again for every finding this took 9.9 s on the machine that measured
  // it (0.15 s for 1,000 and 2 s for 4,000: the square of the count), and
  // with the answer kept per declaration and rule it takes the time of the
  // declaration without the comments. The bound is relative, as above: five
  // times that time (the two sides lint the same findings, so they are
  // close) plus half a second. The declaration alone is run once
  // before it is timed: its first run is several times slower than the
  // next, which would make the bound that much wider.
  test('8,000 comment lines above a declaration with 8,000 findings: '
      'linted in about the time of the declaration alone', () {
    String declaration(int findings, {required int comments}) => [
      for (var i = 0; i < comments; i++) '// A note, line $i.',
      'final all = [',
      for (var i = 0; i < findings; i++) '  flagged($i),',
      '];',
      '',
    ].join('\n');

    _time(declaration(50, comments: 50), 50);
    _time(declaration(8000, comments: 0), 8000);
    final alone = _time(declaration(8000, comments: 0), 8000);
    final commented = _time(declaration(8000, comments: 8000), 8000);
    expect(
      commented,
      lessThan(alone * 5 + const Duration(milliseconds: 500)),
      reason: 'alone it took $alone, with the comments $commented',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}

/// The time `lintSource` takes on [source] with the rule that reports every
/// token `flagged`, which must be [findings] of them.
Duration _time(String source, int findings) {
  final watch = Stopwatch()..start();
  final issues = lintSource(
    source,
    'lib/app/a.dart',
    rules: const [_EveryName()],
  );
  watch.stop();
  expect(issues, hasLength(findings));
  return watch.elapsed;
}

/// Sources that try the lookup of the statement at an offset: ranges that
/// touch, a parent and a child with the same range, blocks in blocks,
/// statements of one character, a file without a declaration. Each is also
/// read cut off after every character, which breaks it in every place.
const _adversarial = <String, String>{
  'statements that touch': 'void f(){{}{{}}d();{}e();}',
  'empty statements': 'void f(){;; ;if(a);else;for(;;);while(a);}',
  'local functions, the range of the statement that declares them':
      'void f(){g(){}h()=>1;@a g2(){}@a /** d */ h2()=>2;}',
  'a local function with an annotation':
      "void f() {\n  @pragma('x')\n  int g([int a = 1]) => a;\n  g();\n}\n",
  'blocks in blocks': 'void f(){{{{a();}}b();}{}}',
  'directives only': "library;\nimport 'a.dart';export 'b.dart';part 'c.dart';",
  'nothing': '',
  'a comment only': '// nothing\n',
  'members that touch':
      'class A{int a=1;int b=2;A();void m(){}}enum E{a,b;const E();}'
      'mixin M{}extension X on A{}typedef T=int;int t=1;',
  'closures and collections':
      'final x=[for(var i in a)if(i)()=>{b();},(){c();}];',
  'switches':
      'void f(){switch(a){case 1:b();case 2:{c();}default:;}'
      'var y=switch(a){1=>(){d();},_=>2};}',
  'labels, loops and try':
      'void f(){l:for(;;){break l;}do{}while(a);while(a){}'
      'try{}catch(e){}finally{}}',
};

/// Statements, declarations, closures, initializers, annotations and doc
/// comments of every kind the placement rules name.
const _sample = r"""
import 'dart:async';

/// A doc comment
/// of two lines.
@Deprecated('x')
@pragma('vm:prefer-inline')
final Future<List<Object?>> rows = DB.select(
  'SELECT 1',
);

enum Kind {
  one(
    1,
  ),

  /// Two.
  two(2);

  const Kind(this.value);
  final int value;
}

final class Repo extends Base with Mixin {
  Repo(this.table, {int size = 10})
    : limit = size * 2,
      super(table) {
    start();
  }

  /// The table.
  @override
  final String table;

  @deprecated
  /// The size.
  final int size = compute(
    2,
  );

  static int hits = 0,
      misses = compute(
        1,
      );

  Future<void> run(bool go) async {
    final a = 1, b = 2;
    if (go) {
      await first(
        a,
      );
    } else if (a >
        b) {
      return;
    } else {
      second();
    }
    for (final row in await DB.select(
      'x',
    )) {
      print(row);
    }
    outer:
    while (go) {
      try {
        await DB.transaction(() async {
          await third(
            () => fourth(
              b,
            ),
          );
        });
      } on Exception catch (e) {
        log(e);
        break outer;
      } finally {
        done();
      }
    }
    switch (a) {
      case 1:
        fifth(
          a,
        );
      default:
        break;
    }
    int local(int x, [int y = 3]) {
      return x + y;
    }

    final text = switch (b) {
      1 => 'one',
      _ => 'many',
    };
    query
      ..where('a')
      ..where(
        'b',
      );
    if (go)
      sixth(
        text,
      );
    {
      seventh();
    }
    final list = [
      for (final i in [1, 2])
        if (i > 1) local(i),
    ];
    return;
  }

  String get name => '''
<a>
$table
</a>
''';
}

extension type Id(int value) {
  Id.zero() : value = 0;
}

mixin Mixin {
  void start() {}
}

typedef Callback = void Function(int);

void main(List<String> args) => runApp(
  args,
);
""";

/// Reports every token.
final class _EveryToken extends LintRule {
  const _EveryToken();

  @override
  String get name => 'every_token';

  @override
  String get description => 'Test rule.';

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {}

  @override
  void checkAt(CompilationUnit unit, void Function(int, String) report) {
    for (Token? t = unit.beginToken; t != null && !t.isEof; t = t.next) {
      report(t.offset, 'token');
    }
  }
}

/// Reports every token `flagged`, without visiting the tree.
final class _EveryName extends LintRule {
  const _EveryName();

  @override
  String get name => 'every_name';

  @override
  String get description => 'Test rule.';

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {}

  @override
  void checkAt(CompilationUnit unit, void Function(int, String) report) {
    for (Token? t = unit.beginToken; t != null && !t.isEof; t = t.next) {
      if (t.lexeme == 'flagged') {
        report(t.offset, 'name');
      }
    }
  }
}

/// The oracle: the statement or declaration that holds [offset], found by
/// walking up from the node that covers the offset (none when a block comes
/// first).
AstNode? _holderByWalk(CompilationUnit unit, int offset) {
  for (
    AstNode? node = unit.nodeCovering(offset: offset, length: 1);
    node != null && node is! Block;
    node = node.parent
  ) {
    if (node is Statement ||
        node is ClassMember ||
        node is EnumConstantDeclaration ||
        node is CompilationUnitMember ||
        node is Directive) {
      return node;
    }
  }
  return null;
}

/// The offsets at which the statement or declaration that holds [offset]
/// starts: its first token and, for a declaration, its doc comment, its
/// first annotation and its first token after them.
List<int> _startsOf(CompilationUnit unit, int offset) {
  final node = _holderByWalk(unit, offset);
  return [
    if (node != null) ...[
      node.offset,
      if (node is AnnotatedNode) ...[
        if (node.documentationComment case final comment?) comment.offset,
        if (node.metadata.isNotEmpty) node.metadata.first.offset,
        node.firstTokenAfterCommentAndMetadata.offset,
      ],
    ],
  ];
}

/// Reports the closing brace of every block: a finding that is in a block
/// and in none of its statements.
final class _ClosingBrace extends LintRule {
  const _ClosingBrace();

  @override
  String get name => 'closing_brace';

  @override
  String get description => 'Test rule.';

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {}

  @override
  void checkAt(CompilationUnit unit, void Function(int, String) report) =>
      unit.accept(_Blocks(report));
}

final class _Blocks extends RecursiveAstVisitor<void> {
  _Blocks(this.report);

  final void Function(int, String) report;

  @override
  void visitBlock(Block node) {
    report(node.rightBracket.offset, 'closing brace');
    super.visitBlock(node);
  }
}
