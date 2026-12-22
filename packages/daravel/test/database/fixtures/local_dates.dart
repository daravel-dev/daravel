import 'dart:convert';
import 'dart:io';

import '../support/test_databases.dart';

/// What PostgreSQL stores for dates bound one by one and in lists, in the
/// zone of this process (`TZ`), as JSON: `{type: {what: text}}`, with the
/// `offset` in minutes on a summer day.
Future<void> main(List<String> args) async {
  final db = postgresFromUrl(args.single);
  // Half past one in summer, half past midnight in winter, and the hour that
  // a zone with summer time has twice.
  final dates = [
    DateTime(2024, 7, 2, 1, 30),
    DateTime(2024, 1, 2, 0, 30),
    DateTime(2026, 10, 25, 2, 30),
  ];
  Future<List<Object?>> stored(String type, List<Object?> list) async {
    await db.statement('DELETE FROM pg_local_dates');
    await db.table('pg_local_dates').insert({type: list});
    final row = (await db.select(
      'SELECT (SELECT array_agg(d::text ORDER BY n) FROM '
      'unnest($type) WITH ORDINALITY u(d, n)) AS texts FROM pg_local_dates',
    )).single;
    return row['texts']! as List<Object?>;
  }

  final result = <String, Object?>{
    'offset': dates.first.timeZoneOffset.inMinutes,
  };
  for (final type in ['timestamp', 'timestamptz', 'date']) {
    result[type] = {
      'alone': [
        for (final date in dates)
          (await db.select('SELECT (?::$type)::text AS v', [date])).single['v'],
      ],
      'list': await stored(type, dates),
      'list of UTC': await stored(type, [for (final d in dates) d.toUtc()]),
      'mixed': await stored(type, [dates[0], dates[1].toUtc(), dates[2]]),
      'with null': await stored(type, [...dates, null]),
      'with infinity': await stored(type, [...dates, 'infinity']),
      // How many of them `= ANY(?)` finds once each was stored alone.
      'found': (await db.select(
        'SELECT count(*) AS n FROM (VALUES (?::$type), (?::$type), '
        '(?::$type)) v(d) WHERE d = ANY(?)',
        [...dates, dates],
      )).single['n'],
    };
  }
  stdout.write(jsonEncode(result));
  await db.closeAll();
}
