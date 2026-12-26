@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class _Shift extends Model {
  static final ModelDefinition<_Shift> definition = ModelDefinition<_Shift>(
    table: 'pg_shifts',
    factory: _Shift.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<_Shift> get modelDefinition => definition;
}

/// A `time` and an `interval` of PostgreSQL (`DARAVEL_TEST_PG`) are written to
/// JSON as the text the server shows, which is what Laravel answers.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('JSON of time and interval', () {
    late DatabaseManager db;
    const times = [
      '03:04:05',
      '00:00:00',
      '23:59:59.999999',
      '10:11:12.5',
      '10:11:12.000001',
      '24:00:00',
    ];
    const spans = [
      '00:00:00',
      '1 day',
      '-1 days',
      '2 days 03:04:05.6',
      '1 year 2 mons 3 days 04:05:06',
      '1 mon',
      '-1 years -2 mons',
      '1 year -1 days',
      '-1 days +02:03:04',
      '-00:00:00.5',
      '100:00:00',
      '-1 mons +1 day -00:00:01',
      '2 years 11 mons',
    ];

    setUp(() async {
      db = postgresFromUrl(url!);
      await db.statement('DROP TABLE IF EXISTS pg_shifts');
      await db.statement(
        'CREATE TABLE pg_shifts (id SERIAL PRIMARY KEY, starts TIME, '
        'lasts INTERVAL, all_starts TIME[])',
      );
    });

    test('of a model, of a row, and as Cast.string reads it', () async {
      for (var i = 0; i < spans.length; i++) {
        await db.statement(
          'INSERT INTO pg_shifts (starts, lasts, all_starts) VALUES '
          "(?::text::time, ?::text::interval, '{08:00,09:30:00.25}')",
          [times[i % times.length], spans[i]],
        );
      }
      final texts = await db.select(
        'SELECT id, starts::text AS starts, lasts::text AS lasts '
        'FROM pg_shifts ORDER BY id',
      );
      expect([for (final row in texts) row['lasts']], spans);
      final expected = [
        for (final row in texts)
          {
            ...row,
            'all_starts': ['08:00:00', '09:30:00.25'],
          },
      ];

      final models = await _Shift.definition.query(db: db).orderBy('id').get();
      expect(models.toJson(), expected);
      final rows = await db.select('SELECT * FROM pg_shifts ORDER BY id');
      for (final response in [
        Response.json(models),
        Response.json(rows),
        Response.json(rows, phpCompatible: true),
      ]) {
        final text = await response.bodyText();
        expect(text, jsonEncode(expected));
      }
      expect([for (final row in rows) Cast.string.get(row['lasts'])], spans);
      expect(Cast.string.get(rows.first['starts']), '03:04:05');
    });
  }, skip: url == null ? 'DARAVEL_TEST_PG is not set' : false);
}
