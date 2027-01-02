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

  group('a request', () {
    Future<Map<String, List<String>>> refused(
      Map<String, Object> rules,
      Map<String, Object?> data,
    ) => Validator(data, rules).run();

    test('a size beside `array` or `list` is one of items', () async {
      for (final (rule, message) in const [
        ('max:5', 'must not have more than 5 items.'),
        ('min:2', 'must have at least 2 items.'),
        ('between:2,4', 'must have between 2 and 4 items.'),
        ('size:2', 'must contain 2 items.'),
        ('gt:5', 'must have more than 5 items.'),
        ('gte:5', 'must have 5 items or more.'),
        ('lt:0', 'must have less than 0 items.'),
        ('lte:0', 'must not have more than 0 items.'),
      ]) {
        final sent = rule == 'max:5' ? 'abcdef' : 'a';
        for (final MapEntry(key: type, value: of) in const {
          'array': 'must be an array.',
          'list': 'must be a list.',
        }.entries) {
          expect(await refused({'tags': '$type|$rule'}, {'tags': sent}), {
            'tags': ['The tags field $of', 'The tags field $message'],
          }, reason: '$type|$rule');
        }
      }
      // A number, and the key of a message of its own.
      expect(await refused({'tags': 'array|max:5'}, {'tags': 7}), {
        'tags': [
          'The tags field must be an array.',
          'The tags field must not have more than 5 items.',
        ],
      });
      // A comparison of numbers keeps the message for them.
      expect(await refused({'tags': 'array|gt:5'}, {'tags': '1'}), {
        'tags': [
          'The tags field must be an array.',
          'The tags field must be greater than 5.',
        ],
      });
      // With a rule of numbers it is one of a number.
      expect(await refused({'tags': 'array|integer|max:5'}, {'tags': '7'}), {
        'tags': [
          'The tags field must be an array.',
          'The tags field must not be greater than 5.',
        ],
      });
    });

    test('a comparison shows the other number as it was sent', () async {
      for (final (sent, shown) in const [
        ('1.50', '1.50'),
        ('+5', '+5'),
        (' 7 ', '7'),
        (5, '5'),
        (5.0, '5'),
        (1e25, '1.0E+25'),
      ]) {
        expect(
          await refused(
            {'most': 'numeric|gt:least'},
            {'least': sent, 'most': '1'},
          ),
          {
            'most': ['The most field must be greater than $shown.'],
          },
        );
      }
    });

    test('a whole number with a fraction of zero is found where it is one, and '
        'where it was written so', () async {
      // `{"id": 1.0}` is what Dart's jsonEncode makes of a double.
      final db = sqliteInMemory();
      addTearDown(db.closeAll);
      await db.unprepared(
        'create table things (id integer primary key, code varchar(40))',
      );
      await db.table('things').insert([
        {'id': 1, 'code': 1.0},
        {'id': 2, 'code': 2.0},
      ]);
      final container = Container()..instance<DatabaseManager>(db);
      Future<List<String>> failing(String rule, Object? value) async =>
          (await Validator(
            {'of': value},
            {'of': rule},
            container: container,
          ).run()).keys.toList();
      for (final column in ['id', 'code']) {
        expect(await failing('exists:things,$column', 1.0), isEmpty);
        expect(await failing('exists:things,$column', [1.0, 2.0]), isEmpty);
        expect(await failing('unique:things,$column', 1.0), ['of']);
        expect(await failing('exists:things,$column', 1.5), ['of']);
      }
    });

    test('null is not the text `null` in a list of values', () async {
      expect(await refused({'kind': 'in:null'}, {'kind': null}), {
        'kind': ['The selected kind is invalid.'],
      });
      expect(await refused({'kind': 'not_in:null'}, {'kind': null}), isEmpty);
      expect(
        await refused(
          {'kind': 'not_in:null'},
          {
            'kind': [null],
          },
        ),
        isEmpty,
      );
      expect(await refused({'kind': 'in:null'}, {'kind': 'null'}), isEmpty);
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
