@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'support/test_databases.dart';

/// A list of dates bound to an array stores what each date would store
/// alone: UTC, whatever the zone of the process.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('PostgreSQL', () {
    late DatabaseManager db;
    late Directory dir;
    late String kernel;

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('local_dates_');
      kernel = p.join(dir.path, 'local_dates.dill');
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=${Isolate.packageConfigSync!.toFilePath()}',
        '-o',
        kernel,
        p.join('test', 'database', 'fixtures', 'local_dates.dart'),
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });
    tearDownAll(() => deleteTempDirectory(dir));

    setUp(() async {
      db = postgresFromUrl(url!);
      await db.statement('DROP TABLE IF EXISTS pg_local_dates');
      await db.statement(
        'CREATE TABLE pg_local_dates (id serial, "timestamp" timestamp[], '
        '"timestamptz" timestamptz[], "date" date[])',
      );
    });
    tearDown(() async {
      await db.statement('DROP TABLE IF EXISTS pg_local_dates');
      await db.closeAll();
    });

    for (final (zone, offset, times, days) in const [
      (
        'Asia/Makassar',
        480,
        ['2024-07-01 17:30:00', '2024-01-01 16:30:00', '2026-10-24 18:30:00'],
        ['2024-07-01', '2024-01-01', '2026-10-24'],
      ),
      (
        'Europe/Berlin',
        120,
        ['2024-07-01 23:30:00', '2024-01-01 23:30:00', '2026-10-25 00:30:00'],
        ['2024-07-01', '2024-01-01', '2026-10-25'],
      ),
      (
        'UTC',
        0,
        ['2024-07-02 01:30:00', '2024-01-02 00:30:00', '2026-10-25 02:30:00'],
        ['2024-07-02', '2024-01-02', '2026-10-25'],
      ),
    ]) {
      test('local dates in a list, in $zone', () async {
        // The zone of a process is read when it starts.
        final process = await Process.run(
          Platform.resolvedExecutable,
          [kernel, url!],
          environment: {'TZ': zone},
        );
        expect(process.exitCode, 0, reason: '${process.stderr}');
        final stored = jsonDecode('${process.stdout}') as Map<String, Object?>;
        if (stored.remove('offset') != offset) {
          markTestSkipped('this platform does not read TZ=$zone');
          return;
        }
        for (final (type, expected) in [
          ('timestamp', times),
          ('timestamptz', [for (final time in times) '$time+00']),
          ('date', days),
        ]) {
          expect(stored[type], {
            'alone': expected,
            'list': expected,
            'list of UTC': expected,
            'mixed': expected,
            'with null': [...expected, null],
            'with infinity': [...expected, 'infinity'],
            'found': 3,
          }, reason: type);
        }
      }, testOn: '!windows');
    }

    test('dates of a named zone in a list, beside others', () async {
      final tokyo = Clock.nowIn('Asia/Tokyo');
      final now = DateTime.fromMicrosecondsSinceEpoch(
        tokyo.microsecondsSinceEpoch,
        isUtc: true,
      );
      for (final list in [
        [tokyo],
        [tokyo, null],
        [tokyo, now, now.toLocal()],
      ]) {
        for (final type in ['timestamp', 'timestamptz', 'date']) {
          final row = (await db.select(
            'SELECT ?::$type[] AS list, ?::$type AS alone',
            [list, tokyo],
          )).single;
          expect(row['list'], [
            for (final date in list) date == null ? null : row['alone'],
          ]);
        }
      }
    });

    test('the statement of the upgrade note turns the wall clock that was '
        'stored into UTC', () async {
      await db.statement(
        'INSERT INTO pg_local_dates ("timestamp") VALUES '
        "('{2024-07-02 01:30,NULL,2024-01-02 00:30,infinity}'), ('{}'), "
        "(NULL), ('{{2024-07-02 01:30},{2024-01-02 00:30}}')",
      );
      await db.statement('''
        UPDATE pg_local_dates SET "timestamp" = ARRAY(
          SELECT d AT TIME ZONE 'Europe/Berlin' AT TIME ZONE 'UTC'
          FROM unnest("timestamp") WITH ORDINALITY AS u(d, n) ORDER BY n)
        WHERE array_ndims("timestamp") = 1''');
      final rows = await db.select(
        'SELECT "timestamp"::text AS v FROM pg_local_dates ORDER BY id',
      );
      expect(rows.map((row) => row['v']), [
        '{"2024-07-01 23:30:00",NULL,"2024-01-01 23:30:00",infinity}',
        '{}',
        null,
        '{{"2024-07-02 01:30:00"},{"2024-01-02 00:30:00"}}',
      ]);
    });

    test('a date before the year 1 has the text of the server, which finds '
        'it again', () async {
      for (final date in [
        '0044-03-15 BC',
        '0001-01-01 BC',
        '4714-11-24 BC',
        '0001-01-01',
      ]) {
        for (final type in ['date', 'timestamp', 'timestamptz']) {
          final row = (await db.select(
            "SELECT '$date'::$type AS d, '$date'::$type::text AS text",
          )).single;
          final text = (row['d']! as DatabaseDateTime).text;
          expect(text, row['text']);
          expect(
            (await db.select("SELECT ?::$type = '$date'::$type AS same", [
              text,
            ])).single['same'],
            isTrue,
          );
        }
      }
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
