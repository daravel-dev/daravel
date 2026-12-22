@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// PostgreSQL's dates go on to the year 5874897 and its timestamps to
/// 294276, a [DateTime] ends in September 275760: a row gives what lies past
/// that as PostgreSQL's text, and so does a range one of whose bounds is
/// `infinity` or lies there.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('PostgreSQL', () {
    late DatabaseManager db;

    // One connection, so that the session tells whether it was closed.
    setUp(() => db = postgresFromUrl(url!, pool: 1));
    tearDown(() => db.closeAll());

    Future<Object?> session() async =>
        (await db.select('SELECT pg_backend_pid() AS id')).single['id'];

    /// The value of [expression], read over a connection that stays.
    Future<Object?> read(
      String expression, [
      List<Object?> b = const [],
    ]) async {
      final before = await session();
      final row = (await db.select(
        'SELECT $expression AS value, 7 AS n',
        b,
      )).single;
      expect(row['n'], 7);
      expect(await session(), before, reason: 'the connection was closed');
      return row['value'];
    }

    for (final (expression, text) in const [
      ("'5874897-01-01'::date", '5874897-01-01'),
      ("'5874897-12-31'::date", '5874897-12-31'),
      ("'275760-09-14'::date", '275760-09-14'),
      ("'294276-01-01'::timestamp", '294276-01-01 00:00:00'),
      (
        "'275760-09-13 00:00:00.000001'::timestamp",
        '275760-09-13 00:00:00.000001',
      ),
      ("'294276-12-31 23:59:59.5'::timestamptz", '294276-12-31 23:59:59.5+00'),
    ]) {
      test('$expression is its text', () async {
        expect(await read(expression), text);
        // As the server prints it.
        expect(await read('($expression)::text'), text);
      });
    }

    test('the last and the first date a DateTime holds are dates', () async {
      final last = DateTime.utc(275760, 9, 13);
      for (final type in ['date', 'timestamp', 'timestamptz']) {
        expect(await read("'275760-09-13'::$type"), last);
        expect(
          await read("'4714-11-24 BC'::$type"),
          DateTime.utc(-4713, 11, 24),
        );
      }
    });

    test('an array gives the text beside its dates', () async {
      final day = DateTime.utc(2024, 1, 2);
      expect(await read("'{2024-01-02,5874897-01-01,NULL}'::date[]"), [
        day,
        '5874897-01-01',
        null,
      ]);
      expect(await read("'{294276-01-01,2024-01-02}'::timestamp[]"), [
        '294276-01-01 00:00:00',
        day,
      ]);
      expect(await read("'{294276-01-01,infinity}'::timestamptz[]"), [
        '294276-01-01 00:00:00+00',
        'infinity',
      ]);
    });

    group('a range', () {
      for (final range in const [
        "'[2024-01-01,infinity)'::daterange",
        "'[2024-01-01,infinity]'::daterange",
        "'[-infinity,2024-01-01)'::daterange",
        "'[-infinity,infinity]'::daterange",
        "'[-infinity,)'::daterange",
        "'(,infinity]'::daterange",
        "'[2024-01-01,5874897-01-01)'::daterange",
        "'[4713-01-01 BC,infinity)'::daterange",
        "'[2024-01-01,infinity)'::tsrange",
        "'(2024-01-01 10:00:00.5,infinity]'::tsrange",
        "'[0044-03-15 12:00 BC,294276-01-01]'::tsrange",
        "'[-infinity,2024-01-01]'::tsrange",
        "'[2024-01-01,infinity)'::tstzrange",
        "'(-infinity,2024-01-01 10:00+07)'::tstzrange",
        "'[294276-01-01,)'::tstzrange",
      ]) {
        test('$range is its text', () async {
          expect(await read(range), await read('($range)::text'));
        });
      }

      test('has the text of the server for any date', () async {
        for (final (range, type, from, step, last) in const [
          // To the end of the type.
          ('daterange', 'date', '4714-11-24 BC', '1234567', 1739),
          (
            'tsrange',
            'timestamp',
            '4714-11-24 BC',
            "'54321 days 01:02:03.0405'::interval",
            2000,
          ),
          // Over the change of the era, and the years of four digits.
          ('daterange', 'date', '0005-01-01 BC', '1', 4000),
          (
            'tstzrange',
            'timestamptz',
            '0403-01-01 BC',
            "'999 days 00:00:00.5'::interval",
            4000,
          ),
        ]) {
          final rows = await db.select('''
            SELECT span, span::text AS text FROM (
              SELECT $range('$from'::$type + i * $step, 'infinity') AS span
              FROM generate_series(0, $last) i
            ) s''');
          expect(rows, hasLength(last + 1));
          for (final row in rows) {
            expect(row['span'], row['text']);
          }
        }
      });

      test('that is open on a side, empty or finite is the range of '
          'package:postgres', () async {
        final day = DateTime.utc(2024, 1, 2);
        final bounds = pg.Bounds(pg.Bound.inclusive, pg.Bound.exclusive);
        expect(
          await read("'[2024-01-02,)'::daterange"),
          pg.DateRange(day, null, bounds),
        );
        expect(
          await read("'(,2024-01-02)'::tstzrange"),
          pg.DateTimeRange(null, day, bounds),
        );
        expect(
          await read("'[2024-01-02,2025-01-01)'::tsrange"),
          pg.DateTimeRange(day, DateTime.utc(2025), bounds),
        );
        expect(await read("'(,)'::daterange"), isA<pg.DateRange>());
        expect(await read("'empty'::daterange"), pg.DateRange.empty());
        expect(await read('NULL::daterange'), isNull);
      });

      test('reaches JSON, and is written back as it was read', () async {
        final schema = await freshSchema(db, ['pg_spans']);
        await schema.create('pg_spans', (t) => t.id());
        await db.statement(
          'ALTER TABLE pg_spans ADD COLUMN span tstzrange, ADD COLUMN day date',
        );
        await db.statement(
          "INSERT INTO pg_spans (span, day) VALUES "
          "('[2024-01-01,infinity)', '5874897-01-01')",
        );
        final row = (await db.table('pg_spans').get()).single;
        expect(jsonDecode(Response.encodeJson(row)), {
          'id': 1,
          'span': '["2024-01-01 00:00:00+00",infinity)',
          'day': '5874897-01-01',
        });
        await db.table('pg_spans').insert({
          'span': row['span'],
          'day': row['day'],
        });
        expect(
          (await db.select(
            'SELECT count(*) AS n FROM (SELECT DISTINCT span, day '
            'FROM pg_spans) d',
          )).single['n'],
          1,
        );
      });
    });

    group('a list with dates and texts', () {
      for (final type in ['date', 'timestamp', 'timestamptz']) {
        test('is written back to a $type[] as it was read', () async {
          final schema = await freshSchema(db, ['pg_days']);
          await schema.create('pg_days', (t) => t.id());
          await db.statement('ALTER TABLE pg_days ADD COLUMN days $type[]');
          await db.statement(
            "INSERT INTO pg_days (days) VALUES ('{2024-01-02,infinity,NULL,"
            "-infinity,0044-03-15 BC,12024-01-01,290000-01-01}')",
          );
          final days = (await db.table('pg_days').get()).single['days'];
          expect((days! as List).first, isA<DateTime>());
          await db.table('pg_days').insert({'days': days});
          await db.table('pg_days').where('id', 2).update({'days': days});
          expect(
            (await db.select(
              'SELECT count(DISTINCT days) AS n, count(*) AS rows FROM pg_days',
            )).single,
            {'n': 1, 'rows': 2},
          );
        });
      }

      test('takes a local date as the instant it is', () async {
        final at = DateTime(2024, 1, 2, 3, 4, 5, 6, 7);
        expect(
          await read('?::timestamptz[]', [
            [at, 'infinity'],
          ]),
          [at.toUtc(), 'infinity'],
        );
      });

      test('takes the dates of rows', () async {
        final day = await read("'2024-01-02'::date");
        expect(day, isA<DatabaseDateTime>());
        expect(
          await read('?::date[]', [
            [day, day],
          ]),
          [day, day],
        );
        expect(
          await read('?::date[]', [
            [day, 'infinity', null],
          ]),
          [day, 'infinity', null],
        );
      });

      test('with anything else is refused as before', () async {
        for (final other in [1, 'draft', '2024-01-02']) {
          await expectLater(
            db.select('SELECT ?::text[] AS value', [
              [DateTime.utc(2024), other],
            ]),
            throwsA(anything),
            reason: '$other',
          );
        }
        expect(await read('1'), 1);
      });
    });

    test('a transaction goes on after them', () async {
      final read = await db.transaction(() async {
        await db.select("SELECT '294276-01-01'::timestamp AS a");
        await db.select("SELECT '[2024-01-01,290000-01-01)'::daterange AS a");
        return (await db.select('SELECT 1 AS one')).single['one'];
      });
      expect(read, 1);
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
