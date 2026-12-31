import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/orm/casts.dart' show setWithDateFormat;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// A table shared with a Laravel application whose `app.timezone` is
/// `Asia/Makassar`: `starts_at` (DATETIME) and `day` (DATE) hold its wall
/// clock, `created_at` (TIMESTAMP) an instant.
final class Booking extends Model {
  static final ModelDefinition<Booking> definition = ModelDefinition<Booking>(
    table: 'bookings',
    factory: Booking.new,
    guarded: [],
    casts: {
      'starts_at': Cast.dateTimeIn('Asia/Makassar'),
      'day': Cast.dateIn('Asia/Makassar'),
      'shown_at': Cast.dateTimeIn('Asia/Makassar', format: 'Y-m-d H:i:s'),
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTime,
    },
  );

  @override
  ModelDefinition<Booking> get modelDefinition => Booking.definition;
}

/// A table whose timestamps are zone-less columns too, as Laravel's
/// `timestamps()` makes them on PostgreSQL (`timestamp(0) without time
/// zone`) and as SQLite stores them.
final class Visit extends Model {
  static final ModelDefinition<Visit> definition = ModelDefinition<Visit>(
    table: 'visits',
    factory: Visit.new,
    guarded: [],
    softDeletes: true,
    casts: {
      'hits': Cast.integer,
      'created_at': Cast.dateTimeIn('Asia/Makassar'),
      'updated_at': Cast.dateTimeIn('Asia/Makassar'),
      'deleted_at': Cast.dateTimeIn('Asia/Makassar'),
    },
  );

  @override
  ModelDefinition<Visit> get modelDefinition => Visit.definition;
}

/// What PHP 8.3 and 8.5 (`new DateTime($wall, new DateTimeZone($zone))`,
/// which Carbon uses) answer for the middle of each gap and overlap of
/// 2026: the zone, the wall-clock time, and the UTC instant PHP reads.
const List<(String, String, String)> _php = [
  ('America/New_York', '2026-03-08 02:30:00', '2026-03-08 07:30:00'), // gap
  ('America/New_York', '2026-11-01 01:30:00', '2026-11-01 05:30:00'), // overlap
  ('America/Santiago', '2026-04-04 23:30:00', '2026-04-05 02:30:00'), // overlap
  ('America/Santiago', '2026-09-06 00:30:00', '2026-09-06 04:30:00'), // gap
  ('America/St_Johns', '2026-03-08 02:30:00', '2026-03-08 06:00:00'), // gap
  ('America/St_Johns', '2026-11-01 01:30:00', '2026-11-01 04:00:00'), // overlap
  ('Europe/Berlin', '2026-03-29 02:30:00', '2026-03-29 01:30:00'), // gap
  ('Europe/Berlin', '2026-10-25 02:30:00', '2026-10-25 01:30:00'), // overlap
  ('Europe/London', '2026-03-29 01:30:00', '2026-03-29 01:30:00'), // gap
  ('Europe/London', '2026-10-25 01:30:00', '2026-10-25 01:30:00'), // overlap
  ('Europe/Dublin', '2026-03-29 01:30:00', '2026-03-29 01:30:00'), // gap
  ('Europe/Dublin', '2026-10-25 01:30:00', '2026-10-25 01:30:00'), // overlap
  ('Australia/Sydney', '2026-04-05 02:30:00', '2026-04-04 16:30:00'), // overlap
  ('Australia/Sydney', '2026-10-04 02:30:00', '2026-10-03 16:30:00'), // gap
  (
    'Australia/Lord_Howe',
    '2026-04-05 01:45:00',
    '2026-04-04 15:15:00',
  ), // overlap
  ('Australia/Lord_Howe', '2026-10-04 02:15:00', '2026-10-03 15:45:00'), // gap
  ('Pacific/Chatham', '2026-04-05 03:15:00', '2026-04-04 14:30:00'), // overlap
  ('Pacific/Chatham', '2026-09-27 03:15:00', '2026-09-26 14:30:00'), // gap
];

DateTime _utc(String text) => DateTime.parse('${text.replaceFirst(' ', 'T')}Z');

void main() {
  final makassar = Cast.dateTimeIn('Asia/Makassar');
  final makassarDate = Cast.dateIn('Asia/Makassar');
  final newYork = Cast.dateTimeIn('America/New_York');

  group('Cast.dateTimeIn writes the wall clock of its zone', () {
    test('a DateTime, UTC or local, as Y-m-d H:i:s in the zone', () {
      final instant = DateTime.utc(2026, 1, 15, 1, 0, 0);
      expect(makassar.set(instant), '2026-01-15 09:00:00');
      expect(makassar.set(instant.toLocal()), '2026-01-15 09:00:00');
      expect(makassar.set(Clock.nowIn('Europe/Berlin')), isA<String>());
      expect(makassar.set(null), isNull);
    });

    test('daylight saving time moves the offset with the season', () {
      expect(newYork.set(DateTime.utc(2026, 1, 1, 12)), '2026-01-01 07:00:00');
      expect(newYork.set(DateTime.utc(2026, 7, 1, 12)), '2026-07-01 08:00:00');
    });

    test('a string with an offset is that instant, in the zone', () {
      expect(makassar.set('2026-01-15T01:00:00Z'), '2026-01-15 09:00:00');
      expect(
        makassar.set('2026-01-15T01:00:00.000000Z'),
        '2026-01-15 09:00:00',
      );
      expect(makassar.set('2026-01-15T08:00:00+07:00'), '2026-01-15 09:00:00');
    });

    test('a string without one is already the wall clock of the zone', () {
      expect(makassar.set('2026-01-15 09:00:00'), '2026-01-15 09:00:00');
      expect(makassar.set('2026-01-15T09:00'), '2026-01-15 09:00:00');
      expect(makassar.set('2026-01-15'), '2026-01-15 00:00:00');
    });

    test('a string it does not read is left to the database', () {
      for (final given in ['tomorrow', '2026-02-30 10:00:00', '', 'NOW()']) {
        expect(makassar.set(given), given);
      }
    });

    test('an unknown zone fails when the cast is made', () {
      expect(() => Cast.dateTimeIn('Asia/Makasar'), throwsArgumentError);
      expect(() => Cast.dateIn('Mars/Base'), throwsArgumentError);
    });
  });

  group('Cast.dateTimeIn reads text without a zone in its zone', () {
    test('the wall clock is the instant it names there, in UTC', () {
      final read = makassar.get('2026-01-15 09:00:00')! as DateTime;
      expect(read, DateTime.utc(2026, 1, 15, 1));
      expect(read.isUtc, isTrue);
      expect(
        makassar.get('2026-01-15 09:00:00.250000'),
        DateTime.utc(2026, 1, 15, 1, 0, 0, 250),
      );
    });

    test('text with a zone is the instant it names', () {
      expect(
        makassar.get('2026-01-15T01:00:00.000000Z'),
        DateTime.utc(2026, 1, 15, 1),
      );
      expect(
        makassar.get('2026-01-15T09:00:00+08:00'),
        DateTime.utc(2026, 1, 15, 1),
      );
    });

    test('a date a driver returns is read by its text', () {
      // PostgreSQL's `timestamp` (no zone) and `timestamptz`.
      final wall = DatabaseDateTime(
        DateTime.utc(2026, 1, 15, 9),
        '2026-01-15 09:00:00',
      );
      expect(makassar.get(wall), DateTime.utc(2026, 1, 15, 1));
      final instant = DatabaseDateTime(
        DateTime.utc(2026, 1, 15, 1),
        '2026-01-15 01:00:00+00',
      );
      expect(makassar.get(instant), DateTime.utc(2026, 1, 15, 1));
    });

    test('what it wrote reads back as the same instant, outside the hour '
        'the clocks repeat', () {
      // 01:00 to 01:59 EST on 1 November 2026: their wall clock is also
      // that of the hour before, which is what it reads back as.
      final repeated = DateTime.utc(2026, 11, 1, 6);
      for (var minutes = 0; minutes < 366 * 24 * 60; minutes += 30) {
        final instant = DateTime.utc(2026).add(Duration(minutes: minutes));
        expect(makassar.get(makassar.set(instant)), instant);
        if (!instant.isBefore(repeated) &&
            instant.isBefore(repeated.add(const Duration(hours: 1)))) {
          continue;
        }
        expect(newYork.get(newYork.set(instant)), instant, reason: '$instant');
      }
    });

    test('in the hour the clocks repeat west of UTC, the second instant '
        'reads back as the first', () {
      // 06:30Z is 01:30 EST, written as 01:30, read as 01:30 EDT.
      final second = DateTime.utc(2026, 11, 1, 6, 30);
      expect(newYork.set(second), '2026-11-01 01:30:00');
      expect(
        newYork.get(newYork.set(second)),
        DateTime.utc(2026, 11, 1, 5, 30),
      );
      // The first one keeps its instant.
      final first = DateTime.utc(2026, 11, 1, 5, 30);
      expect(newYork.get(newYork.set(first)), first);
    });

    test('in the hour the clocks repeat at or east of UTC, the first '
        'instant reads back as the second', () {
      final berlin = Cast.dateTimeIn('Europe/Berlin');
      // 00:30Z is 02:30 CEST, written as 02:30, read as 02:30 CET.
      final first = DateTime.utc(2026, 10, 25, 0, 30);
      expect(berlin.set(first), '2026-10-25 02:30:00');
      expect(berlin.get(berlin.set(first)), DateTime.utc(2026, 10, 25, 1, 30));
      // The second one keeps its instant.
      final second = DateTime.utc(2026, 10, 25, 1, 30);
      expect(berlin.get(berlin.set(second)), second);
    });

    test('null and text it does not read', () {
      expect(makassar.get(null), isNull);
      expect(makassar.get('soon'), isNull);
      // Read as strictly as it writes: no rolling over to 2 March.
      expect(makassar.get('2026-02-30 10:00:00'), isNull);
      expect(makassar.get('2026-02-30'), isNull);
      expect(makassar.get('2026-01-15 24:00:00'), isNull);
    });

    test('an instant outside the years 1 to 9999 is not read or written', () {
      // 9999-12-31 23:00 in New York is in the year 10000 in UTC.
      expect(newYork.get('9999-12-31 23:00:00'), isNull);
      expect(
        newYork.get('9999-12-31 18:59:59'),
        DateTime.utc(9999, 12, 31, 23, 59, 59),
      );
      // 02:00 UTC on 1 January of the year 1 is in the year 0 in New York.
      expect(() => newYork.set(DateTime.utc(1, 1, 1, 2)), throwsArgumentError);
      expect(
        () => Cast.dateIn('America/New_York').set(DateTime.utc(1, 1, 1, 2)),
        throwsArgumentError,
      );
      expect(newYork.set('0001-01-01T02:00:00Z'), '0001-01-01T02:00:00Z');
      expect(newYork.set(DateTime.utc(1, 1, 2)), startsWith('0001-01-01 '));
    });

    test(
      'the zone of the machine plays no part',
      () async {
        // A time in New York's spring gap, read and written in Makassar,
        // in a process whose own zone is New York.
        final dir = await Directory.systemTemp.createTemp('wall_clock_');
        addTearDown(() => deleteTempDirectory(dir));
        final script = File('${dir.path}/probe.dart')
          ..writeAsStringSync('''
import 'package:daravel/daravel.dart';

void main() {
  final cast = Cast.dateTimeIn('Asia/Makassar');
  print(DateTime(2026, 3, 8, 2, 30).hour);
  print((cast.get('2026-03-08 02:30:00')! as DateTime).toIso8601String());
  print(cast.set('2026-03-08 02:30:00'));
  print(cast.set(DateTime.utc(2026, 3, 7, 18, 30)));
}
''');
        final result = await Process.run(
          Platform.resolvedExecutable,
          [
            '--packages=${Isolate.packageConfigSync!.toFilePath()}',
            script.path,
          ],
          environment: {'TZ': 'America/New_York'},
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final lines = (result.stdout as String).trim().split('\n');
        // Only meaningful where the process takes TZ: 02:30 does not exist
        // in New York.
        if (lines.first != '3') {
          markTestSkipped('this platform does not read TZ=America/New_York');
          return;
        }
        expect(lines.skip(1), [
          '2026-03-07T18:30:00.000Z',
          '2026-03-08 02:30:00',
          '2026-03-08 02:30:00',
        ]);
      },
      testOn: '!windows',
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('the zone data ends in 2037: later summers are standard time', () {
      // package:timezone lists no transition after 2037, where PHP goes on
      // with the zone's rule: PHP writes 08:00 (EDT) for this instant.
      // When the data gains later years, this fails and the guide's note
      // on 2037 can go.
      expect(newYork.set(DateTime.utc(2050, 7, 1, 12)), '2050-07-01 07:00:00');
      expect(newYork.set(DateTime.utc(2037, 7, 1, 12)), '2037-07-01 08:00:00');
    });
  });

  group('daylight saving time, as PHP and Carbon read it', () {
    test('a time the clocks skip moves forward by the gap', () {
      expect(
        newYork.get('2026-03-08 02:30:00'),
        DateTime.utc(2026, 3, 8, 7, 30),
      );
      // 03:30 EDT: what Carbon stores for it.
      expect(newYork.set('2026-03-08 02:30:00'), '2026-03-08 03:30:00');
    });

    test('a repeated time west of UTC: the first occurrence', () {
      // 01:30 EDT, not 01:30 EST.
      expect(
        newYork.get('2026-11-01 01:30:00'),
        DateTime.utc(2026, 11, 1, 5, 30),
      );
    });

    test('a repeated time at or east of UTC: the second occurrence', () {
      // 02:30 CET, not 02:30 CEST.
      expect(
        Cast.dateTimeIn('Europe/Berlin').get('2026-10-25 02:30:00'),
        DateTime.utc(2026, 10, 25, 1, 30),
      );
    });

    for (final (zone, wall, instant) in _php) {
      test('$zone $wall', () {
        expect(Cast.dateTimeIn(zone).get(wall), _utc(instant));
      });
    }
  });

  group('Cast.dateIn', () {
    test('writes the date of the zone', () {
      // 01:00 on the 15th in Makassar, still the 14th in UTC.
      expect(makassarDate.set(DateTime.utc(2026, 1, 14, 17)), '2026-01-15');
      expect(makassarDate.set('2026-01-14T17:00:00Z'), '2026-01-15');
      expect(makassarDate.set('2026-01-15'), '2026-01-15');
      expect(makassarDate.set('2026-01-15 23:30:00'), '2026-01-15');
    });

    test('reads a date as the start of that day in the zone', () {
      expect(makassarDate.get('2026-01-15'), DateTime.utc(2026, 1, 14, 16));
      // Santiago skips midnight in spring: the day starts at 01:00.
      expect(
        Cast.dateIn('America/Santiago').get('2026-09-06'),
        DateTime.utc(2026, 9, 6, 4),
      );
    });
  });

  group('on a model (SQLite)', () {
    late DatabaseManager db;

    setUp(() async {
      db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      final schema = SchemaBuilder(await db.executor());
      await schema.create('bookings', (t) {
        t.id();
        t.dateTime('starts_at').nullable();
        t.date('day').nullable();
        t.dateTime('shown_at').nullable();
        t.timestamps();
      });
    });

    tearDown(() async {
      Clock.restore();
      await db.closeAll();
    });

    test(
      'zone-less columns hold the wall clock, timestamps the instant',
      () async {
        Clock.travelTo(DateTime.utc(2026, 1, 15, 1));
        final instant = DateTime.utc(2026, 1, 14, 17, 30);
        final booking = await Booking.definition.query(db: db).create({
          'starts_at': instant,
          'day': instant,
        });
        final row = (await db.select('SELECT * FROM bookings')).single;
        expect(row['starts_at'], '2026-01-15 01:30:00');
        expect(row['day'], '2026-01-15');
        // Timestamps stay instants in UTC (#543).
        expect(row['created_at'], '2026-01-15 01:00:00');

        final read = await Booking.definition
            .query(db: db)
            .findOrFail(booking.key!);
        expect(read.getAttr<DateTime>('starts_at'), instant);
        expect(read.getAttr<DateTime>('day'), DateTime.utc(2026, 1, 14, 16));
        expect(
          read.getAttr<DateTime>('created_at'),
          DateTime.utc(2026, 1, 15, 1),
        );
      },
    );

    test('a DateTime bound to a query is still sent in UTC', () async {
      await db.statement('INSERT INTO bookings (starts_at) VALUES (?)', [
        DateTime.utc(2026, 1, 15, 1),
      ]);
      final row = (await db.select('SELECT starts_at FROM bookings')).single;
      expect(row['starts_at'], '2026-01-15 01:00:00');
    });

    test(
      'timestamps cast to a zone are stamped in it, on every path',
      () async {
        final schema = SchemaBuilder(await db.executor());
        await schema.create('visits', (t) {
          t.id();
          t.integer('hits').defaultTo(0);
          t.timestamps();
          t.softDeletes();
        });
        Future<Map<String, Object?>> row() async =>
            (await db.select('SELECT * FROM visits')).single;
        Clock.travelTo(DateTime.utc(2026, 1, 15, 1));
        final visit = await Visit.definition.query(db: db).create({'hits': 1});
        expect((await row())['created_at'], '2026-01-15 09:00:00');
        expect((await row())['updated_at'], '2026-01-15 09:00:00');

        Clock.travelTo(DateTime.utc(2026, 1, 15, 2));
        await visit.increment('hits');
        expect((await row())['updated_at'], '2026-01-15 10:00:00');

        Clock.travelTo(DateTime.utc(2026, 1, 15, 3));
        await Visit.definition.query(db: db).update({'hits': 5});
        expect((await row())['updated_at'], '2026-01-15 11:00:00');

        Clock.travelTo(DateTime.utc(2026, 1, 15, 4));
        await Visit.definition.query(db: db).delete();
        expect((await row())['deleted_at'], '2026-01-15 12:00:00');
        expect((await row())['updated_at'], '2026-01-15 12:00:00');

        Clock.travelTo(DateTime.utc(2026, 1, 15, 5));
        await Visit.definition.query(db: db).restore();
        expect((await row())['deleted_at'], isNull);
        expect((await row())['updated_at'], '2026-01-15 13:00:00');
      },
    );

    test('toJson writes the instant; with a format, the wall clock', () {
      final booking = Booking()
        ..attachDatabase(db)
        ..setAttr('starts_at', DateTime.utc(2026, 1, 15, 1))
        ..setAttr('shown_at', DateTime.utc(2026, 1, 15, 1))
        ..setAttr('day', DateTime.utc(2026, 1, 15, 1));
      final json = booking.toJson();
      expect(json['starts_at'], '2026-01-15T01:00:00.000000Z');
      expect(json['day'], '2026-01-14T16:00:00.000000Z');
      expect(json['shown_at'], '2026-01-15 09:00:00');
    });
  });

  group('a format for toJson', () {
    test('formats in the zone, and its zone tokens describe the zone', () {
      final cast = Cast.dateTimeIn(
        'Asia/Makassar',
        format: r'c|e|T|O|P|p|Z|I|U',
      ) as ZonedDateTimeCast;
      expect(
        cast.serialize(DateTime.utc(2026, 1, 15, 1))!,
        '2026-01-15T09:00:00+08:00|Asia/Makassar|WITA|+0800|+08:00|+08:00|'
        '28800|0|1768438800',
      );
      expect(
        (Cast.dateTimeIn('Asia/Makassar', format: 'r') as ZonedDateTimeCast)
            .serialize(DateTime.utc(2026, 1, 15, 1)),
        'Thu, 15 Jan 2026 09:00:00 +0800',
      );
      for (final (zone, p) in [
        ('UTC', 'Z'),
        ('Etc/UTC', 'Z'),
        ('Etc/GMT', '+00:00'),
        ('Europe/London', '+00:00'),
        ('Europe/Dublin', '+00:00'),
        ('Europe/Lisbon', '+00:00'),
      ]) {
        // In January, as PHP 8.3 and 8.5 write them: Z for UTC only.
        final cast = Cast.dateTimeIn(zone, format: 'p') as ZonedDateTimeCast;
        expect(cast.serialize(DateTime.utc(2026, 1, 15, 1)), p, reason: zone);
      }
      // Swatch time is the same in every zone (PHP: 083).
      expect(
        (Cast.dateTimeIn('Asia/Tehran', format: 'B') as ZonedDateTimeCast)
            .serialize(DateTime.utc(2026, 1, 15, 1)),
        '083',
      );
      final summer = Cast.dateTimeIn(
        'America/New_York',
        format: 'Y-m-d H:i T I P',
      ) as ZonedDateTimeCast;
      expect(
        summer.serialize(DateTime.utc(2026, 7, 1, 12))!,
        '2026-07-01 08:00 EDT 1 -04:00',
      );
    });

    test('without one there is nothing to format', () {
      expect(
        (makassar as ZonedDateTimeCast).serialize(DateTime.utc(2026)),
        isNull,
      );
    });
  });

  group('with a dateFormat that names the zone,', () {
    final instant = DateTime.utc(2026, 1, 15);
    for (final (format, stored) in [
      (r'Y-m-d\TH:i:sP', '2026-01-15T08:00:00+08:00'),
      ('Y-m-d H:i:s O', '2026-01-15 08:00:00 +0800'),
      ('Y-m-d H:i:s T', '2026-01-15 08:00:00 WITA'),
      ('Y-m-d H:i:s.v', '2026-01-15 08:00:00.000'),
      ('U', '1768435200'),
    ]) {
      test('$format is written as Laravel writes it', () {
        expect(setWithDateFormat(makassar, instant, format), stored);
        expect(
          setWithDateFormat(makassar, '2026-01-15T00:00:00Z', format),
          stored,
        );
      });
    }

    test('what it wrote reads back as the same instant, also in the hour '
        'the clocks repeat', () {
      final newYork = Cast.dateTimeIn('America/New_York');
      for (final at in [
        DateTime.utc(2026, 7, 1, 12),
        DateTime.utc(2026, 11, 1, 5, 30),
        DateTime.utc(2026, 11, 1, 6, 30),
      ]) {
        expect(
          newYork.get(setWithDateFormat(newYork, at, r'Y-m-d\TH:i:sP')),
          at,
        );
      }
    });
  });

  test('model:show names them as Laravel does', () {
    expect(castName(makassar), 'datetime');
    expect(castName(makassarDate), 'date');
    expect(
      castName(Cast.dateTimeIn('Asia/Makassar', format: 'd/m/Y')),
      'datetime:d/m/Y',
    );
    expect(
      castName(Cast.dateIn('Asia/Makassar', format: 'd/m/Y')),
      'date:d/m/Y',
    );
  });
}
