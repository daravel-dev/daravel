/// What `Model.toJson` writes for a date column read as text from a driver
/// (MySQL, MariaDB, SQLite), with every date cast, next to what the cast's
/// `DateTime` gives through the slow path: `jsonDate`, or the cast's own
/// format. `model_json_date_text_test.dart` compares the two, in its own
/// process and, run as a script, in one with another `TZ`.
library;

import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'parse_date_time_table.dart';

final class DateRow extends Model {
  DateRow(this._definition);
  final ModelDefinition<DateRow> _definition;
  @override
  ModelDefinition<DateRow> get modelDefinition => _definition;
}

/// The column of each cast, and one with an accessor and one without a
/// cast, whose text is written as it is.
final Map<String, Cast?> dateCasts = {
  'datetime': Cast.dateTime,
  'date': Cast.date,
  'format_date': Cast.dateTimeFormat('Y-m-d'),
  'format_datetime': Cast.dateTimeFormat('Y-m-d H:i:s'),
  'format_iso': Cast.dateTimeFormat(r'Y-m-d\TH:i:s.u\Z'),
  'zoned': Cast.dateTimeIn('Asia/Makassar'),
  'zoned_format': Cast.dateTimeIn('Asia/Makassar', format: 'Y-m-d H:i:s'),
  'zoned_date': Cast.dateIn('Asia/Makassar'),
  'accessed': Cast.dateTime,
  'uncast': null,
};

final ModelDefinition<DateRow> dateRows = ModelDefinition<DateRow>(
  table: 'date_rows',
  factory: () => DateRow(dateRows),
  timestamps: false,
  casts: {for (final MapEntry(:key, :value) in dateCasts.entries) key: ?value},
  accessors: {'accessed': (m) => m.attributes['accessed']},
);

/// A model whose column [key] holds [raw], as a driver gives it.
DateRow dateRow(Object? raw, String key) =>
    DateRow(dateRows)..hydrateFrom({'id': 1, key: raw});

/// What [read] gives, or the type of what it throws (a format cast throws
/// for a year past the range of `DateTime`, before and after).
Object? _outcome(Object? Function() read) {
  try {
    return read();
  } on Object catch (error) {
    return 'throws ${error.runtimeType}';
  }
}

/// What `toJson` wrote for [key] before the text was read without a
/// `DateTime`: the attribute through its cast, then `jsonDate` or the
/// cast's format (`Model._serializeAttribute`).
Object? slowJson(DateRow row, String key) {
  final value = row.getAttr<Object?>(key);
  if (value is! DateTime) {
    return value;
  }
  if (!dateRows.accessors.containsKey(key)) {
    switch (dateRows.casts[key]) {
      case final DateTimeFormatCast cast:
        return cast.serialize(value);
      case final ZonedDateTimeCast cast:
        return cast.serialize(value) ?? jsonDate(value);
      case final ZonedDateCast cast:
        return cast.serialize(value) ?? jsonDate(value);
      default:
    }
  }
  return jsonDate(value);
}

/// The driver values compared: every date string of the parser's table,
/// null, and PostgreSQL's [DatabaseDateTime].
List<Object?> driverValues({bool generated = false}) => [
  ...dateInputs,
  ...newYorkGapInputs,
  ...compactOffsetLookalikes,
  ...yearsPastRange,
  saoPauloGapDate,
  if (generated) ...generatedDateInputs(),
  null,
  '',
  '0000-00-00',
  '0000-00-00 00:00:00',
  '2024-01-03 17:15:24.',
  '2024-01-03 17:15:24.12x',
  '2024-01-03 17:15:24.123456 ',
  '2024-01-03x17:15:24',
  '2024-01-03 17:15:24+00',
  '١٢٣٤-01-03',
  DatabaseDateTime(DateTime.utc(2024, 1, 3, 17, 15, 24), '2024-01-03 17:15:24'),
  DatabaseDateTime(
    DateTime.utc(2024, 1, 3, 17, 15, 24, 500),
    '2024-01-03 17:15:24.5+00',
  ),
  DatabaseDateTime(DateTime.utc(2024, 1, 3), '2024-01-03'),
];

/// `[value, column, toJson, slow path]` for every value and column.
Iterable<List<Object?>> dateTextReadings({bool generated = false}) sync* {
  for (final raw in driverValues(generated: generated)) {
    for (final key in dateCasts.keys) {
      yield [
        raw is DatabaseDateTime ? 'pg:${raw.text}' : raw,
        key,
        _outcome(() => dateRow(raw, key).toJson()[key]),
        _outcome(() => slowJson(dateRow(raw, key), key)),
      ];
    }
  }
}

/// Prints [dateTextReadings] as JSON lines.
void main(List<String> arguments) {
  for (final reading in dateTextReadings(
    generated: arguments.contains('--generated'),
  )) {
    print(jsonEncode(reading));
  }
}
