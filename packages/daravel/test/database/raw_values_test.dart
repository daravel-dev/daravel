import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `DB.raw()` where a condition or an update takes a value: written into the
/// statement as it is, as Laravel's `Grammar::parameter()` does. Also run on
/// MySQL and MariaDB (`daravel_mysql/test/orm_matrix_test.dart`).
void rawValueTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['rv_events']);
    addTearDown(() => schema.dropIfExists('rv_events'));
    await schema.create('rv_events', (t) {
      t.id();
      t.integer('score');
      t.dateTime('held_at');
      t.json('meta').nullable();
    });
    await db.table('rv_events').insert([
      for (var i = 1; i <= 4; i++)
        {
          'score': i,
          'held_at': '2026-0$i-0$i 0$i:00:00',
          'meta': jsonEncode({
            'n': i,
            'tags': [for (var tag = 1; tag <= i; tag++) 't$tag'],
          }),
        },
    ]);
  });

  QueryBuilder events() => db.table('rv_events');
  Future<Object?> scores(QueryBuilder query) =>
      query.orderBy('id').pluck('score');
  bool isPostgres() => db.dialectOf(null) == SqlDialect.postgres;

  test('whereBetween', () async {
    expect(
      await scores(
        events()
            .where('score', '<', 100)
            .whereBetween('score', db.raw('1 + 1'), db.raw('? + 2', [1]))
            .where('id', '>', 0),
      ),
      [2, 3],
    );
    expect(
      await scores(
        events().whereBetween('score', 2, db.raw('2 + 1'), not: true),
      ),
      [1, 4],
    );
    // The same query with another expression is another text.
    expect(
      await scores(
        events().whereBetween('score', db.raw('3'), db.raw('2 + 2')),
      ),
      [3, 4],
    );
  });

  test('whereIn', () async {
    expect(
      await scores(
        events()
            .where('score', '<', 100)
            .whereIn('score', [
              1,
              db.raw('1 + ?', [1]),
              4,
            ])
            .where('id', '>', 0),
      ),
      [1, 2, 4],
    );
  });

  test('whereDay and its like', () async {
    expect(await scores(events().whereDay('held_at', db.raw('1 + 1'))), [2]);
    expect(
      await scores(events().whereMonth('held_at', '>=', db.raw('? + 1', [2]))),
      [3, 4],
    );
    expect(await scores(events().whereYear('held_at', db.raw('2000 + 26'))), [
      1,
      2,
      3,
      4,
    ]);
    expect(
      await scores(events().whereDate('held_at', '=', db.raw("'2026-02-02'"))),
      [2],
    );
  });

  test('having', () async {
    expect(
      await events()
          .select(['score'])
          .where('score', '<', 100)
          .groupBy(['score'])
          .having('score', '>', db.raw('1 + ?', [1]))
          .orHaving('score', '=', db.raw('2 - 1'))
          .orderBy('score')
          .pluck('score'),
      [1, 3, 4],
    );
  });

  test('whereJsonContains and whereJsonLength', () async {
    final tag = db.raw(switch (db.dialectOf(null)) {
      SqlDialect.sqlite => "'t3'",
      SqlDialect.postgres => "'\"t3\"'::jsonb",
      _ => "'\"t3\"'",
    });
    expect(await scores(events().whereJsonContains('meta->tags', tag)), [3, 4]);
    expect(
      await scores(
        events().whereJsonLength('meta->tags', '<', db.raw('1 + ?', [1])),
      ),
      [1],
    );
  });

  test('an update of a JSON path', () async {
    // jsonb_set() of PostgreSQL takes a jsonb.
    final next = isPostgres() ? 'to_jsonb(score + ?::int)' : 'score + ?';
    await events().where('score', 2).update({
      'meta->n': db.raw(next, [10]),
      'meta->name': 'two',
      'meta->tags': ['x'],
      'held_at': '2027-01-01 00:00:00',
    });
    final row = await events().where('score', 2).first();
    final meta = switch (row!['meta']) {
      final String text => jsonDecode(text),
      final value => value,
    };
    expect(meta, {
      'n': 12,
      'tags': ['x'],
      'name': 'two',
    });
    expect('${row['held_at']}', startsWith('2027-01-01'));
  });

  test('a binding behind a text with a quote and a comment, in raw '
      'SQL', () async {
    final isMySql = db.dialectOf(null).isMySqlFamily;
    final text = isMySql ? r"'it\'s ?'" : "'it''s ?'";
    final comment = isMySql ? '#' : '--';
    for (final (value, bindings) in [
      ('?', [3]),
      (':score', {'score': 3}),
    ]) {
      final row = (await db.select(
        "SELECT $text AS quoted, score $comment it's a ?\n"
        'FROM rv_events WHERE score = $value',
        bindings,
      )).single;
      expect(row, {'quoted': "it's ?", 'score': 3}, reason: value);
    }
  });
}

void main() => forEachDatabase(rawValueTests);
