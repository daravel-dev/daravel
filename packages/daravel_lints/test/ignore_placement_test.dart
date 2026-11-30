import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:test/test.dart';

/// Where `// daravel-lint-ignore: <rule>` silences a finding (#511): on the
/// finding's own line, on the line above it, and on the line above the
/// statement that holds it (or, for a finding in no statement, above the
/// declaration that holds it).
///
/// Each row is a source as `dart format` writes it (two rows say that
/// theirs is not), the lines its findings are on without the comment, and
/// the lines still reported with it.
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
      'an else-if is a statement of its own: its first line is the line of '
          'its `if`',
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
  // token; what is silenced must be what an oracle says, which finds the
  // statement or declaration of a token by the ranges of the nodes (the
  // library walks up from the node that covers the token).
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
      final holders = _Holders();
      unit.accept(holders);
      final expected = <int>{};
      for (Token? t = unit.beginToken; t != null && !t.isEof; t = t.next) {
        final above = lineOf(t.offset) - 1 == comment;
        final holder = holders
            .startsOf(t.offset)
            .any((start) => lineOf(start) - 1 == comment);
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
}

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

/// The oracle: every node that can hold a finding, and for an offset the
/// offsets its holder starts at (none when the innermost is a block).
final class _Holders extends GeneralizingAstVisitor<void> {
  final List<AstNode> nodes = [];

  @override
  void visitNode(AstNode node) {
    if (node is Statement ||
        node is ClassMember ||
        node is EnumConstantDeclaration ||
        node is CompilationUnitMember ||
        node is Directive) {
      nodes.add(node);
    }
    super.visitNode(node);
  }

  List<int> startsOf(int offset) {
    AstNode? innermost;
    // Parents come before their children: of two nodes with the same
    // range, the later one is the inner one.
    for (final node in nodes) {
      if (node.offset <= offset &&
          offset < node.end &&
          (innermost == null || node.length <= innermost.length)) {
        innermost = node;
      }
    }
    return [
      if (innermost != null && innermost is! Block) ...[
        innermost.offset,
        if (innermost is AnnotatedNode) ...[
          if (innermost.metadata.isNotEmpty) innermost.metadata.first.offset,
          innermost.firstTokenAfterCommentAndMetadata.offset,
        ],
      ],
    ];
  }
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
