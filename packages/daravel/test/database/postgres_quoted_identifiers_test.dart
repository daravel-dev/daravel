import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/schema/postgres_value_checks.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `quote_all_identifiers = on`, which a database, a role or the server can
/// set, puts quotes around every name that PostgreSQL prints. The schema is
/// read the same with it (`DARAVEL_TEST_PG`).
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];

  group(
    'the schema with quote_all_identifiers on',
    tags: 'integration',
    skip: url == null ? 'DARAVEL_TEST_PG is not set' : false,
    () {
      /// Runs [body] on a table made within a transaction with the setting,
      /// which is rolled back.
      Future<void> quoted(
        Future<void> Function(DatabaseManager db, SchemaBuilder schema) body,
      ) async {
        final db = postgresFromUrl(url!);
        addTearDown(db.closeAll);
        await db.rollbackAfter(() async {
          await db.statement('SET LOCAL quote_all_identifiers = on');
          final schema = SchemaBuilder(await db.executor());
          await schema.create('qi_posts', (t) {
            t.id();
            t.text('body').defaultTo('x');
            t.uuid('batch').nullable();
            t.enumeration('kind', ['a', 'b']).defaultTo('a');
            t.integer('views').defaultTo(-1);
            t.timestamp('at').useCurrent();
          });
          await body(db, schema);
        });
      }

      test('a serial column and the types', () async {
        await quoted((db, schema) async {
          final columns = await schema.getColumns('qi_posts');
          expect(
            [for (final column in columns) (column.name, column.type)],
            [
              ('id', 'bigint'),
              ('body', 'text'),
              ('batch', 'uuid'),
              ('kind', 'character varying'),
              ('views', 'integer'),
              ('at', 'timestamp(0) without time zone'),
            ],
          );
          expect(
            [
              for (final column in columns)
                if (column.autoIncrement) column.name,
            ],
            ['id'],
          );
          expect(
            [
              for (final column in columns)
                if (column.defaultIsExpression) column.name,
            ],
            ['id', 'at'],
          );
        });
      });

      test('an enumeration that takes one more value', () async {
        await quoted((db, schema) async {
          await schema.table('qi_posts', (t) {
            t.enumeration('kind', ['a', 'b', 'c']).defaultTo('a').change();
          });
          expect(
            (await db.select(
              'SELECT conname::text AS name FROM pg_constraint '
              "WHERE conrelid = 'qi_posts'::regclass AND contype = 'c'",
            )).map((row) => row['name']),
            ['qi_posts_kind_check'],
          );
          expect(await db.table('qi_posts').insert({'kind': 'c'}), 1);
        });
      });
    },
  );

  test('a check with every name in quotes', () {
    const listed = PostgresValueChecks.listedValues;
    for (final definition in const [
      'CHECK ((("kind")::"text" = ANY ((ARRAY[\'a\'::character varying, '
          '\'b\'::character varying])::"text"[])))',
      'CHECK ((("kind")::"text" = ANY (ARRAY[(\'a\'::character varying)::"text", '
          '(\'b\'::character varying)::"text"])))',
      'CHECK (("kind" = ANY (ARRAY[\'a\'::"text", \'b\'::"text"])))',
    ]) {
      expect(listed(definition, 'kind'), ['a', 'b'], reason: definition);
    }
    expect(listed('CHECK ((("kind")::"text" = \'a\'::"text"))', 'kind'), ['a']);
    expect(
      listed('CHECK ((("kind")::"text" <> \'a\'::"text"))', 'kind'),
      isNull,
    );
  });

  test('a sequence and a type with every name in quotes', () {
    ColumnInfo column(String type, String? dflt) =>
        const PostgresSchemaGrammar().columnInfo({
          'name': 'c',
          'type': type,
          'nullable': 'NO',
          'dflt': dflt,
        });
    final id = column('bigint', '"nextval"(\'"t_c_seq"\'::"regclass")');
    expect((id.autoIncrement, id.defaultIsExpression), (true, true));
    final batch = column('"uuid"', '"gen_random_uuid"()');
    expect((batch.type, batch.autoIncrement), ('uuid', false));
    expect(column('"text"', "'x'::\"text\"").defaultIsExpression, isFalse);
    // Without the setting too, a name that needs its quotes has them.
    expect(column('"other"."Mood"', null).type, 'other."Mood"');
    expect(column('"char"', null).type, '"char"');
    expect(column('"text"[]', null).type, 'text[]');
  });
}
