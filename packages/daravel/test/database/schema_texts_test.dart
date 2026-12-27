import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The texts a migration writes into its statements: a default, the values
/// of an enumeration, a comment. Also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`), where a backslash in a
/// string starts an escape.
void schemaTextTests(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    schema = await freshSchema(db, ['st_texts']);
    addTearDown(() => schema.dropIfExists('st_texts'));
  });

  const type = r'App\Models\User';
  // Its last backslash would take the quote that ends the string.
  const folder = 'C:\\new\\';
  const quoted = r"it's a \' and a \n";

  Future<Map<String, Object?>> inserted(int id) async {
    await db.table('st_texts').insert({'id': id});
    return (await db.table('st_texts').where('id', id).first())!;
  }

  test('a default keeps its backslashes', () async {
    await schema.create('st_texts', (t) {
      t.integer('id').primary();
      t.string('type').defaultTo(type);
    });
    expect(await inserted(1), {'id': 1, 'type': type});
    await schema.table('st_texts', (t) {
      t.string('type').defaultTo(folder).change();
      t.string('quoted').defaultTo(quoted);
    });
    expect(await inserted(2), {'id': 2, 'type': folder, 'quoted': quoted});
  });

  test('and so do the values of an enumeration, and a comment', () async {
    await schema.create('st_texts', (t) {
      t.integer('id').primary();
      t.enumeration('type', [type, folder, 'x']).defaultTo(type);
      t.string('note').nullable().comment(quoted);
    });
    await db.table('st_texts').insert([
      {'id': 1, 'type': folder},
      {'id': 2, 'type': type},
    ]);
    expect((await inserted(3))['type'], type);
    expect(await db.table('st_texts').where('type', folder).pluck('id'), [1]);
    await schema.table('st_texts', (t) {
      t.enumeration('type', [type, folder, quoted]).defaultTo(quoted).change();
    });
    expect((await inserted(4))['type'], quoted);
    expect((await db.table('st_texts').find(1))!['type'], folder);
    final comment = switch (db.dialectOf(null)) {
      SqlDialect.sqlite => null,
      SqlDialect.postgres =>
        "SELECT col_description('st_texts'::regclass, 3) AS text",
      _ =>
        'SELECT column_comment AS text FROM information_schema.columns '
            "WHERE table_schema = DATABASE() AND table_name = 'st_texts' "
            "AND column_name = 'note'",
    };
    if (comment != null) {
      expect((await db.select(comment)).single['text'], quoted);
    }
  });
}

void main() {
  forEachDatabase(schemaTextTests);
  forEachDatabase((open) {
    test(
      'also where PostgreSQL reads a backslash as an escape',
      skip: open == sqliteInMemory ? 'PostgreSQL only' : false,
      () async {
        final db = open();
        addTearDown(db.closeAll);
        await freshSchema(db, ['st_escapes']);
        await db.transaction(() async {
          await db.statement('SET LOCAL standard_conforming_strings = off');
          final schema = SchemaBuilder(await db.executor());
          await schema.create('st_escapes', (t) {
            t.integer('id').primary();
            t.string('type').defaultTo(r'App\Models\User');
          });
          await db.table('st_escapes').insert({'id': 1});
          expect(
            await db.table('st_escapes').value<Object?>('type'),
            r'App\Models\User',
          );
          await schema.drop('st_escapes');
        });
      },
    );
  });
}
