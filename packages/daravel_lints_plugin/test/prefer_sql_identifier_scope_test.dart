// test_reflective_loader runs the methods named test_..., so they cannot be
// lowerCamelCase.
// ignore_for_file: non_constant_identifier_names

import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:daravel_lints_plugin/daravel_lints_plugin.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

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
    super.setUp();
    newFile('$testPackageRootPath/lib/src/db.dart', '''
class Query {
  Query orderBy(Object column) => this;
  Query where(Object column, [Object? value]) => this;
  Query whereIn(Object column, List<Object?> values) => this;
}
abstract final class DB {
  static Query table(String name) => Query();
}
abstract class Model {}
final class SqlIdentifier {
  SqlIdentifier(this.name);
  final String name;
}
extension type const ModelColumn<M extends Model, V>._(String name)
    implements Object {
  const ModelColumn(String name) : this._(name);
  Object gte(V value) => this;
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
import '../../src/db.dart';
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
import '../src/db.dart';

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
import '../src/db.dart';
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
import '../src/db.dart';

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
import '../src/db.dart';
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
import '../src/db.dart';
import 'defaults.dart';
import 'defaults.dart' as d;
import 'models/post.dart';

const top = 'name';

final class Sorter {
  Sorter(this.field);
  static const own = 'name';
  static final SqlIdentifier checked = SqlIdentifier('email');
  final SqlIdentifier field;

  void run(String input, {SqlIdentifier? maybe}) {
    const local = 'id';
    final literal = 'email';
    final made = SqlIdentifier(input);
    DB.table('users')
        .orderBy(own)
        .orderBy(field)
        .orderBy(this.field)
        .orderBy(maybe!)
        .orderBy(top)
        .orderBy(local)
        .orderBy(literal)
        .orderBy(made)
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
}
