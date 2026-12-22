@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The statement of the upgrade note, for [column] of `pg_text_dates`.
String _unquote(String column) =>
    "UPDATE pg_text_dates SET $column = btrim($column::text, '''') "
    "WHERE $column::text ~ "
    r"""'^''\d{4,6}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}Z( BC)?''$'""";

/// A single date bound as text is the text it has in a list, without the
/// quotes `package:postgres` puts around it.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('PostgreSQL', () {
    late DatabaseManager db;

    setUp(() async {
      db = postgresFromUrl(url!);
      await db.statement('DROP TABLE IF EXISTS pg_text_dates');
      await db.statement(
        'CREATE TABLE pg_text_dates (id serial, t text, v varchar(40), '
        'c char(30), js jsonb)',
      );
    });
    tearDown(() async {
      await db.statement('DROP TABLE IF EXISTS pg_text_dates');
      await db.closeAll();
    });

    final utc = DateTime.utc(2024, 7, 1, 17, 30);
    final dates = <(DateTime, String)>[
      (utc, '2024-07-01T17:30:00.000Z'),
      (utc.toLocal(), '2024-07-01T17:30:00.000Z'),
      (DatabaseDateTime(utc, 'x'), '2024-07-01T17:30:00.000Z'),
      (
        DateTime.utc(2024, 7, 1, 17, 30, 0, 0, 1500),
        '2024-07-01T17:30:00.001500Z',
      ),
      (DateTime.utc(1), '0001-01-01T00:00:00.000Z'),
      (DateTime.utc(0), '0001-01-01T00:00:00.000Z BC'),
      (DateTime.utc(-43, 3, 15), '0044-03-15T00:00:00.000Z BC'),
      (DateTime.utc(12024), '012024-01-01T00:00:00.000Z'),
    ];

    test('is stored without quotes, alone as in a list', () async {
      final now = Clock.nowIn('Asia/Tokyo');
      for (final (date, text) in [
        ...dates,
        (now, DateTime.parse(now.toUtc().toIso8601String()).toIso8601String()),
      ]) {
        final row = (await db.select(
          "SELECT ?::text AS alone, ? || 'x' AS joined, COALESCE(NULL::text, "
          "?) AS other, to_jsonb(?::varchar) #>> '{}' AS json, "
          '(?::text[])[1] AS list, (?::text[])[1] AS mixed',
          [
            date,
            date,
            date,
            date,
            [date],
            [date, 'infinity'],
          ],
        )).single;
        expect(row, {
          'alone': text,
          'joined': '${text}x',
          'other': text,
          'json': text,
          'list': text,
          'mixed': text,
        });
      }
    });

    test('is stored so by insert and update, and found', () async {
      const text = '2024-07-01T17:30:00.000Z';
      final table = db.table('pg_text_dates');
      await table.insert({'t': utc, 'v': utc, 'c': utc});
      expect((await table.first())!, containsPair('t', text));
      await table.update({'t': 'x'});
      await db.table('pg_text_dates').update({'t': utc});
      final row = (await db.table('pg_text_dates').first())!;
      expect([row['t'], row['v'], row['c']], [text, text, text.padRight(30)]);
      await db.table('pg_text_dates').update({
        'js': {'at': text},
      });
      for (final column in ['t', 'v', 'c', 'js->at']) {
        expect(
          await db.table('pg_text_dates').where(column, utc).count(),
          1,
          reason: column,
        );
      }
    });

    test('means the same instant to the date types', () async {
      for (final (date, _) in dates) {
        for (final type in ['timestamp', 'timestamptz', 'date']) {
          final row = (await db.select(
            "SELECT ?::$type = (timestamptz 'epoch' + ? * interval '1 day' + "
            "? * interval '1 microsecond')::$type AS same",
            [
              date,
              date.microsecondsSinceEpoch ~/ Duration.microsecondsPerDay,
              date.microsecondsSinceEpoch.remainder(
                Duration.microsecondsPerDay,
              ),
            ],
          )).single;
          expect(row['same'], isTrue, reason: '$date as $type');
        }
      }
    });

    test('the statement of the upgrade note takes off the quotes of dates '
        'alone, once', () async {
      const kept = [
        '2024-07-01T17:30:00.000Z',
        "'2024-07-01'",
        "it's '2024-07-01T17:30:00.000Z'",
        "'hello'",
        '',
        null,
      ];
      for (final text in [
        "'2024-07-01T17:30:00.000Z'",
        "'2024-07-01T17:30:00.001500Z'",
        "'0044-03-15T00:00:00.000Z BC'",
        "'012024-01-01T00:00:00.000Z'",
        ...kept,
      ]) {
        await db.table('pg_text_dates').insert({'t': text});
      }
      expect(await db.statement(_unquote('t')), 4);
      expect(await db.statement(_unquote('t')), 0);
      final rows = await db.select('SELECT t FROM pg_text_dates ORDER BY id');
      expect(rows.map((row) => row['t']), [
        '2024-07-01T17:30:00.000Z',
        '2024-07-01T17:30:00.001500Z',
        '0044-03-15T00:00:00.000Z BC',
        '012024-01-01T00:00:00.000Z',
        ...kept,
      ]);
      // A char(n) pads its value: the regular expression sees the text only.
      await db.table('pg_text_dates').update({
        'c': "'2024-07-01T17:30:00.000Z'",
      });
      expect(await db.statement(_unquote('c')), 10);
      expect(await db.table('pg_text_dates').where('c', utc).count(), 10);
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
