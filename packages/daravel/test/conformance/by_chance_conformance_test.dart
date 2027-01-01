@Tags(['conformance'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// The smallest cases of what `bench/interop/by_chance.sh` found, each with
/// the answer of Laravel 13.50.0.
void main() {
  group('a query', () {
    late DatabaseManager db;

    setUp(() async {
      db = sqliteInMemory();
      await db.unprepared(
        'create table users (id integer primary key, name text);'
        'create table posts (id integer primary key, user_id int, title text);'
        "insert into users values (1, 'Ana'), (2, 'Budi');"
        "insert into posts values (4, 1, 'a'), (5, 1, 'b'), (6, 2, 'a');",
      );
    });
    tearDown(() => db.closeAll());

    QueryBuilder counted() => db
        .table('posts')
        .select(['user_id', const RawExpression('count(*) as n')])
        .groupBy(['user_id'])
        .orderBy('user_id');

    test('pluck() reads what select() names', () async {
      expect(await counted().pluck('n', 'user_id'), {1: 2, 2: 1});
      expect(await counted().pluck('n'), [2, 1]);
    });

    test('pluck() of a join reads the table that select() takes', () async {
      final posts = db
          .table('posts')
          .join('users', 'users.id', '=', 'posts.user_id')
          .select(['posts.*'])
          .orderBy('posts.id');
      expect(await posts.pluck('id'), [4, 5, 6]);
    });

    test('pluck() takes a column that select() left out, as before', () async {
      final posts = db.table('posts').select(['id']).orderBy('id');
      expect(await posts.pluck('title'), ['a', 'b', 'a']);
    });

    test('value() reads what select() names', () async {
      expect(await counted().value<int>('n'), 2);
    });

    test('pluck() by an id is an answer', () async {
      final names = await db.table('users').pluck('name', 'id');
      expect(await Response.json(names).bodyText(), '{"1":"Ana","2":"Budi"}');
      expect(
        await Response.json({'names': names}).bodyText(),
        '{"names":{"1":"Ana","2":"Budi"}}',
      );
    });

    test('a truth value is 1 or 0 as a key, whatever the database', () async {
      expect(
        await Response.json({true: 'Ana', false: 'Budi'}).bodyText(),
        '{"1":"Ana","0":"Budi"}',
      );
    });
  });

  test('a name that an enum does not have is not stored', () {
    final cast = Cast.enumeration(_Level.values);
    expect(cast.set('high'), 'high');
    expect(cast.set(_Level.low), 'low');
    expect(cast.set(null), isNull);
    expect(
      () => cast.set('mid'),
      throwsA(
        isArgumentError.having(
          (error) => '$error',
          'its text',
          allOf(contains('mid'), contains('_Level')),
        ),
      ),
    );
    expect(() => cast.set(1), throwsArgumentError);
    // It would be read as null too.
    expect(
      () => Cast.enumeration([_Level.low]).set(_Level.high),
      throwsArgumentError,
    );
  });
}

enum _Level { low, high }
