import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A `?` in a string, a quoted name or a comment of a raw fragment is text,
// as PDO reads it. PostgreSQL numbers its placeholders, and until 1.32 the
// first `?` of the fragment became `$1` wherever it stood.

void rawPlaceholderTests(DatabaseOpener open) {
  late DatabaseManager db;
  const tables = ['raw_notes'];

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, tables);
    addTearDown(() => schema.dropIfExists('raw_notes'));
    await schema.create('raw_notes', (t) {
      t.integer('id');
      t.string('note');
      t.json('meta').nullable();
    });
    await db.table('raw_notes').insert([
      {'id': 1, 'note': 'why?', 'meta': '{"admin": 1, "who": "a"}'},
      {'id': 2, 'note': 'why?', 'meta': '{"guest": 1}'},
      {'id': 3, 'note': "it's ?", 'meta': null},
    ]);
  });

  QueryBuilder notes() => db.table('raw_notes');
  Future<Object?> ids(QueryBuilder query) => query.orderBy('id').pluck('id');

  test('a ? in a string, before and after a placeholder', () async {
    expect(await ids(notes().whereRaw("note = 'why?' AND id = ?", [2])), [2]);
    expect(await ids(notes().whereRaw("id = ? AND note = 'why?'", [2])), [2]);
    expect(
      await ids(
        notes().whereRaw("note = 'it''s ?' AND id = ?", [3]).where('id', 3),
      ),
      [3],
    );
  });

  test('in a comment', () async {
    expect(
      await ids(notes().whereRaw('/* which? */ id = ? -- this one?\n', [2])),
      [2],
    );
  });

  test('in a select, an order and a having', () async {
    final rows = await notes()
        .selectRaw("CASE WHEN id = ? THEN 'yes?' ELSE 'no?' END AS answer", [1])
        .where('id', '<', 3)
        .orderByRaw("CASE WHEN note = 'why?' AND id = ? THEN 0 ELSE 1 END", [2])
        .get();
    expect([for (final row in rows) row['answer']], ['no?', 'yes?']);
    expect(
      await notes().select(['note']).groupBy(['note']).havingRaw(
        "note = 'why?' AND count(*) = ?",
        [2],
      ).get(),
      hasLength(1),
    );
  });

  group('PostgreSQL', () {
    bool postgres() => db.dialectOf() == SqlDialect.postgres;

    test('?? is the operator ?, as in PDO', () async {
      if (!postgres()) {
        return;
      }
      const has = "meta::jsonb ?? 'admin'";
      expect(await ids(notes().whereRaw('$has AND id = ?', [1])), [1]);
      expect(await ids(notes().whereRaw(has)), [1]);
      expect(
        await ids(
          notes().whereRaw("meta::jsonb ??| array['guest', ?]", ['none']),
        ),
        [2],
      );
      expect(
        await db.select('SELECT id FROM raw_notes WHERE $has AND id = ?', [1]),
        hasLength(1),
      );
      expect(
        await db.select('SELECT id FROM raw_notes WHERE $has AND id = :id', {
          'id': 1,
        }),
        hasLength(1),
      );
      expect(await db.select('SELECT id FROM raw_notes WHERE $has'), [
        {'id': 1},
      ]);
    });

    test('a lone ? without bindings stays the operator', () async {
      if (!postgres()) {
        return;
      }
      expect(await ids(notes().whereRaw("meta::jsonb ? 'admin'")), [1]);
    });

    test("an E'' string with an escaped quote", () async {
      if (!postgres()) {
        return;
      }
      expect(
        await ids(notes().whereRaw(r"note = E'it\'s ?' AND id = ?", [3])),
        [3],
      );
    });

    test('a value for a ? inside a string is refused', () {
      if (!postgres()) {
        return;
      }
      expect(
        () => notes().whereRaw("note LIKE '%?%'", ['why']).toSql(),
        throwsArgumentError,
      );
    });
  });
}

void main() => forEachDatabase(rawPlaceholderTests);
