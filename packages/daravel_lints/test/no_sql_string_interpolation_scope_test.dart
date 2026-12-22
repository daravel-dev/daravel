import 'package:daravel_lints/daravel_lints.dart';
import 'package:test/test.dart';

/// `no_sql_string_interpolation` takes an interpolated name for a `const`
/// only when the declaration in scope at the use is one, as
/// `prefer_sql_identifier` does since #737: never because a `const` of the
/// same name is declared elsewhere in the file (#875).
void main() {
  const rule = [NoSqlStringInterpolation()];
  List<int> lines(String source) => [
    for (final i in lintSource(source, 'lib/app/a.dart', rules: rule)) i.line,
  ];

  test('control: a const in scope is accepted', () {
    expect(
      lines(r'''
const table = 'users';
final class Paths {
  static const status = 'status';
  Future<void> f() async {
    await DB.raw('$status, $table');
  }
}
Future<void> g() async {
  const column = 'name';
  await DB.raw('$column, ${Paths.status}');
  await DB.raw('a = ' + column);
}
'''),
      isEmpty,
    );
  });

  test('a parameter hides an outer const', () {
    expect(
      lines(r'''
const column = 'name';
Future<void> f(String column) async {
  await DB.raw('count($column)');
  await DB.raw('count(' + column + ')');
}
'''),
      [3, 4],
    );
  });

  test('a local hides an outer const', () {
    expect(
      lines(r'''
final class Paths {
  static const column = 'name';
  Future<void> f(Request request) async {
    final column = request.input('c');
    await DB.raw('count($column)');
  }
}
'''),
      [5],
    );
  });

  test('a const of another function does not count', () {
    expect(
      lines(r'''
void a() {
  const column = 'name';
  print(column);
}
Future<void> b(String column) async {
  await DB.raw('count($column)');
}
'''),
      [6],
    );
  });

  test('a static const of another class does not count', () {
    expect(
      lines(r'''
final class Paths {
  static const status = 'status';
}
Future<void> f(String status) async {
  await DB.raw('$status = 1');
}
'''),
      [5],
    );
  });

  test('a member that is not const does not count for a const elsewhere', () {
    expect(
      lines(r'''
const status = 'status';
final class Paths {
  static String status = 'status';
}
Future<void> f() async {
  await DB.raw('${Paths.status} = 1');
}
'''),
      [6],
    );
  });
}
