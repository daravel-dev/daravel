import 'package:daravel_lints/daravel_lints.dart';
import 'package:daravel_lints/src/column_judge_work.dart';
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
  Region.where(sort, 'x');
}
''';
      // The last call shows the model's static is judged at all.
      expect(
        [
          for (final i in lintSource(
            source,
            'lib/app/a.dart',
            rules: const [
              PreferSqlIdentifier(modelClasses: {'Region'}),
            ],
          ))
            i.line,
        ],
        [4],
      );
    });

    test('the typed columns of a model imported with a prefix', () {
      expect(
        lines('''
import 'models/post.dart' as models;
void f(List<int> ids, dynamic other) {
  DB.table('posts').orderBy(models.Post.cols.title);
  DB.table('posts').whereIn(models.Post.cols.userId.name, ids);
  DB.table('posts').where(models.Post.cols.userId.gte(1));
  DB.table('posts').orderBy(other.Post.cols.title);
  DB.table('posts').orderBy(models.post.cols.title);
  DB.table('posts').orderBy(settings.Post.cols.title);
}
'''),
        // `settings` is no import prefix (a getter of another file, say).
        [6, 7, 8],
      );
    });

    test('getters declared to return a SqlIdentifier', () {
      expect(
        lines('''
SqlIdentifier get top => SqlIdentifier('name');
String get plain => 'name';
final class Sorter {
  SqlIdentifier get sort => SqlIdentifier('name');
  static SqlIdentifier get shared => SqlIdentifier('id');
  String get other => 'id';
  void run() {
    DB.table('users').orderBy(sort).orderBy(this.sort).orderBy(top);
    DB.table('users').orderBy(Sorter.shared).orderBy(shared);
    DB.table('users').orderBy(other);
  }
}
void f() => DB.table('users').orderBy(plain);
'''),
        [10, 13],
      );
    });
  });

  group('scope order (#737 review)', () {
    test('a for-in iterable is outside the loop variables', () {
      expect(
        lines('''
const sort = 'name';
void a(Iterable<String> Function(Object) pick) {
  for (final sort in pick(DB.table('users').orderBy(sort))) {
    DB.table('users').orderBy(sort);
  }
  for (final (sort, other) in pick(DB.table('users').orderBy(sort))) {
    DB.table('users').orderBy(sort);
  }
  final list = [
    for (final sort in pick(DB.table('users').orderBy(sort)))
      DB.table('users').orderBy(sort),
  ];
}
void b(String col, Iterable<SqlIdentifier> Function(Object) pick) {
  for (final SqlIdentifier col in pick(DB.table('users').orderBy(col))) {
    DB.table('users').orderBy(col);
  }
}
'''),
        [4, 7, 11, 15],
      );
    });

    test('a switch guard is outside the case body', () {
      expect(
        lines('''
void f(int value, String sort) {
  switch (value) {
    case 1 when DB.table('users').orderBy(sort).isEmpty:
      const sort = 'id';
      DB.table('users').orderBy(sort);
  }
}
'''),
        [3],
      );
    });

    test('this. and super. parameters are in the initializers only', () {
      expect(
        lines('''
const sort = 'id';
class Base {
  Base(String sort);
}
class Child extends Base {
  Child(super.sort, this.col, this.name)
    : a = DB.table('users').orderBy(sort),
      b = DB.table('users').orderBy(col),
      c = DB.table('users').orderBy(name) {
    DB.table('users').orderBy(sort).orderBy(col);
  }
  final SqlIdentifier col;
  final String name;
  final Object a, b, c;
}
'''),
        [7, 9],
      );
    });

    test('a labeled declaration is in scope', () {
      expect(
        lines('''
const sort = 'id';
void f(String input) {
  source: final sort = input;
  DB.table('users').orderBy(sort);
}
'''),
        [4],
      );
    });
  });

  group('typed column conditions (#737 review)', () {
    test('only the known conditions of a typed column', () {
      expect(
        lines('''
void f(String sort) {
  DB.table('posts').orderBy(Post.cols.title.choose(sort));
  DB.table('posts').where(Post.cols.title.startsWith('a'));
  DB.table('posts').where(Post.cols.userId.notInValues([1]));
  DB.table('posts').where(Post.cols.deletedAt.isNull());
}
'''),
        [2],
      );
    });
  });

  group('round 3 (#737 review)', () {
    test('primary constructor parameters, where Dart sees them', () {
      expect(
        lines('''
const sort = 'id';
class Search(String sort) {
  final query = DB.table('users').orderBy(sort);
  static final other = DB.table('users').orderBy(sort);
  late final lazy = DB.table('users').orderBy(sort);
  void run() => DB.table('users').orderBy(sort);
  this {
    DB.table('users').orderBy(sort);
  }
}
'''),
        [3, 8],
      );
      expect(
        lines('''
class Checked(SqlIdentifier sort) {
  final query = DB.table('users').orderBy(sort);
  this {
    DB.table('users').orderBy(sort);
  }
}
'''),
        isEmpty,
      );
    });

    test('SqlIdentifier through an import prefix', () {
      expect(
        lines('''
import 'package:daravel/daravel.dart' as d;
void f(String input, dynamic other) {
  d.DB.table('users').orderBy(d.SqlIdentifier(input));
  d.DB.table('users').orderBy(d.SqlIdentifier.tryParse(input)!);
  d.DB.table('users').orderBy(other.SqlIdentifier(input));
  d.DB.table('users').orderBy(other.SqlIdentifier.tryParse(input)!);
}
'''),
        [5, 6],
      );
    });

    test('a setter does not hide its getter', () {
      expect(
        lines('''
String _v = 'id';
set top(String value) => _v = value;
SqlIdentifier get top => SqlIdentifier(_v);
class Sorting {
  set sort(String value) {}
  SqlIdentifier get sort => SqlIdentifier('id');
  void run() => DB.table('users').orderBy(sort).orderBy(top);
}
'''),
        isEmpty,
      );
    });

    test('a model static through an import prefix is judged', () {
      final issues = lintSource(
        '''
import 'models/post.dart' as models;
void f(String sort, dynamic other) {
  models.Post.where(sort, 'x');
  models.Post.where('title', 'x');
  other.Post.where(sort, 'x');
  models.Region.where(sort, 'x');
}
''',
        'lib/app/a.dart',
        rules: const [
          PreferSqlIdentifier(modelClasses: {'Post'}),
        ],
      );
      expect([for (final i in issues) i.line], [3]);
    });

    test('raw on a typed column is no raw SQL', () {
      expect(
        lines('''
void f(String input) {
  DB.table('posts').orderBy(Post.cols.title.raw(input));
  DB.table('posts').orderBy(request.cols.title.raw(input));
  DB.table('posts').orderBy(DB.raw('LENGTH(name)'));
}
'''),
        [2, 3],
      );
    });

    test('a member of a receiver typed with a class of the file', () {
      expect(
        lines('''
class Options {
  Options(this.sort, this.plain);
  final SqlIdentifier sort;
  final String plain;
}
void f(Options options, dynamic other) {
  DB.table('users').orderBy(options.sort);
  DB.table('users').orderBy(options.plain);
  DB.table('users').orderBy(other.sort);
}
'''),
        [8, 9],
      );
    });
  });

  // The work is counted, not timed: a count does not depend on the
  // machine. The timeout only ends a run that went exponential.
  group('cost (#737 review)', () {
    test('a chain of initializers is judged once each', () {
      final source = StringBuffer("final flag = true;\nfinal a0 = 'id';\n");
      for (var i = 1; i <= 30; i++) {
        source.writeln('final a$i = flag ? a${i - 1} : a${i - 1};');
      }
      source.writeln("void f() => DB.table('users').orderBy(a30);");
      ColumnJudgeWork.reset();
      expect(lines('$source'), isEmpty);
      // a30 down to a0, once each (2^30 visits of a0 without the cache).
      expect(ColumnJudgeWork.judgments, 31);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('many uses of one name in a long block and file', () {
      final source = StringBuffer('void f(String sort, SqlIdentifier ok) {\n');
      for (var i = 0; i < 4000; i++) {
        source.writeln("  DB.table('users').orderBy(ok);");
      }
      source.writeln("  DB.table('users').orderBy(sort);\n}");
      for (var i = 0; i < 2000; i++) {
        source.writeln("void g$i() => DB.table('users').orderBy(top);");
      }
      source.writeln("const top = 'name';");
      ColumnJudgeWork.reset();
      expect(lines('$source'), [4002]);
      // Each scope is indexed once: about one name per declaration
      // (2002 in the file, 2 parameters), where indexing per use gave
      // millions.
      expect(ColumnJudgeWork.names, lessThan(3 * 2004));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
