import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// update({'meta->ui->theme': 'dark'}) where the document has no `ui` yet:
// SQLite makes it, PostgreSQL and MySQL would write nothing and say nothing.

void main() => forEachDatabase(jsonParentTests);

/// A JSON path is written with the objects above it.
void jsonParentTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['jp_rows']);
    addTearDown(() => schema.dropIfExists('jp_rows'));
    await schema.create('jp_rows', (t) {
      t.integer('id').primary();
      t.json('meta').nullable();
    });
    await db.table('jp_rows').insert([
      {
        'id': 1,
        'meta': jsonEncode({
          'lang': 'id',
          'n': {'x': 1},
        }),
      },
      {
        'id': 2,
        'meta': jsonEncode({'lang': 'en'}),
      },
    ]);
  });

  Future<Map<String, Object?>> meta(int id) async =>
      switch (await db.table('jp_rows').where('id', id).value<Object>('meta')) {
        final String text => jsonDecode(text) as Map<String, Object?>,
        final other => other! as Map<String, Object?>,
      };

  test('a path whose parents are missing is written with them', () async {
    final rows = db.table('jp_rows');
    await rows.insert({'id': 3, 'meta': null});
    for (final id in [1, 2, 3]) {
      await rows.clone().where('id', id).update({
        'meta->ui->theme->name': 'dark',
        'meta->ui->size': 12,
        'meta->n->y': true,
      });
    }
    final ui = {
      'theme': {'name': 'dark'},
      'size': 12,
    };
    expect(await meta(1), {
      'lang': 'id',
      'n': {'x': 1, 'y': true},
      'ui': ui,
    });
    expect(await meta(2), {
      'lang': 'en',
      'n': {'y': true},
      'ui': ui,
    });
    expect(await meta(3), {
      'n': {'y': true},
      'ui': ui,
    });
    // What is there already stays, beside what is written.
    await rows.clone().where('id', 1).update({'meta->ui->theme->x': 1});
    expect((await meta(1))['ui'], {
      'theme': {'name': 'dark', 'x': 1},
      'size': 12,
    });
  });

  test('a parent written in the same update', () async {
    await db.table('jp_rows').where('id', 2).update({
      'meta->ui': {'size': 12},
      'meta->ui->theme': 'dark',
    });
    expect((await meta(2))['ui'], {'size': 12, 'theme': 'dark'});
  });

  test('and one far below it', () async {
    for (final id in [1, 2]) {
      await db.table('jp_rows').where('id', id).update({
        'meta->n': {
          'size': 12,
          'theme': {'x': 1},
        },
        'meta->n->theme->name': 'dark',
        'meta->n->a->b->c': [1],
        'meta->lang': 'en',
      });
      expect(await meta(id), {
        'lang': 'en',
        'n': {
          'size': 12,
          'theme': {'x': 1, 'name': 'dark'},
          'a': {
            'b': {
              'c': [1],
            },
          },
        },
      });
    }
  });

  test('and many far below it', () async {
    await db.table('jp_rows').where('id', 1).update({
      'meta->n->a->b->gone': 1,
      'meta->n': {'size': 12},
      for (var i = 0; i < 10; i++) 'meta->n->a->b->k$i': i,
      'meta->n->a': {'size': 13},
      'meta->n->a->b->last': 14,
      'meta->n->a->c->last': 15,
    });
    expect((await meta(1))['n'], {
      'size': 12,
      'a': {
        'size': 13,
        'b': {'last': 14},
        'c': {'last': 15},
      },
    });
    await db.table('jp_rows').where('id', 2).update({
      'meta->n': {'size': 12},
      for (var i = 0; i < 10; i++) 'meta->n->a->b->k$i': i,
    });
    expect((await meta(2))['n'], {
      'size': 12,
      'a': {
        'b': {for (var i = 0; i < 10; i++) 'k$i': i},
      },
    });
  });

  test('a raw value above others is worked out once for each row', () async {
    if (db.grammarFor().dialect != SqlDialect.postgres) {
      return;
    }
    await db.statement('DROP SEQUENCE IF EXISTS jp_calls');
    await db.statement('CREATE SEQUENCE jp_calls');
    addTearDown(() => db.statement('DROP SEQUENCE jp_calls'));
    await db.table('jp_rows').update({
      'meta->n': RawExpression("jsonb_build_object('t', nextval('jp_calls'))"),
      for (var i = 0; i < 4; i++) 'meta->n->a->b->k$i': i,
    });
    expect(
      {(await meta(1))['n'], (await meta(2))['n']}.map((n) => (n! as Map)['t']),
      unorderedEquals([1, 2]),
    );
    final next = await db.select("SELECT nextval('jp_calls') AS n");
    expect(next.single['n'], 3);
  });
}
