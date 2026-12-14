@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A table a Laravel application with `app.timezone` at `Asia/Makassar`
/// shares: `starts_at` (DATETIME) and `day` (DATE) hold its wall clock,
/// `paid_at` and the timestamps (TIMESTAMP) instants.
final class Booking extends Model {
  static final ModelDefinition<Booking> definition = ModelDefinition<Booking>(
    table: 'wall_clock_bookings',
    factory: Booking.new,
    guarded: [],
    casts: {
      'starts_at': Cast.dateTimeIn('Asia/Makassar'),
      'day': Cast.dateIn('Asia/Makassar'),
      'paid_at': Cast.dateTime,
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTime,
    },
  );

  @override
  ModelDefinition<Booking> get modelDefinition => Booking.definition;
}

/// #725 against a real server: the zoned casts write and read the wall
/// clock of their zone, and a `TIMESTAMP` and a bound `DateTime` stay
/// instants in a session at UTC (#543). Runs only with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  group('MySQL', () {
    late Application app;
    setUp(() async {
      final uri = Uri.parse(url!);
      final user = uri.userInfo.split(':');
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.port}',
            'DB_DATABASE': uri.path.replaceFirst('/', ''),
            'DB_USERNAME': user.first,
            'DB_PASSWORD': user.length > 1 ? user[1] : '',
          })
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('wall_clock_bookings');
        await schema.create('wall_clock_bookings', (table) {
          table.id();
          table.dateTime('starts_at').nullable();
          table.date('day').nullable();
          table.timestamp('paid_at').nullable();
          table.timestamps();
        });
      });
    });
    tearDown(() async {
      Clock.restore();
      await app.run(
        () async =>
            (await Schema.builder()).dropIfExists('wall_clock_bookings'),
      );
      await app.shutdown();
    });

    test(
      'DATETIME and DATE hold the wall clock; TIMESTAMP the instant',
      () async {
        await app.run(() async {
          final session = await DB.select('SELECT @@session.time_zone AS tz');
          expect(session.single['tz'], '+00:00');

          Clock.travelTo(DateTime.utc(2026, 1, 15, 1));
          final instant = DateTime.utc(2026, 1, 14, 17, 30);
          final booking = await Booking.definition.query().create({
            'starts_at': instant,
            'day': instant,
            'paid_at': instant,
          });
          final row = (await DB.select(
            'SELECT CAST(starts_at AS CHAR) AS starts_at, '
            'CAST(day AS CHAR) AS day, UNIX_TIMESTAMP(paid_at) AS paid_at, '
            'UNIX_TIMESTAMP(created_at) AS created_at '
            'FROM wall_clock_bookings',
          )).single;
          expect(row['starts_at'], '2026-01-15 01:30:00');
          expect(row['day'], '2026-01-15');
          expect(
            int.parse('${row['paid_at']}'),
            instant.millisecondsSinceEpoch ~/ 1000,
          );
          expect(
            int.parse('${row['created_at']}'),
            DateTime.utc(2026, 1, 15, 1).millisecondsSinceEpoch ~/ 1000,
          );

          final read = await Booking.definition.query().findOrFail(
            booking.key!,
          );
          expect(read.getAttr<DateTime>('starts_at'), instant);
          expect(read.getAttr<DateTime>('day'), DateTime.utc(2026, 1, 14, 16));
          expect(read.getAttr<DateTime>('paid_at'), instant);
        });
      },
    );

    test('a row the Laravel application wrote reads as its instant', () async {
      await app.run(() async {
        await DB.statement(
          'INSERT INTO wall_clock_bookings (starts_at, day) '
          "VALUES ('2026-01-15 09:00:00', '2026-01-15')",
        );
        final read = await Booking.definition.query().firstOrFail();
        expect(
          read.getAttr<DateTime>('starts_at'),
          DateTime.utc(2026, 1, 15, 1),
        );
        expect(read.getAttr<DateTime>('day'), DateTime.utc(2026, 1, 14, 16));
      });
    });

    test('a DateTime bound to a query is still sent in UTC', () async {
      await app.run(() async {
        final instant = DateTime.utc(2026, 1, 15, 1);
        await DB.statement(
          'INSERT INTO wall_clock_bookings (starts_at, paid_at) VALUES (?, ?)',
          [instant, instant],
        );
        final row = (await DB.select(
          'SELECT CAST(starts_at AS CHAR) AS starts_at, '
          'UNIX_TIMESTAMP(paid_at) AS paid_at FROM wall_clock_bookings',
        )).single;
        expect(row['starts_at'], '2026-01-15 01:00:00');
        expect(
          int.parse('${row['paid_at']}'),
          instant.millisecondsSinceEpoch ~/ 1000,
        );
      });
    });
  }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_MYSQL' : false);
}
