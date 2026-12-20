import 'package:daravel_lints/daravel_lints.dart';
import 'package:test/test.dart';

/// `prefer_sql_identifier` accepts a name only when the declaration in
/// scope at the use is a `const` or a `SqlIdentifier`, and `cols.c` only
/// when `cols` is a class's `static const cols` (#737).
void main() {
  const rule = [PreferSqlIdentifier()];
  List<int> lines(String source, {String path = 'lib/app/a.dart'}) => [
    for (final i in lintSource(source, path, rules: rule)) i.line,
  ];

  test('control: a computed String is reported', () {
    expect(
      lines('''
Future<void> f(Request request) async {
  final sort = request.input('sort');
  await DB.table('users').orderBy(sort).get();
}
'''),
      [3],
    );
  });

  group('names are matched by scope (#737)', () {
    test('a SqlIdentifier parameter in another function', () {
      expect(
        lines('''
Future<void> a(SqlIdentifier sort) async {
  await DB.table('users').orderBy(sort).get();
}
Future<void> b(Request request) async {
  final sort = request.input('sort');
  await DB.table('users').orderBy(sort).get();
}
'''),
        [6],
      );
    });

    test('a static const in another class', () {
      expect(
        lines('''
class Defaults {
  static const sort = 'name';
}
Future<void> b(Request request) async {
  final sort = request.input('sort');
  await DB.table('users').orderBy(sort).get();
}
'''),
        [6],
      );
    });

    test('a const name does not cover a property of any object', () {
      expect(
        lines('''
const sort = 'name';
Future<void> b(dynamic body) async {
  await DB.table('users').orderBy(body.sort).get();
  await DB.table('users').orderBy(body.nested.sort).get();
}
'''),
        [3, 4],
      );
    });

    test('a local const or SqlIdentifier in another function', () {
      expect(
        lines('''
void a(String input) {
  const sort = 'name';
  final col = SqlIdentifier(input);
  DB.table('users').orderBy(sort).orderBy(col);
}
void b(String sort, String col) {
  DB.table('users').orderBy(sort).orderBy(col);
}
'''),
        [7, 7],
      );
    });

    test('a String parameter or local hides an outer const', () {
      expect(
        lines('''
const sort = 'name';
const col = 'id';
void a(String sort) => DB.table('users').orderBy(sort);
void b(Request request) {
  final col = request.input('col');
  DB.table('users').orderBy(col);
  DB.table('users').where((QueryBuilder q) {
    final sort = request.input('sort');
    q.orderBy(sort);
  });
}
'''),
        [3, 6, 9],
      );
    });

    test('loop, pattern and catch variables hide an outer const', () {
      expect(
        lines('''
const sort = 'name';
void f(List<String> input, Map<String, Object?> body) {
  for (final sort in input) {
    DB.table('users').orderBy(sort);
  }
  for (var sort = input.first; sort.isEmpty;) {
    DB.table('users').orderBy(sort);
  }
  if (body case {'sort': final String sort}) {
    DB.table('users').orderBy(sort);
  } else {
    DB.table('users').orderBy(sort);
  }
  {
    final (other, :sort) = (1, sort: input.last);
    DB.table('users').orderBy(sort);
  }
  try {
    DB.table('users').orderBy(sort);
  } on Object catch (sort) {
    DB.table('users').orderBy(sort);
  }
  final picked = switch (body) {
    {'sort': final String sort} => DB.table('users').orderBy(sort),
    _ => null,
  };
  for (final SqlIdentifier sort in const []) {
    DB.table('users').orderBy(sort);
  }
}
'''),
        [4, 7, 10, 16, 21, 24],
      );
    });

    test('a SqlIdentifier field of another class, or hidden by a local', () {
      expect(
        lines('''
final class Sorter {
  Sorter(this.sort);
  final SqlIdentifier sort;
  void ok() => DB.table('users').orderBy(sort);
  void run(Request request) {
    final sort = request.input('sort');
    DB.table('users').orderBy(sort);
  }
}
void f(String sort) => DB.table('users').orderBy(sort);
'''),
        [7, 10],
      );
    });

    test('this.name is the field of the enclosing class only', () {
      expect(
        lines('''
const sort = 'name';
final class Sorter {
  Sorter(this.sort);
  final String sort;
  void run() => DB.table('users').orderBy(this.sort);
}
'''),
        [5],
      );
    });

    test('a class prefix that is not a class in the file is not accepted', () {
      expect(
        lines('''
final class Defaults {
  static const sort = 'name';
  static String other = 'id';
}
void f(dynamic config) {
  DB.table('users').orderBy(config.sort);
  DB.table('users').orderBy(Defaults.other);
  DB.table('users').orderBy(Defaults.missing);
}
'''),
        [6, 7, 8],
      );
    });

    test('an interpolated name follows the same scope', () {
      expect(
        lines(r'''
final class Defaults {
  static const sort = 'name';
}
void f(String sort) {
  DB.table('users').orderBy('users.$sort');
  DB.table('users').orderBy('users.${sort}');
}
'''),
        [5, 6],
      );
    });
  });

  group('the cols holder is checked (#737)', () {
    test('a local record named cols', () {
      expect(
        lines('''
Future<void> f(Request request) async {
  final cols = (sort: request.input('sort'));
  await DB.table('users').orderBy(cols.sort).get();
}
'''),
        [3],
      );
    });

    test('any object with a cols property', () {
      expect(
        lines('''
Future<void> f(dynamic request, List<int> ids) async {
  await DB.table('users').orderBy(request.cols.sort).get();
  await DB.table('users').where(request.cols.age.gte(18)).get();
  await DB.table('users').whereIn(request.cols.sort.name, ids).get();
}
'''),
        [2, 3, 4],
      );
    });

    test('a cols field that is not static const', () {
      expect(
        lines('''
final class Post extends Model {
  Post(this.cols);
  final ({String sort}) cols;
  static var other = (sort: 'x');
  ModelQuery<Post> sorted() => query().orderBy(cols.sort);
}
final class Box {
  static var cols = (sort: 'x');
}
void f() {
  DB.table('posts').orderBy(Box.cols.sort);
}
''', path: 'lib/app/models/post.dart'),
        [5, 11],
      );
    });

    test('a local cols inside the model hides the static const', () {
      expect(
        lines('''
final class Post extends Model {
  static const cols = (title: ModelColumn<Post, String>('title'));
  static ModelQuery<Post> sorted(Request request) {
    final cols = (title: request.input('sort'));
    return query().orderBy(cols.title);
  }
}
''', path: 'lib/app/models/post.dart'),
        [5],
      );
    });

    test('a bare cols outside any class', () {
      expect(
        lines('''
final cols = (sort: 'x');
void f() => DB.table('users').orderBy(cols.sort);
'''),
        [2],
      );
      expect(
        lines('''
const cols = (sort: ModelColumn<Post, String>('sort'));
void f() => DB.table('users').orderBy(cols.sort);
'''),
        [2],
      );
    });
  });

  group('still accepts (#737)', () {
    test('consts and SqlIdentifiers in scope, by any path', () {
      expect(
        lines(r'''
const top = 'name';
final class Defaults {
  static const sort = 'name';
  static final SqlIdentifier checked = SqlIdentifier('email');
  static final literal = 'id';
}
mixin Sorting {
  static const mixed = 'id';
  void m() => DB.table('users').orderBy(mixed);
}
enum Column {
  a;
  static const sort = 'name';
  void m() => DB.table('users').orderBy(sort);
}
final class Sorter {
  Sorter(this.field, {required this.named});
  static const own = 'name';
  final SqlIdentifier field;
  final SqlIdentifier named;
  void run([SqlIdentifier? optional]) {
    DB.table('users')
        .orderBy(own)
        .orderBy(field)
        .orderBy(this.field)
        .orderBy(named)
        .orderBy(optional!)
        .orderBy(top)
        .orderBy(Sorter.own)
        .orderBy(Defaults.sort);
  }
}
void f(String input, {required SqlIdentifier typed, SqlIdentifier? maybe}) {
  const local = 'name';
  final checked = SqlIdentifier(input);
  final alias = checked;
  final fromConst = local;
  DB.table('users').where((QueryBuilder q) {
    q.orderBy(local).orderBy(typed).orderBy(checked).orderBy(top);
    if (input.isEmpty) {
      q.orderBy(alias).orderBy(fromConst).orderBy(maybe!);
    }
  });
  DB.table('users')
      .orderBy(Defaults.sort)
      .orderBy(Defaults.checked)
      .orderBy(Defaults.literal)
      .orderBy('users.$top')
      .orderBy('users.${Defaults.sort}')
      .orderBy('t_$local');
  for (final c in [1]) {
    DB.table('users').orderBy(local).orderBy(typed);
  }
}
'''),
        isEmpty,
      );
    });

    test('the typed columns of a model, inside and outside it', () {
      expect(
        lines('''
final class Post extends Model {
  static const cols = (
    title: ModelColumn<Post, String>('title'),
    userId: ModelColumn<Post, int>('user_id'),
  );
  static ModelQuery<Post> byAuthors(List<int> ids) => query()
      .whereIn(cols.userId.name, ids)
      .orderBy(cols.title)
      .where(cols.userId.gte(1));
}
void f(List<int> ids) {
  Post.query()
      .orderBy(Post.cols.title)
      .whereIn(Post.cols.userId.name, ids)
      .where(Post.cols.userId.gte(1))
      .orderBy(User.cols.email);
}
''', path: 'lib/app/models/post.dart'),
        isEmpty,
      );
    });

    test('the typed columns of a model named in modelClasses', () {
      const source = '''
void f(String sort) {
  Region.query().orderBy(Region.cols.code);
  Region.where(Region.cols.code, 'x');
}
''';
      expect(
        lintSource(
          source,
          'lib/app/a.dart',
          rules: const [
            PreferSqlIdentifier(modelClasses: {'Region'}),
          ],
        ),
        isEmpty,
      );
    });
  });
}
