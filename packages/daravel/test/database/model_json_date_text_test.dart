import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'model_json_date_text_table.dart';

/// A model whose `getAttr` moves every date eight hours on.
final class Shifted extends Model {
  static final ModelDefinition<Shifted> definition = ModelDefinition<Shifted>(
    table: 'shifted',
    factory: Shifted.new,
    timestamps: false,
    casts: {'dt': Cast.dateTime, 'day': Cast.date},
  );
  @override
  ModelDefinition<Shifted> get modelDefinition => definition;

  @override
  R getAttr<R>(String key) => switch (super.getAttr<Object?>(key)) {
    final DateTime date => date.add(const Duration(hours: 8)) as R,
    final value => value as R,
  };
}

/// [dateTextReadings] in a process with [zone] as `TZ`.
Future<List<Object?>> _readingsUnder(String zone) async {
  final result = await Process.run(
    Platform.resolvedExecutable,
    [
      'run',
      '--packages=${Isolate.packageConfigSync!.toFilePath()}',
      p.join(
        Directory.current.path,
        'test',
        'database',
        'model_json_date_text_table.dart',
      ),
      '--generated',
    ],
    environment: {'TZ': zone},
  );
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return [
    for (final line in const LineSplitter().convert(result.stdout as String))
      jsonDecode(line),
  ];
}

void main() {
  test('toJson of a driver date string is what its DateTime gave, for '
      'every cast', () {
    var compared = 0;
    for (final [raw, key, json, slow] in dateTextReadings(generated: true)) {
      expect(json, slow, reason: '$key of ${jsonEncode(raw)}');
      compared++;
    }
    expect(compared, greaterThan(200000));
  });

  test('the forms drivers give', () {
    Object? json(Object? raw, String key) => dateRow(raw, key).toJson()[key];
    expect(
      json('2024-01-03 17:15:24', 'datetime'),
      '2024-01-03T17:15:24.000000Z',
    );
    expect(
      json('2024-01-03 17:15:24.5', 'datetime'),
      '2024-01-03T17:15:24.500000Z',
    );
    expect(
      json('2024-01-03 17:15:24.123456', 'datetime'),
      '2024-01-03T17:15:24.123456Z',
    );
    expect(json('2024-01-03', 'datetime'), '2024-01-03T00:00:00.000000Z');
    expect(json('2024-01-03 17:15:24', 'date'), '2024-01-03T00:00:00.000000Z');
    expect(json('2024-01-03 17:15:24', 'format_date'), '2024-01-03');
    expect(json('2024-01-03 17:15:24', 'zoned'), isNot(contains('17:15')));
    expect(json('2024-01-03 17:15:24', 'accessed'), '2024-01-03 17:15:24');
    expect(json('2024-01-03 17:15:24', 'uncast'), '2024-01-03 17:15:24');
    expect(json(null, 'datetime'), isNull);
  });

  test('successive dates overwrite the time and every fractional digit', () {
    Object? json(String raw, [String key = 'datetime']) =>
        dateRow(raw, key).toJson()[key];

    final first = json('2024-02-29 23:58:57.987654');
    expect(json('2025-12-31 12:34:56.12345x'), isNull);
    expect(json('2000-01-01'), '2000-01-01T00:00:00.000000Z');
    for (var digits = 6; digits >= 0; digits--) {
      final fraction = '123456'.substring(0, digits);
      final suffix = digits == 0 ? '' : '.$fraction';
      expect(
        json('2026-03-04T05:06:07$suffix'),
        "2026-03-04T05:06:07.${fraction.padRight(6, '0')}Z",
      );
    }
    expect(
      json('2026-01-02 23:59:59.999999', 'date'),
      '2026-01-02T00:00:00.000000Z',
    );
    expect(first, '2024-02-29T23:58:57.987654Z');
  });

  test('a date the driver gave as text is written from the text, not '
      'through an overridden getAttr; a DateTime goes through it', () {
    Map<String, Object?> json(Object? dt, Object? day) =>
        (Shifted()..hydrateFrom({'id': 1, 'dt': dt, 'day': day})).toJson();
    // MySQL, MariaDB, SQLite: the text, as Laravel's attributesToArray,
    // which does not call getAttribute either.
    expect(json('2024-01-03 17:15:24', '2024-01-03'), {
      'id': 1,
      'dt': '2024-01-03T17:15:24.000000Z',
      'day': '2024-01-03T00:00:00.000000Z',
    });
    // A DateTime (PostgreSQL's DatabaseDateTime among them), and text the
    // fast path leaves alone, go through getAttr.
    expect(
      json(
        DateTime.utc(2024, 1, 3, 17, 15, 24),
        DatabaseDateTime(DateTime.utc(2024, 1, 3), '2024-01-03'),
      ),
      {
        'id': 1,
        'dt': '2024-01-04T01:15:24.000000Z',
        'day': '2024-01-03T08:00:00.000000Z',
      },
    );
    expect(
      json('2024-01-03T17:15:24Z', null)['dt'],
      '2024-01-04T01:15:24.000000Z',
    );
  });

  test('a cast or an accessor changed after the definition was built', () {
    final casts = <String, Cast>{'dt': Cast.dateTime};
    final definition = ModelDefinition<Shifted>(
      table: 'changing',
      factory: Shifted.new,
      timestamps: false,
      casts: casts,
    );
    Object? dt() => (_Of(
      definition,
    )..hydrateFrom({'dt': '2024-01-03 17:15:24'})).toJson()['dt'];
    expect(dt(), '2024-01-03T17:15:24.000000Z');
    casts['dt'] = Cast.date;
    expect(dt(), '2024-01-03T00:00:00.000000Z');
    casts['dt'] = Cast.dateTimeFormat('Y-m-d');
    expect(dt(), '2024-01-03');
    casts
      ..remove('dt')
      ..['other'] = Cast.string;
    expect(dt(), '2024-01-03 17:15:24');
    casts['dt'] = Cast.dateTime;
    expect(dt(), '2024-01-03T17:15:24.000000Z');
    definition.accessors['other'] = (m) => 'other';
    expect(dt(), '2024-01-03T17:15:24.000000Z');
    // As many accessors as before, one of them now on the date.
    definition.accessors
      ..remove('other')
      ..['dt'] = (m) => 'accessed';
    expect(dt(), 'accessed');
  });

  for (final zone in ['UTC', 'Asia/Makassar']) {
    test('the same under TZ=$zone', () async {
      final readings = await _readingsUnder(zone);
      expect(readings, isNotEmpty);
      for (final reading in readings) {
        final [raw, key, json, slow] = reading! as List<Object?>;
        expect(json, slow, reason: '$key of ${jsonEncode(raw)} under $zone');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}

final class _Of extends Model {
  _Of(this._definition);
  final ModelDefinition<Shifted> _definition;
  @override
  ModelDefinition<Model> get modelDefinition => _definition;
}
