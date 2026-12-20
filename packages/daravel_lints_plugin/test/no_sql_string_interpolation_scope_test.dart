// test_reflective_loader runs the methods named test_..., so they cannot be
// lowerCamelCase.
// ignore_for_file: non_constant_identifier_names

import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:daravel_lints_plugin/daravel_lints_plugin.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

/// `no_sql_string_interpolation` in the editor takes an interpolated name
/// for a `const` only when the element it refers to is one, never because
/// a `const` of that name is declared elsewhere in the file (#875).
void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(NoSqlStringInterpolationScopeTest);
  });
}

@reflectiveTest
class NoSqlStringInterpolationScopeTest extends AnalysisRuleTest {
  @override
  void setUp() {
    rule = DaravelAnalysisRule(const NoSqlStringInterpolation());
    super.setUp();
    newFile('$testPackageRootPath/lib/app/defaults.dart', '''
const imported = 'name';
''');
  }

  String get _file => '$testPackageRootPath/lib/app/a.dart';

  static const String _db = '''
class Db {
  Future<void> whereRaw(String sql) async {}
}
''';

  /// Expects a lint on each of [literals] (the SQL argument, as written),
  /// in order.
  Future<void> _expectLints(String source, List<String> literals) async {
    final text = '$source$_db';
    newFile(_file, text);
    final normalized = normalizeSource(text);
    var from = 0;
    final expected = [
      for (final literal in literals)
        () {
          final offset = normalized.indexOf(literal, from);
          from = offset + literal.length;
          return lint(offset, literal.length);
        }(),
    ];
    await assertDiagnosticsInFile(_file, expected);
  }

  Future<void> test_a_const_in_scope_is_accepted() async {
    await _expectLints(r'''
import 'defaults.dart';
const table = 'users';
final class Paths {
  static const status = 'status';
  Future<void> f(Db db) => db.whereRaw('$status, $table');
}
Future<void> g(Db db) async {
  const column = 'name';
  await db.whereRaw('$column, ${Paths.status}, $imported');
}
''', []);
  }

  Future<void> test_a_parameter_hides_an_outer_const() async {
    await _expectLints(
      r'''
const column = 'name';
Future<void> f(Db db, String column) => db.whereRaw('count($column)');
''',
      [r"'count($column)'"],
    );
  }

  Future<void> test_a_local_hides_an_outer_const() async {
    await _expectLints(
      r'''
final class Paths {
  static const column = 'name';
  Future<void> f(Db db, String input) async {
    final column = input;
    await db.whereRaw('count($column)');
  }
}
''',
      [r"'count($column)'"],
    );
  }

  Future<void> test_a_const_of_another_function_does_not_count() async {
    await _expectLints(
      r'''
String a() {
  const column = 'name';
  return column;
}
Future<void> b(Db db, String column) => db.whereRaw('count($column)');
''',
      [r"'count($column)'"],
    );
  }

  Future<void> test_a_member_that_is_not_const_does_not_count() async {
    await _expectLints(
      r'''
const status = 'status';
final class Paths {
  static String status = 'status';
}
Future<void> f(Db db) => db.whereRaw('${Paths.status} = 1');
''',
      [r"'${Paths.status} = 1'"],
    );
  }
}
