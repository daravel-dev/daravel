import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// What `pluck()` and `value()` read when the query has a `select()`: its rows
/// when that names the column, else the column in its place.
void main() {
  late DatabaseManager db;
  final asked = <String>[];

  setUp(() async {
    db = sqliteInMemory();
    await db.unprepared(
      'create table users (id integer primary key, name text);'
      'create table posts '
      '(id integer primary key, user_id int, title text, meta text);'
      'create table roles (id integer primary key, name text);'
      'create table role_user (role_id int, user_id int);'
      "insert into users values (1, 'Ana'), (2, 'Budi');"
      "insert into posts values (4, 1, 'a', '{\"lang\":\"id\"}'), "
      "(5, 1, 'b', '{\"lang\":\"en\"}'), (6, 2, 'a', '{\"lang\":\"id\"}');"
      "insert into roles values (1, 'Editor'), (2, 'Editor'), (3, 'Admin');"
      'insert into role_user values (1, 1), (2, 1), (3, 1), (3, 2);',
    );
    asked.clear();
    db.listen((event) => asked.add(event.sql));
  });
  tearDown(() => db.closeAll());

  test('a column of another table is not the one of that name', () async {
    final posts = db
        .table('posts')
        .join('users', 'users.id', '=', 'posts.user_id')
        .select(['posts.id', 'posts.title'])
        .orderBy('posts.id', 'desc');
    expect(await posts.pluck('posts.title', 'users.id'), {2: 'a', 1: 'a'});
    expect(await posts.value<int>('users.id'), 2);
    expect(await posts.pluck('posts.id'), [6, 5, 4]);
  });

  test('nor is one whose name the rows have for another', () async {
    final posts = db
        .table('posts')
        .join('users', 'users.id', '=', 'posts.user_id')
        .orderBy('posts.id', 'desc');
    for (final columns in [
      ['posts.*', 'posts.title as id'],
      ['posts.*', 'users.*'],
      ['*'],
      ['posts.id', 'users.*'],
      ['posts.id', 'users.id'],
      ['posts.id', const RawExpression("'x' as id")],
    ]) {
      posts.select(columns);
      expect(await posts.pluck('posts.id'), [6, 5, 4], reason: '$columns');
      expect(await posts.value<int>('posts.id'), 6, reason: '$columns');
    }
  });

  test('two columns of one name are two', () async {
    final posts = db
        .table('posts')
        .join('users', 'users.id', '=', 'posts.user_id')
        .orderBy('posts.id', 'desc');
    const ids = {2: 6, 1: 4};
    expect(await posts.pluck('posts.id', 'users.id'), ids);
    expect(await posts.pluck('posts.title as id', 'users.id'), {
      2: 'a',
      1: 'a',
    });
    expect(await posts.pluck('posts.id', 'posts.user_id as id'), ids);
    expect(await posts.pluck('posts.id', 'posts.id'), {6: 6, 5: 5, 4: 4});
    expect(await posts.pluck('posts.id as x', 'users.id as x'), ids);
    posts.select(['posts.id', 'users.id']);
    expect(await posts.pluck('posts.id', 'users.id'), ids);
    await db.unprepared(
      'create table a (id int, pluck_key int);'
      'create table b (id int, pluck_key int);'
      'insert into a values (1, 6); insert into b values (1, 2);',
    );
    final odd = db.table('a').join('b', 'b.id', '=', 'a.id');
    expect(await odd.pluck('a.pluck_key', 'b.pluck_key'), {2: 6});
  });

  test('an expression by one of two columns of one name that are selected '
      'beside it', () async {
    final posts = db
        .table('users')
        .leftJoin('posts', 'users.id', '=', 'posts.user_id')
        .select(['posts.id', 'users.id', const RawExpression('count(*) as n')])
        .groupBy(['users.id', 'posts.title'])
        .orderBy('users.id')
        .orderBy('posts.title');
    asked.clear();
    expect(await posts.pluck('n', 'posts.id'), {4: 1, 5: 1, 6: 1});
    expect(await posts.pluck('n', 'users.id'), {1: 1, 2: 1});
    expect(asked, hasLength(2));
    // What was asked for stays as it was given, and so does a column.
    expect((await posts.first())!.keys, unorderedEquals(['id', 'n']));
    posts.select(['posts.id', 'users.id', 'posts.title']);
    asked.clear();
    expect(await posts.pluck('title', 'posts.id'), {4: 'a', 5: 'b', 6: 'a'});
    expect(asked.single, startsWith('SELECT "title", "posts"."id" FROM '));
  });

  test('what only the select makes, by a column whose name in the rows is not '
      'certain', () async {
    final users = db.table('users').orderBy('users.id');
    for (final (columns, name, names) in [
      // Without `as` the name may be another than it seems.
      (
        ['users.id', const RawExpression('upper(name) nick')],
        'nick',
        {1: 'ANA', 2: 'BUDI'},
      ),
      (
        ['users.*', const RawExpression('upper(name) nick')],
        'nick',
        {1: 'ANA', 2: 'BUDI'},
      ),
      (
        ['users.id', 'users.name as label', const RawExpression('7 id')],
        'label',
        {1: 'Ana', 2: 'Budi'},
      ),
    ]) {
      users.select(columns);
      asked.clear();
      expect(await users.pluck(name, 'users.id'), names, reason: '$columns');
      expect(asked, hasLength(1));
    }
    // A distinct select has the key already, and no row more with it.
    final cities = db.table('users').distinct().select([
      'users.*',
      const RawExpression("'x' mark"),
    ]);
    expect(await cities.pluck('mark', 'users.id'), {1: 'x', 2: 'x'});
  });

  test('the number of a row has the name of the key in the rows', () async {
    final posts = db
        .table('posts')
        .join('users', 'users.id', '=', 'posts.user_id')
        .orderBy('posts.id', 'desc');
    expect(await posts.pluck('posts.id', 'users.rowid'), {2: 6, 1: 4});
    expect(await posts.pluck('posts.rowid'), [6, 5, 4]);
  });

  test('a name that two tables have is not guessed at', () async {
    final posts = db
        .table('posts')
        .join('users', 'users.id', '=', 'posts.user_id');
    for (final key in ['id', 'id as post']) {
      await expectLater(
        posts.pluck('users.id', key),
        throwsA(
          isA<QueryException>().having(
            (error) => error.message,
            'message',
            contains('ambiguous column name: id'),
          ),
        ),
        reason: key,
      );
    }
  });

  test('a column by itself, once with its table, is one', () async {
    final posts = db
        .table('posts')
        .select(['posts.id', 'posts.title as label'])
        .orderBy('label')
        .orderBy('posts.id');
    const ids = {4: 4, 6: 6, 5: 5};
    expect(await posts.pluck('posts.id', 'id'), ids);
    expect(await posts.pluck('id', 'posts.id'), ids);
  });

  test('a raw expression may name several', () async {
    final posts = db
        .table('posts')
        .select([
          const RawExpression('user_id, count(*) as n, max(id) as last'),
        ])
        .groupBy(['user_id'])
        .orderBy('user_id');
    expect(await posts.pluck('n', 'user_id'), {1: 2, 2: 1});
    expect(await posts.pluck('last'), [5, 6]);
    expect(await posts.value<int>('last'), 5);
  });

  test('a path, or a name of its own, is asked for at once', () async {
    final posts = db.table('posts').select(['posts.*']).orderBy('id');
    expect(await posts.pluck('meta->lang'), ['id', 'en', 'id']);
    expect(await posts.value<String>('meta->lang'), 'id');
    expect(await posts.pluck('title as t', 'id as i'), {
      4: 'a',
      5: 'b',
      6: 'a',
    });
    expect(asked, hasLength(3));
  });

  test('a column that is not selected is asked for at once, also beside one '
      'that is', () async {
    final posts = db.table('posts').select(['id']).orderBy('id');
    expect(await posts.pluck('title', 'id'), {4: 'a', 5: 'b', 6: 'a'});
    expect(await posts.pluck('id', 'title'), {'a': 6, 'b': 5});
    expect(asked, hasLength(2));
  });

  group('the select of a relation is no word of the user:', () {
    late User user;
    ModelQuery<Role> roles() => User.roles.queryFor(user, db);

    setUp(() async {
      user = (await User.definition.query(db: db).find(1))!;
      asked.clear();
    });

    test('distinct names are distinct', () async {
      final names = await roles().distinct().pluck('name') as List<Object?>;
      expect(names..sort((a, b) => '$a'.compareTo('$b')), ['Admin', 'Editor']);
    });

    test('only the column is read', () async {
      expect(await roles().orderBy('roles.id').pluck('roles.name'), [
        'Editor',
        'Editor',
        'Admin',
      ]);
      expect(asked.single, isNot(contains('*')));
    });

    test('but what else it names can be had', () async {
      expect(await roles().orderBy('roles.id').pluck('name', 'pivot_role_id'), {
        1: 'Editor',
        2: 'Editor',
        3: 'Admin',
      });
      expect(
        await roles()
            .withCount('users')
            .orderBy('roles.id')
            .pluck('users_count', 'id'),
        {1: 1, 2: 1, 3: 2},
      );
    });
  });
}

final class User extends Model {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    timestamps: false,
    relations: {'roles': () => roles},
  );

  static BelongsToMany<Role> get roles => BelongsToMany<Role>(
    () => Role.definition,
    pivotTable: 'role_user',
    foreignPivotKey: 'user_id',
    relatedPivotKey: 'role_id',
  );

  @override
  ModelDefinition<User> get modelDefinition => definition;
}

final class Role extends Model {
  static final ModelDefinition<Role> definition = ModelDefinition<Role>(
    table: 'roles',
    factory: Role.new,
    timestamps: false,
    relations: {
      'users': () => BelongsToMany<User>(
        () => User.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'role_id',
        relatedPivotKey: 'user_id',
      ),
    },
  );

  @override
  ModelDefinition<Role> get modelDefinition => definition;
}
