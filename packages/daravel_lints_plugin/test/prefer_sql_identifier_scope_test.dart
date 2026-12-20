// test_reflective_loader runs the methods named test_..., so they cannot be
// lowerCamelCase.
// ignore_for_file: non_constant_identifier_names

import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:daravel_lints_plugin/daravel_lints_plugin.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';
import 'package:test/test.dart';

import 'support/daravel_package.dart';

/// `prefer_sql_identifier` in the editor goes by the element a name refers
/// to, not by any declaration of that name in the file, and accepts
/// `X.cols.c` only when `cols` is a static const field and `c` a
/// `ModelColumn` (#737).
void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(PreferSqlIdentifierScopeTest);
  });
}

@reflectiveTest
class PreferSqlIdentifierScopeTest extends AnalysisRuleTest {
  @override
  void setUp() {
    rule = DaravelAnalysisRule.preferSqlIdentifier(ModelIndexCache());
    daravelPackage.forEach(newPackage('daravel').addFile);
    super.setUp();
    // Same names as the framework's, in a library of the application.
    newFile('$testPackageRootPath/lib/src/lookalike.dart', '''
final class ModelColumn {
  const ModelColumn();
  String get name => 'title';
}
final class SqlIdentifier {
  SqlIdentifier(this.name);
  final String name;
}
''');
    newFile('$testPackageRootPath/lib/app/defaults.dart', '''
abstract final class Defaults {
  static const sort = 'name';
  static String mutable = 'name';
}
const imported = 'name';
''');
    newFile('$testPackageRootPath/lib/app/models/post.dart', '''
import 'package:daravel/daravel.dart';
final class Post extends Model {
  static const cols = (
    title: ModelColumn<Post, String>('title'),
    userId: ModelColumn<Post, int>('user_id'),
  );
  static Query query() => Query();
  static Query sorted() => query().orderBy(cols.title).where(cols.userId);
}
''');
  }

  String get _file => '$testPackageRootPath/lib/app/a.dart';

  Future<void> _expectLints(String source, List<String> columns) async {
    newFile(_file, source);
    final text = normalizeSource(source);
    // Each column is the argument of an orderBy after the one before.
    var from = 0;
    await assertDiagnosticsInFile(_file, [
      for (final column in columns)
        lint(
          from = text.indexOf('orderBy($column)', from) + 'orderBy('.length,
          column.length,
        ),
    ]);
  }

  Future<void> test_a_name_declared_elsewhere_in_the_file() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart';

class Local {
  static const sort = 'name';
}

void a(SqlIdentifier sort) => DB.table('users').where(sort);

void b(Map<String, String> query) {
  final sort = query['sort']!;
  DB.table('users').orderBy(sort);
}
''',
      ['sort'],
    );
  }

  Future<void> test_a_const_name_on_another_object() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart';
import 'defaults.dart';

const sort = 'name';

void b(dynamic body, Map<String, String> query) {
  DB.table('users').orderBy(body.sort);
  DB.table('users').orderBy(Defaults.mutable);
}
''',
      ['body.sort', 'Defaults.mutable'],
    );
  }

  Future<void> test_a_local_record_named_cols() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart';

void f(Map<String, String> query, dynamic request) {
  final cols = (sort: query['sort']!);
  DB.table('users').orderBy(cols.sort);
  DB.table('users').orderBy(request.cols.sort);
}
''',
      ['cols.sort', 'request.cols.sort'],
    );
  }

  Future<void>
  test_a_cols_that_is_not_static_const_or_holds_no_model_column() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart';
import 'models/post.dart';

final class Box {
  static const cols = (title: 'title');
}

final class Crate {
  static var cols = (title: ModelColumn<Post, String>('title'));
}

const cols = (title: ModelColumn<Post, String>('title'));

void f() {
  final cols = (title: ModelColumn<Post, String>('title'));
  DB.table('boxes').orderBy(Box.cols.title);
  DB.table('boxes').orderBy(Crate.cols.title);
  DB.table('boxes').orderBy(cols.title);
}

void g() => DB.table('boxes').orderBy(cols.title);
''',
      ['Box.cols.title', 'Crate.cols.title', 'cols.title', 'cols.title'],
    );
  }

  Future<void> test_what_the_rule_accepts() async {
    newFile(_file, r'''
import 'package:daravel/daravel.dart';
import 'defaults.dart';
import 'defaults.dart' as d;
import 'models/post.dart';

const top = 'name';
SqlIdentifier get topGetter => SqlIdentifier('name');
typedef Column = SqlIdentifier;
extension type const Checked(SqlIdentifier id) implements SqlIdentifier {}

void subtypes<T extends SqlIdentifier>(T bound, Column alias, Checked checked) {
  DB.table('users').orderBy(bound).orderBy(alias).orderBy(checked);
}

final class Sorter {
  Sorter(this.field);
  static const own = 'name';
  static final SqlIdentifier checked = SqlIdentifier('email');
  final SqlIdentifier field;
  SqlIdentifier get sortGetter => SqlIdentifier('name');

  void run(String input, {SqlIdentifier? maybe}) {
    const local = 'id';
    final literal = 'email';
    final made = SqlIdentifier(input);
    final parsed = SqlIdentifier.tryParse(input)!;
    final predicate = Post.cols.userId.gte(1);
    DB.table('users')
        .orderBy(own)
        .orderBy(field)
        .orderBy(this.field)
        .orderBy(maybe!)
        .orderBy(top)
        .orderBy(local)
        .orderBy(literal)
        .orderBy(made)
        .orderBy(parsed)
        .orderBy(topGetter)
        .orderBy(sortGetter)
        .where(predicate)
        .where(Post.cols.userId.eq(1))
        .orderBy(Sorter.own)
        .orderBy(Sorter.checked)
        .orderBy(Defaults.sort)
        .orderBy(imported)
        .orderBy(d.imported)
        .orderBy(d.Defaults.sort)
        .orderBy('users.$top')
        .orderBy(Post.cols.title)
        .where(Post.cols.userId.gte(1))
        .whereIn(Post.cols.userId.name, [1]);
  }
}
''');
    await assertNoDiagnosticsInFile(_file);
    await assertNoDiagnosticsInFile(
      '$testPackageRootPath/lib/app/models/post.dart',
    );
  }

  Future<void>
  test_the_typed_columns_of_a_model_imported_with_a_prefix() async {
    newFile(_file, '''
import 'package:daravel/daravel.dart';
import 'models/post.dart' as models;

void f(List<int> ids) {
  DB.table('posts').orderBy(models.Post.cols.title);
  DB.table('posts').whereIn(models.Post.cols.userId.name, ids);
  DB.table('posts').where(models.Post.cols.userId.gte(1));
}
''');
    await assertNoDiagnosticsInFile(_file);
  }

  Future<void> test_a_method_on_a_typed_column_that_is_no_condition() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart';
import 'models/post.dart';

extension CustomSort on ModelColumn<Post, String> {
  String choose(String input) => input;
}

void f(String sort) {
  DB.table('posts').orderBy(Post.cols.title.choose(sort));
  DB.table('posts').where(Post.cols.userId.gte(1));
}
''',
      ['Post.cols.title.choose(sort)'],
    );
  }

  Future<void> test_same_named_types_of_another_library() async {
    await _expectLints(
      '''
import 'package:daravel/daravel.dart' hide SqlIdentifier;
import '../src/lookalike.dart' as fake;

final class Box {
  static const cols = (title: fake.ModelColumn());
}

void f<SqlIdentifier extends Object>(
  fake.SqlIdentifier unrelated,
  SqlIdentifier parameter,
  Map<String, String> query,
) {
  DB.table('boxes').orderBy(Box.cols.title.name);
  DB.table('boxes').orderBy(Box.cols.title);
  DB.table('boxes').orderBy(unrelated);
  DB.table('boxes').orderBy(parameter);
  DB.table('boxes').orderBy(fake.SqlIdentifier(query['sort']!));
}
''',
      [
        'Box.cols.title.name',
        'Box.cols.title',
        'unrelated',
        'parameter',
        "fake.SqlIdentifier(query['sort']!)",
      ],
    );
  }

  Future<void> test_an_invalid_type_is_not_a_model_column() async {
    const source = '''
import 'package:daravel/daravel.dart';

final class Box {
  static const cols = (title: Missing('title'));
}

void f() => DB.table('boxes').orderBy(Box.cols.title);
''';
    newFile(_file, source);
    final unit = await resolveFile(_file);
    final column = normalizeSource(source).indexOf('Box.cols.title)');
    expect(
      [
        for (final d in unit.diagnostics)
          if (d.diagnosticCode.lowerCaseName == 'prefer_sql_identifier')
            d.offset,
      ],
      [column],
    );
  }

  Future<void> test_a_chain_of_initializers_is_judged_once_each() async {
    final source = StringBuffer(
      "import 'package:daravel/daravel.dart';\n"
      "final flag = 1 > 2;\nfinal a0 = 'id';\n",
    );
    for (var i = 1; i <= 30; i++) {
      source.writeln('final a$i = flag ? a${i - 1} : a${i - 1};');
    }
    source.writeln("void f() => DB.table('users').orderBy(a30);");
    newFile(_file, '$source');
    final watch = Stopwatch()..start();
    await assertNoDiagnosticsInFile(_file);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  }
}
