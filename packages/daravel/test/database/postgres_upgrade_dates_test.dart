@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The script for dates in the upgrade guide, `docs/guide/[page]`.
String _script(String page) =>
    RegExp(r'^```sql\n(.*?)^```', multiLine: true, dotAll: true)
        .allMatches(
          File(p.joinAll(['..', '..', 'docs', 'guide', ...page.split('/')]))
              .readAsStringSync()
              .replaceAll('\r\n', '\n'),
        )
        .map((match) => match[1]!)
        .singleWhere((script) => script.contains('btrim'));

/// Rows with dates as 1.29 to 1.31 wrote them, corrected as the upgrade guide
/// says, and what the changes to dates of 1.32 give together.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];

  test('both languages of the guide have the same script', () {
    expect(_script('id/upgrading.md'), _script('upgrading.md'));
  });

  group('PostgreSQL', () {
    late DatabaseManager db;

    setUp(() async {
      db = postgresFromUrl(url!);
      await db.statement('DROP TABLE IF EXISTS dates_corrected_132');
      await db.statement('DROP TABLE IF EXISTS pg_shifts');
      await db.statement(
        'CREATE TABLE pg_shifts (id serial, starts timestamp[], '
        'ends timestamp[], '
        'notes text[], tags varchar(40)[], note text, short varchar(40))',
      );
    });
    tearDown(() async {
      await db.statement('DROP TABLE IF EXISTS dates_corrected_132');
      await db.statement('DROP TABLE IF EXISTS pg_shifts');
      await db.closeAll();
    });

    final summer = DateTime.utc(2024, 7, 1, 23, 30);
    final winter = DateTime.utc(2024, 1, 1, 23, 30, 0, 0, 1500);
    const plain = ['a', "it's 2024-07-02T01:30:00.000+02:00", null];

    /// What 1.29.2 stored for [summer] and [winter] as local dates in Berlin.
    Future<void> writtenBefore() => db.statement(
      'INSERT INTO pg_shifts (starts, ends, notes, tags, note, short) '
      "VALUES ('{2024-07-02 01:30,2024-01-02 00:30:00.0015,NULL}', NULL, "
      "'{2024-07-02T01:30:00.000+02:00,2024-01-02T00:30:00.001500+01:00,"
      "NULL}', '{2024-07-02T01:30:00.000+02:00}', ?, ?), "
      "('{}', '{2024-07-02 01:30}', "
      "?::text[], NULL, 'it''s', ''), "
      "(NULL, '{}', '{0044-03-15T12:00:00.000+00:53 BC,"
      "010000-01-01T00:00:00.000+01:00}', NULL, NULL, NULL)",
      ["'2024-07-01T23:30:00.000Z'", "'2024-01-01T23:30:00.001500Z'", plain],
    );

    Future<List<Map<String, Object?>>> rows() => db.select(
      'SELECT starts::text, ends::text, notes::text, tags::text, note, short '
      'FROM pg_shifts ORDER BY id',
    );

    /// What the driver writes now for the same.
    Future<List<Map<String, Object?>>> writtenNow() async {
      await db.statement('TRUNCATE pg_shifts');
      for (final row in <Map<String, Object?>>[
        {
          'starts': [summer, winter, null],
          'notes': [summer, winter, null],
          'tags': [summer],
          'note': summer,
          'short': winter,
        },
        {
          'starts': <DateTime>[],
          'ends': [summer],
          'notes': plain,
          'note': "it's",
          'short': '',
        },
        {
          'ends': <DateTime>[],
          // Left as they are, as the guide says.
          'notes': [
            '0044-03-15T12:00:00.000+00:53 BC',
            '010000-01-01T00:00:00.000+01:00',
          ],
        },
      ]) {
        await db.table('pg_shifts').insert(row);
      }
      return rows();
    }

    test('the script makes old rows what is written now, once', () async {
      await writtenBefore();
      final script = _script('upgrading.md').replaceAll('shifts', 'pg_shifts');
      // Each statement a second time, for the other column of its kind.
      final updates = script.substring(
        script.indexOf('UPDATE'),
        script.indexOf('COMMIT'),
      );
      final others = updates
          .replaceAll(RegExp(r'\bstarts\b'), 'ends')
          .replaceAll(RegExp(r'\bnotes\b'), 'tags')
          .replaceAll(RegExp(r'\bnote\b'), 'short');
      final whole = script.replaceFirst(updates, '$updates$others');
      await db.unprepared(whole);
      final corrected = await rows();
      for (final again in [whole, script]) {
        await expectLater(
          db.unprepared(again),
          throwsA(
            isA<QueryException>().having(
              (e) => '$e',
              'message',
              contains('dates_corrected_132'),
            ),
          ),
        );
        expect(await rows(), corrected);
      }
      expect(corrected, await writtenNow());
    });

    test('an infinity, a null and dates of three zones in one list', () async {
      final list = <Object?>[
        summer.toLocal(),
        null,
        'infinity',
        winter,
        Clock.nowIn('Asia/Tokyo'),
        '-infinity',
      ];
      for (final type in ['timestamp', 'timestamptz', 'date', 'text']) {
        final alone = [
          for (final value in list)
            (await db.select('SELECT ?::$type::text AS v', [
              value,
            ])).single['v'],
        ];
        final row = (await db.select(
          'SELECT ?::$type[]::text[] AS list, ?::$type[] AS read',
          [list, list],
        )).single;
        expect(row['list'], alone, reason: type);
        // What is read goes back as it is.
        final back = await db.select('SELECT ?::$type[]::text[] AS list', [
          row['read'],
        ]);
        expect(back.single['list'], alone, reason: type);
      }
    });

    test('a single date where PostgreSQL finds the type by itself', () async {
      final local = summer.toLocal();
      final later = summer.add(const Duration(days: 7));
      for (final (sql, bindings, expected) in <(String, List<Object?>, Object)>[
        (
          'tsrange(?, ?)::text',
          [local, later],
          '["2024-07-01 23:30:00","2024-07-08 23:30:00")',
        ),
        (
          'tstzrange(?, ?)::text',
          [local, later],
          '["2024-07-01 23:30:00+00","2024-07-08 23:30:00+00")',
        ),
        ('daterange(?, ?)::text', [local, later], '[2024-07-01,2024-07-08)'),
        ("date '2024-07-01' = ?", [local], true),
        ("date '2024-07-01' - ?", [local], 0),
        ("timestamp '2024-07-01 23:30' = ?", [local], true),
        ("timestamptz '2024-07-01 23:30Z' = ?", [local], true),
        ("timestamp '2024-07-05' BETWEEN ? AND ?", [local, later], true),
        ("COALESCE(?, date '2024-01-01')::text", [local], '2024-07-01'),
      ]) {
        final row = (await db.select('SELECT $sql AS v', bindings)).single;
        expect(row['v'], expected, reason: sql);
      }
    });

    test(
      'one statement run with a date, null, a text and an infinity',
      () async {
        for (final (value, expected) in [
          (summer, '2024-07-01 23:30:00'),
          (null, null),
          ('2024-07-02 01:30', '2024-07-02 01:30:00'),
          ('infinity', 'infinity'),
          (summer.toLocal(), '2024-07-01 23:30:00'),
        ]) {
          final row = (await db.select('SELECT (?::timestamp)::text AS v', [
            value,
          ])).single;
          expect(row['v'], expected);
        }
      },
    );

    test('numbers, oids and dates of one row, each by its own rule', () async {
      final row = (await db.select(
        "SELECT '{1.50,NULL}'::numeric[] AS n, 'pg_class'::regclass AS c, "
        "26::oid AS o, '{2024-07-01,NULL}'::date[] AS d, "
        "'{2024-07-01,infinity}'::date[] AS i, "
        "'{infinity}'::timestamptz[] AS z",
      )).single;
      expect(row, {
        'n': ['1.50', null],
        'c': 1259,
        'o': 26,
        'd': [DateTime.utc(2024, 7), null],
        'i': [DateTime.utc(2024, 7), 'infinity'],
        'z': ['infinity'],
      });
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
