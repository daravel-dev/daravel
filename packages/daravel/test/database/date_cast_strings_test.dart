import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Event extends Model {
  static final ModelDefinition<Event> definition = ModelDefinition<Event>(
    table: 'events',
    factory: Event.new,
    guarded: [],
    casts: {
      'starts_at': Cast.dateTime,
      'day': Cast.date,
      'shown_at': Cast.dateTimeFormat('d/m/Y H:i'),
    },
  );

  @override
  ModelDefinition<Event> get modelDefinition => Event.definition;
}

/// What a date cast writes for a string: the column's own format for a date
/// the framework reads, the string as it is for anything else.
void main() {
  group('Cast.dateTime writes a date string in the column\'s format', () {
    const written = <String, String>{
      // What Model.toJson gives: the case of a client sending back what it
      // fetched.
      '2024-01-03T17:15:24.000000Z': '2024-01-03 17:15:24',
      '2024-01-03T17:15:24Z': '2024-01-03 17:15:24',
      '2024-01-03T17:15:24.123Z': '2024-01-03 17:15:24',
      '2024-01-03T17:15:24': '2024-01-03 17:15:24',
      '2024-01-03 17:15:24': '2024-01-03 17:15:24',
      '2024-01-03 17:15:24.5': '2024-01-03 17:15:24',
      '2024-01-03 17:15': '2024-01-03 17:15:00',
      '2024-01-03': '2024-01-03 00:00:00',
      ' 2024-01-03T17:15:24Z ': '2024-01-03 17:15:24',
      // An offset is an instant: written as UTC, as a DateTime is.
      '2024-01-03T17:15:24+07:00': '2024-01-03 10:15:24',
      '2024-01-03T17:15:24+0700': '2024-01-03 10:15:24',
      '2024-01-03T23:30:00-05:00': '2024-01-04 04:30:00',
      '2024-02-29T12:00:00Z': '2024-02-29 12:00:00',
      // The widest real offsets, and the first and last years.
      '2024-01-03T17:15:24+14:00': '2024-01-03 03:15:24',
      '2024-01-03T00:30:00-12:00': '2024-01-03 12:30:00',
      '2024-01-03T17:15:24.123456789Z': '2024-01-03 17:15:24',
      '0001-01-01 00:00:00': '0001-01-01 00:00:00',
      '9999-12-31T23:59:59Z': '9999-12-31 23:59:59',
    };
    for (final MapEntry(key: given, value: stored) in written.entries) {
      test('"$given"', () {
        expect(Cast.dateTime.set(given), stored);
      });
    }

    test('what it wrote stays as it is when written again', () {
      for (final stored in written.values) {
        expect(Cast.dateTime.set(stored), stored);
      }
    });
  });

  group('Cast.dateTime leaves a string it does not read as it is', () {
    for (final given in [
      '',
      '   ',
      'tomorrow',
      'NOW()',
      '1704302124',
      '20240103',
      '2024-1-3',
      '2023-02-29',
      '2024-02-30 10:00:00',
      '2024-13-01 00:00:00',
      '2024-01-03 24:00:00',
      '2024-01-03 17:60:00',
      '2024-01-03 17:15:60',
      '0000-00-00 00:00:00',
      '2024-01-03T17:15:24 UTC',
      '2024-01-03T17:15:24+7',
      '2024-01-03Z',
      '12024-01-03',
      '2024-01-03 17:15:24; DROP TABLE events',
      // An offset that is none, or not written in full.
      '2024-01-03T17:15:24+07',
      '2024-01-03T17:15:24+99:99',
      '2024-01-03T23:59:59+00:60',
      '2024-01-03T17:15:24+14:01',
      '2024-01-03T17:15:24-15:00',
      // A fraction too long, or not after a dot; a space before the zone.
      '2024-01-03T17:15:24.1234567890Z',
      '2024-01-03T17:15:24,5Z',
      '2024-01-03T17:15:24 Z',
      '2024-01-03T17:15:24Z trailing',
      // The separator is `T` or a space, the zone `Z`: not their small letters.
      '2024-01-03t17:15:24Z',
      '2024-01-03T17:15:24z',
      // Outside the years 1 to 9999, before or after the offset.
      '0000-01-01 00:00:00',
      '0000-12-31T23:00:00-02:00',
      '0001-01-01T00:00:00+07:00',
      '9999-12-31T23:59:59-00:01',
    ]) {
      test('"$given"', () {
        expect(Cast.dateTime.set(given), given);
      });
    }
  });

  group('Cast.date', () {
    test('writes the date of a date string, in UTC for an offset', () {
      expect(Cast.date.set('2024-01-03T17:15:24.000000Z'), '2024-01-03');
      expect(Cast.date.set('2024-01-03 17:15:24'), '2024-01-03');
      expect(Cast.date.set('2024-01-03'), '2024-01-03');
      expect(Cast.date.set('2024-01-03T23:30:00-05:00'), '2024-01-04');
      expect(Cast.date.set('2024-01-03T01:00:00+07:00'), '2024-01-02');
    });

    test('leaves a string it does not read as it is', () {
      for (final given in ['', 'tomorrow', '2024-02-30', '20240103']) {
        expect(Cast.date.set(given), given);
      }
    });
  });

  group('a string without a zone', () {
    test('keeps its wall time on every hour of every day, whatever the '
        'time zone of the machine', () {
      // The days daylight saving time starts and ends in Europe and the
      // United States: no hour is skipped or moved.
      for (final day in [
        '2024-03-10',
        '2024-03-31',
        '2024-10-27',
        '2024-11-03',
      ]) {
        for (var hour = 0; hour < 24; hour++) {
          final time = '${hour.toString().padLeft(2, '0')}:30:00';
          expect(Cast.dateTime.set('${day}T$time'), '$day $time');
        }
      }
    });
  });

  group('other values are written as before', () {
    test('a DateTime, null and a number', () {
      final at = DateTime.utc(2024, 1, 3, 17, 15, 24);
      expect(Cast.dateTime.set(at), '2024-01-03 17:15:24');
      expect(Cast.date.set(at), '2024-01-03');
      expect(Cast.dateTime.set(null), isNull);
      expect(Cast.date.set(null), isNull);
      expect(Cast.dateTime.set(1704302124), 1704302124);
      expect(Cast.date.set(1704302124), 1704302124);
    });
  });

  group('on a model', () {
    test('the JSON of a model, set back on it, is stored in the column\'s '
        'format', () {
      final event = Event()
        ..setAttr('starts_at', DateTime.utc(2024, 1, 3, 17, 15, 24))
        ..setAttr('day', DateTime.utc(2024, 1, 3))
        ..setAttr('shown_at', DateTime.utc(2024, 1, 3, 17, 15));
      final json = event.toJson();
      expect(json['starts_at'], '2024-01-03T17:15:24.000000Z');

      final copy = Event()
        ..setAttr('starts_at', json['starts_at'])
        ..setAttr('day', json['starts_at']);
      expect(copy.attributes['starts_at'], '2024-01-03 17:15:24');
      expect(copy.attributes['day'], '2024-01-03');
      expect(
        copy.getAttr<DateTime>('starts_at'),
        DateTime.utc(2024, 1, 3, 17, 15, 24),
      );
    });

    test('Cast.dateTimeFormat stores as Cast.dateTime does', () {
      final event = Event()..setAttr('shown_at', '2024-01-03T17:15:24Z');
      expect(event.attributes['shown_at'], '2024-01-03 17:15:24');
    });

    test('fill writes through the cast as well', () {
      final event = Event()..fill({'starts_at': '2024-01-03T17:15:24+07:00'});
      expect(event.attributes['starts_at'], '2024-01-03 10:15:24');
    });
  });
}
