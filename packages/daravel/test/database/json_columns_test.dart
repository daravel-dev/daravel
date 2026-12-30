import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `where('meta->lang', 'id')` and `update({'meta->lang': 'en'})`, as
/// Laravel's grammars compile them. PostgreSQL runs when `DARAVEL_TEST_PG`
/// is set.
void main() {
  group('the SQL of each dialect', () {
    String select(SqlDialect dialect) =>
        QueryGrammar.forDialect(dialect).wrap('meta->a->b');

    test('selectors', () {
      expect(
        select(SqlDialect.sqlite),
        '''json_extract("meta", '\$."a"."b"')''',
      );
      expect(select(SqlDialect.postgres), '''"meta"->'a'->>'b\'''');
      expect(
        select(SqlDialect.mysql),
        '''json_unquote(json_extract(`meta`, '\$."a"."b"'))''',
      );
    });

    test('MySQL looks for JSON at its path, not in its text', () {
      final mysql = QueryGrammar.forDialect(SqlDialect.mysql);
      for (final kind in ['contains', 'length']) {
        final sql = mysql.jsonWhere(
          'meta->a->b',
          kind,
          '=',
          1,
          false,
          Compilation(mysql),
        );
        expect(sql, contains(r'$."a"."b"'));
        expect(sql, isNot(contains('json_unquote')));
      }
    });

    test('MySQL keeps a write to a NULL column', () {
      final sql = QueryGrammar.forDialect(SqlDialect.mysql)
          .jsonUpdate('`meta`', [
            (['a'], 1),
          ], Compilation(QueryGrammar.forDialect(SqlDialect.mysql)));
      expect(sql, startsWith("json_set(coalesce(`meta`, '{}'), "));
    });

    test('a table prefix and array indexes', () {
      final pg = QueryGrammar.forDialect(SqlDialect.postgres);
      final sqlite = QueryGrammar.forDialect(SqlDialect.sqlite);
      expect(
        pg.wrap('t.meta->items[0]->id'),
        '''"t"."meta"->'items'->0->>'id\'''',
      );
      expect(
        sqlite.wrap('meta->items[0]->id'),
        '''json_extract("meta", '\$."items"[0]."id"')''',
      );
    });

    String written(SqlDialect dialect, List<String> path) {
      final grammar = QueryGrammar.forDialect(dialect);
      return grammar.jsonUpdate(grammar.wrap('meta'), [
        (path, 'x'),
      ], Compilation(grammar));
    }

    test('an update makes the missing parents of its path', () {
      expect(
        written(SqlDialect.postgres, ['a', 'b', 'c']),
        "jsonb_set(jsonb_set(jsonb_set(coalesce(\"meta\"::jsonb, '{}'::jsonb), "
        "'{\"a\"}', coalesce(\"meta\"::jsonb->'a', '{}'::jsonb)), "
        "'{\"a\",\"b\"}', coalesce(\"meta\"::jsonb->'a'->'b', '{}'::jsonb)), "
        "'{\"a\",\"b\",\"c\"}', \$1::jsonb)",
      );
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        expect(
          written(dialect, ['a', 'b', 'c']),
          "json_set(json_insert(coalesce(`meta`, '{}'), "
          r"""'$."a"', json_extract('{}', '$'), """
          r"""'$."a"."b"', json_extract('{}', '$')), """
          r"""'$."a"."b"."c"', ?)""",
        );
      }
    });

    test('an object of the same update is written before what is in it', () {
      String both(SqlDialect dialect) {
        final grammar = QueryGrammar.forDialect(dialect);
        return grammar.jsonUpdate(grammar.wrap('meta'), [
          (['ui'], {'size': 12}),
          (['ui', 'theme', 'name'], 'dark'),
        ], Compilation(grammar));
      }

      const ui = "coalesce(\"meta\"::jsonb->'ui', '{}'::jsonb)";
      const set =
          "jsonb_set(coalesce(\"meta\"::jsonb, '{}'::jsonb), '{\"ui\"}', "
          r'$1::jsonb)';
      expect(
        both(SqlDialect.postgres),
        "jsonb_set((select jsonb_set(v, '{\"ui\",\"theme\"}', "
        "coalesce(v->'ui'->'theme', '{}'::jsonb)) "
        'from (select $set as v offset 0) as made), '
        "'{\"ui\",\"theme\",\"name\"}', \$2::jsonb)",
      );
      expect(both(SqlDialect.postgres), isNot(contains(ui)));
      expect(
        both(SqlDialect.mysql),
        "json_set(json_insert(json_set(coalesce(`meta`, '{}'), "
        r"""'$."ui"', json_extract(?, '$')), """
        r"""'$."ui"."theme"', json_extract('{}', '$')), """
        r"""'$."ui"."theme"."name"', ?)""",
      );
    });

    test('an object in a value of the same update is made once', () {
      String deep(SqlDialect dialect, int keys) {
        final grammar = QueryGrammar.forDialect(dialect);
        return grammar.jsonUpdate(grammar.wrap('meta'), [
          (['n'], RawExpression('made_by(?)', [1])),
          for (var i = 0; i < keys; i++) (['n', 'a', 'b', 'k$i'], i),
        ], Compilation(grammar));
      }

      for (final dialect in [SqlDialect.postgres, SqlDialect.mysql]) {
        final [one, two, three] = [
          for (final keys in [1, 2, 3]) deep(dialect, keys),
        ];
        expect('made_by('.allMatches(three), hasLength(1), reason: three);
        expect(three.length - two.length, two.length - one.length);
      }
      expect('json_insert('.allMatches(deep(.mysql, 9)), hasLength(1));
      expect('(select '.allMatches(deep(.postgres, 9)), hasLength(2));
    });

    test('and again after a value that replaces it', () {
      final grammar = QueryGrammar.forDialect(SqlDialect.mysql);
      final sql = grammar.jsonUpdate(grammar.wrap('meta'), [
        (['n', 'a', 'x'], 1),
        (['n'], {'size': 12}),
        (['n', 'a', 'y'], 2),
        (['n', 'a', 'z'], 3),
        (['n', 'a'], {'size': 13}),
        (['n', 'a', 'w'], 4),
      ], Compilation(grammar));
      expect('json_insert('.allMatches(sql), hasLength(2), reason: sql);
    });

    test('and is as ever for one key, and for the items of a list', () {
      expect(
        written(SqlDialect.postgres, ['a']),
        "jsonb_set(coalesce(\"meta\"::jsonb, '{}'::jsonb), '{\"a\"}', "
        r'$1::jsonb)',
      );
      expect(
        written(SqlDialect.mysql, ['a']),
        r"""json_set(coalesce(`meta`, '{}'), '$."a"', ?)""",
      );
      for (final path in [
        ['a[0]', 'b'],
        ['a', '0', 'b'],
      ]) {
        for (final dialect in [SqlDialect.postgres, SqlDialect.mysql]) {
          expect(
            written(dialect, path),
            isNot(anyOf(contains('insert'), contains('->'))),
          );
        }
      }
    });

    test('the path of a PostgreSQL update quotes its keys', () {
      final pg = QueryGrammar.forDialect(SqlDialect.postgres);
      expect(
        pg.jsonUpdate('"meta"', [
          (['null', 'items[0]'], 1),
        ], Compilation(pg)),
        contains("'{\"null\",\"items\",\"0\"}'"),
      );
    });

    test('a path cannot carry SQL', () {
      final grammar = QueryGrammar.forDialect(SqlDialect.postgres);
      for (final selector in [
        "meta->a' OR 1=1 --",
        'meta->a"b',
        'meta->',
        'meta->>a',
        'me ta->a',
      ]) {
        expect(
          () => grammar.wrap(selector),
          throwsArgumentError,
          reason: selector,
        );
      }
    });
  });

  void suite(String name, String jsonType, DatabaseManager Function() open) {
    group(name, () {
      late DatabaseManager db;

      setUp(() async {
        db = open();
        await db.statement('DROP TABLE IF EXISTS json_rows');
        await db.statement(
          'CREATE TABLE json_rows (id INTEGER PRIMARY KEY, meta $jsonType, name TEXT)',
        );
        await db.table('json_rows').insert([
          {
            'id': 1,
            'name': 'a',
            'meta': jsonEncode({
              'lang': 'id',
              'n': {'x': 1},
            }),
          },
          {
            'id': 2,
            'name': 'b',
            'meta': jsonEncode({'lang': 'en'}),
          },
        ]);
      });

      tearDown(() async {
        await db.statement('DROP TABLE IF EXISTS json_rows');
        await db.closeAll();
      });

      Future<Map<String, Object?>> meta(int id) async {
        final row = (await db.table('json_rows').where('id', id).first())!;
        return switch (row['meta']) {
          final String text => jsonDecode(text) as Map<String, Object?>,
          final other => other! as Map<String, Object?>,
        };
      }

      test('where', () async {
        final rows = await db
            .table('json_rows')
            .where('meta->lang', 'id')
            .get();
        expect(rows.single['id'], 1);
      });

      test('where with a number and a boolean', () async {
        await db.table('json_rows').where('id', 2).update({
          'meta->on': true,
          'meta->x': 7,
        });
        final number = await db.table('json_rows').where('meta->x', 7).get();
        expect(number.single['id'], 2);
        final flag = await db.table('json_rows').where('meta->on', true).get();
        expect(flag.single['id'], 2);
      });

      test('whereJsonContains on a path', () async {
        await db.table('json_rows').where('id', 1).update({
          'meta->list': [1, 'two'],
        });
        final contains = db.table('json_rows').whereJsonContains;
        expect((await contains('meta->list', 1).get()).single['id'], 1);
        expect(
          (await db
                  .table('json_rows')
                  .whereJsonContains('meta->list', 'two')
                  .get())
              .single['id'],
          1,
        );
        expect(
          await db.table('json_rows').whereJsonContains('meta->list', 9).get(),
          isEmpty,
        );
      });

      test('whereJsonContains on a path: a list, and a missing path', () async {
        if (db.dialectOf() == SqlDialect.sqlite) {
          await db.table('json_rows').where('id', 1).update({
            'meta->list': [1, 'two', 3],
          });
          Future<Object?> ids(Object? value, {bool not = false}) => db
              .table('json_rows')
              .whereJsonContains('meta->list', value, not: not)
              .pluck('id');
          expect(await ids(['two', 1]), [1]);
          expect(await ids(['two', 9]), isEmpty);
          expect(await ids(['two', 9], not: true), [1]);
          // A scalar is not JSON text of its own.
          expect(
            await db
                .table('json_rows')
                .whereJsonContains('meta->lang', 'en')
                .pluck('id'),
            [2],
          );
        }
      });

      test(
        'whereJsonLength where a row has null, or nothing, at the path',
        () async {
          await db.table('json_rows').insert([
            for (final (id, meta) in [
              (3, '{"tags":["a","b"]}'),
              (4, '{"tags":null}'),
              (5, '{"tags":[]}'),
            ])
              {'id': id, 'name': 'n$id', 'meta': meta},
          ]);
          Future<Object> ids(String operator, int length) => db
              .table('json_rows')
              .whereJsonLength('meta->tags', operator, length)
              .orderBy('id')
              .pluck('id');
          expect(await ids('>', 1), [3]);
          // To SQLite and Laravel's query for it a null is a list of none; on
          // MySQL it is one value.
          expect(await ids('=', 0), contains(5));
        },
      );

      test('a key named null', () async {
        await db.table('json_rows').where('id', 1).update({
          'meta->null': 'x',
          'meta->NULL': 'y',
        });
        expect(await meta(1), containsPair('null', 'x'));
        expect(await meta(1), containsPair('NULL', 'y'));
        expect(
          await db.table('json_rows').where('meta->null', 'x').pluck('id'),
          [1],
        );
      });

      test('orderBy', () async {
        final rows = await db
            .table('json_rows')
            .orderBy('meta->lang', 'desc')
            .get();
        expect([for (final r in rows) r['id']], [1, 2]);
      });

      test('pluck of a path gives its values, also as the keys', () async {
        QueryBuilder rows() => db.table('json_rows').orderBy('id');
        expect(await rows().pluck('meta->lang'), ['id', 'en']);
        expect(await rows().pluck('json_rows.meta->lang'), ['id', 'en']);
        expect(await rows().pluck('meta->lang as l'), ['id', 'en']);
        expect(await rows().pluck('meta->lang AS l'), ['id', 'en']);
        expect(await rows().pluck('meta->lang', 'id'), {1: 'id', 2: 'en'});
        expect(await rows().pluck('name', 'meta->lang'), {
          'id': 'a',
          'en': 'b',
        });
        expect(await rows().pluck('name AS n', 'meta->lang  As  l'), {
          'id': 'a',
          'en': 'b',
        });
        // Two paths, which PostgreSQL gives one and the same name.
        expect(await rows().pluck('meta->n->x', 'meta->lang'), {
          'id': anyOf(1, '1'),
          'en': null,
        });
        expect(await rows().pluck('meta->lang', 'meta->lang'), {
          'id': 'id',
          'en': 'en',
        });
      });

      test('update keeps the other keys, and the JSON types', () async {
        await db.table('json_rows').where('id', 1).update({
          'name': 'z',
          'meta->lang': 'en',
          'meta->flag': true,
          'meta->count': 3,
          'meta->list': [1, 2],
          'meta->n->x': 2,
        });
        expect(await meta(1), {
          'lang': 'en',
          'n': {'x': 2},
          'flag': true,
          'count': 3,
          'list': [1, 2],
        });
        final row = (await db.table('json_rows').where('id', 1).first())!;
        expect(row['name'], 'z');
      });
    }, tags: name == 'postgres' ? 'integration' : null);
  }

  suite(
    'sqlite',
    'TEXT',
    () => DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    ),
  );

  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null) {
    final url = Uri.parse(pg);
    suite(
      'postgres',
      'JSONB',
      () => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'pgsql',
          connections: {
            'pgsql': ConnectionConfig(
              driver: 'pgsql',
              host: url.host,
              port: url.port,
              database: url.path.substring(1),
              username: url.userInfo.split(':').first,
              password: url.userInfo.split(':').last,
            ),
          },
        ),
      ),
    );
  }
}
