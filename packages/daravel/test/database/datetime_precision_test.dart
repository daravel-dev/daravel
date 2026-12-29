import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Fractional-second precision on date columns (#839): Laravel's
/// `precision:` on `dateTime`, `timestamp`, `time`, `timestamps` and
/// `softDeletes`, and a model's `dateFormat` (Laravel's `$dateFormat`)
/// writing the fraction.
void main() {
  forEachDatabase(datetimePrecisionTests);

  group('precision compiles per dialect', () {
    const sqlite = SqliteSchemaGrammar();
    const postgres = PostgresSchemaGrammar();
    const mysql = MySqlSchemaGrammar();

    Blueprint dates() => Blueprint('t')
      ..dateTime('a', precision: 3)
      ..timestamp('b', precision: 6).useCurrent()
      ..time('c', precision: 2)
      ..timestamp('d')
      ..dateTime('e', precision: null)
      ..timestamp('f').useCurrent()
      ..timestamps(precision: 3)
      ..softDeletes('deleted_at', 3);

    test('the column keeps the precision', () {
      final blueprint = dates();
      expect(blueprint.columns.map((c) => c.precision), [
        3,
        6,
        2,
        0,
        null,
        0,
        3,
        3,
        3,
      ]);
      expect(
        (Blueprint('t')
              ..timestamps()
              ..softDeletes())
            .columns
            .map((c) => c.precision),
        [0, 0, 0],
      );
      expect(
        (Blueprint('t')..softDeletes('removed_at', 2)).columns.single.precision,
        2,
      );
    });

    test('PostgreSQL: TIMESTAMP(p) and TIME(p)', () {
      expect(
        postgres.compileCreate(dates()).single,
        'CREATE TABLE "t" ('
        '"a" TIMESTAMP(3) WITHOUT TIME ZONE NOT NULL, '
        '"b" TIMESTAMP(6) WITHOUT TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"c" TIME(2) WITHOUT TIME ZONE NOT NULL, '
        '"d" TIMESTAMP(0) WITHOUT TIME ZONE NOT NULL, '
        '"e" TIMESTAMP WITHOUT TIME ZONE NOT NULL, '
        '"f" TIMESTAMP(0) WITHOUT TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"created_at" TIMESTAMP(3) WITHOUT TIME ZONE NULL, '
        '"updated_at" TIMESTAMP(3) WITHOUT TIME ZONE NULL, '
        '"deleted_at" TIMESTAMP(3) WITHOUT TIME ZONE NULL)',
      );
    });

    test('MySQL: DATETIME(p), with CURRENT_TIMESTAMP(p) for useCurrent', () {
      for (final grammar in [mysql, const MySqlSchemaGrammar(.mariadb)]) {
        expect(
          grammar.compileCreate(dates()).single,
          'CREATE TABLE `t` ('
          '`a` DATETIME(3) NOT NULL, '
          '`b` TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6), '
          '`c` TIME(2) NOT NULL, '
          '`d` TIMESTAMP NOT NULL, '
          '`e` DATETIME NOT NULL, '
          '`f` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP, '
          '`created_at` TIMESTAMP(3) NULL, '
          '`updated_at` TIMESTAMP(3) NULL, '
          '`deleted_at` TIMESTAMP(3) NULL) '
          'DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci',
        );
      }
    });

    test('SQLite: ignored', () {
      expect(
        sqlite.compileCreate(dates()).single,
        'CREATE TABLE "t" ('
        '"a" DATETIME NOT NULL, '
        '"b" DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"c" TIME NOT NULL, '
        '"d" DATETIME NOT NULL, '
        '"e" DATETIME NOT NULL, '
        '"f" DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"created_at" DATETIME NULL, '
        '"updated_at" DATETIME NULL, '
        '"deleted_at" DATETIME NULL)',
      );
    });

    test('a changed column', () {
      Blueprint change() =>
          Blueprint('t', alter: true)
            ..timestamp('at', precision: 3).nullable().useCurrent().change();
      expect(
        postgres.compileAlter(change()).first,
        'ALTER TABLE "t" ALTER COLUMN "at" TYPE TIMESTAMP(3) WITHOUT TIME ZONE',
      );
      expect(mysql.compileAlter(change()), [
        'ALTER TABLE `t` MODIFY `at` TIMESTAMP(3) NULL '
            'DEFAULT CURRENT_TIMESTAMP(3)',
      ]);
    });

    group('useCurrentOnUpdate()', () {
      Blueprint updated() => Blueprint('t')
        ..timestamp('a').useCurrent().useCurrentOnUpdate()
        ..dateTime('b', precision: 3).useCurrent().useCurrentOnUpdate()
        ..timestamp('c', precision: 6).nullable().useCurrentOnUpdate()
        ..dateTime('d').useCurrentOnUpdate().comment('Seen')
        ..date('e').useCurrentOnUpdate();

      test('MySQL and MariaDB: ON UPDATE CURRENT_TIMESTAMP(p), of a date and '
          'time or timestamp column only', () {
        for (final grammar in [mysql, const MySqlSchemaGrammar(.mariadb)]) {
          expect(
            grammar.compileCreate(updated()).single,
            'CREATE TABLE `t` ('
            '`a` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP '
            'ON UPDATE CURRENT_TIMESTAMP, '
            '`b` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) '
            'ON UPDATE CURRENT_TIMESTAMP(3), '
            '`c` TIMESTAMP(6) NULL ON UPDATE CURRENT_TIMESTAMP(6), '
            "`d` DATETIME NOT NULL ON UPDATE CURRENT_TIMESTAMP COMMENT 'Seen', "
            '`e` DATE NOT NULL) '
            'DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci',
          );
        }
      });

      test('PostgreSQL and SQLite: ignored', () {
        for (final grammar in const <SchemaGrammar>[postgres, sqlite]) {
          final sql = grammar.compileCreate(updated()).join(';');
          expect(sql, contains('DEFAULT CURRENT_TIMESTAMP'));
          expect(sql, isNot(contains('ON UPDATE')));
        }
      });

      test('a changed column has it only when it is named again', () {
        List<String> change({required bool again}) {
          final blueprint = Blueprint('t', alter: true);
          final column = blueprint.timestamp('at', precision: 3).nullable();
          if (again) {
            column.useCurrentOnUpdate();
          }
          column.change();
          return mysql.compileAlter(blueprint);
        }

        expect(change(again: true), [
          'ALTER TABLE `t` MODIFY `at` TIMESTAMP(3) NULL '
              'ON UPDATE CURRENT_TIMESTAMP(3)',
        ]);
        expect(change(again: false), [
          'ALTER TABLE `t` MODIFY `at` TIMESTAMP(3) NULL',
        ]);
      });
    });

    test('a precision outside 0 to 6 is an ArgumentError', () {
      for (final define in <void Function(Blueprint)>[
        (t) => t.timestamp('a', precision: 7),
        (t) => t.dateTime('a', precision: -1),
        (t) => t.time('a', precision: 9),
        (t) => t.timestamps(precision: 7),
        (t) => t.softDeletes('deleted_at', 7),
      ]) {
        expect(() => define(Blueprint('t')), throwsArgumentError);
      }
    });
  });

  group('a model dateFormat', () {
    late DatabaseManager db;

    setUp(() async {
      db = sqliteInMemory();
      Clock.fake(DateTime.utc(2026, 3, 4, 5, 6, 7, 891, 234));
      await (await freshSchema(db, const ['runs'])).create('runs', (t) {
        t.id();
        t.string('name').nullable();
        t.dateTime('run_at', precision: 3).nullable();
        t.dateTime('local_at', precision: 3).nullable();
        t.integer('hits').defaultTo(0);
        t.timestamps(precision: 3);
        t.softDeletes('deleted_at', 3);
      });
    });
    tearDown(() async {
      Clock.restore();
      await db.closeAll();
    });

    _Run make(ModelDefinition<_Run> definition) =>
        definition.factory()..attachDatabase(db);
    ModelQuery<_Run> query(ModelDefinition<_Run> definition) =>
        ModelQuery<_Run>(definition, db: db);

    test('writes date casts and timestamps with milliseconds (.v)', () async {
      final run = make(_millis)
        ..setAttr('run_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456));
      expect(run.attributes['run_at'], '2026-01-02 03:04:05.123');
      run.setAttr('run_at', '2026-01-02T03:04:05.987654Z');
      expect(run.attributes['run_at'], '2026-01-02 03:04:05.987');
      // A string the cast does not read is left to the database.
      run.setAttr('run_at', 'tomorrow');
      expect(run.attributes['run_at'], 'tomorrow');
      run.setAttr('run_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456));
      await run.save();
      final row = await db.table('runs').sole();
      expect(row['run_at'], '2026-01-02 03:04:05.123');
      expect(row['created_at'], '2026-03-04 05:06:07.891');
      expect(row['updated_at'], '2026-03-04 05:06:07.891');
      expect(
        run.getAttr<DateTime>('run_at'),
        DateTime.utc(2026, 1, 2, 3, 4, 5, 123),
      );
    });

    test('an uncast timestamp stays a DateTime on the model', () async {
      final now = DateTime.utc(2026, 3, 4, 5, 6, 7, 891, 234);
      final run = make(_millis);
      await run.save();
      // Written in the format, kept on the model as the DateTime, as a
      // fresh read gives it, so toJson does not depend on the history.
      expect(run.attributes['created_at'], now);
      expect(run.attributes['updated_at'], now);
      expect(run.isDirty(), isFalse);
      expect(
        (await db.table('runs').sole())['created_at'],
        '2026-03-04 05:06:07.891',
      );
      Clock.travel(const Duration(milliseconds: 9));
      await run.touch();
      expect(run.attributes['updated_at'], isA<DateTime>());
      expect(
        (await db.table('runs').sole())['updated_at'],
        '2026-03-04 05:06:07.900',
      );
      Clock.travel(const Duration(milliseconds: 1));
      await run.increment('hits');
      expect(run.attributes['updated_at'], isA<DateTime>());
      expect(
        (await db.table('runs').sole())['updated_at'],
        '2026-03-04 05:06:07.901',
      );
      Clock.travel(const Duration(milliseconds: 1));
      await run.delete();
      expect(run.attributes['deleted_at'], isA<DateTime>());
      final row = await db.table('runs').sole();
      expect(row['deleted_at'], '2026-03-04 05:06:07.902');
      expect(row['updated_at'], '2026-03-04 05:06:07.902');
      // As a model without a dateFormat holds it.
      final plain = make(_seconds);
      await plain.save();
      expect(plain.attributes['created_at'], isA<DateTime>());
      final iso = matches(RegExp(r'^\d{4}-\d\d-\d\dT[\d:.]+Z$'));
      expect(run.toJson()['created_at'], iso);
      expect(plain.toJson()['created_at'], iso);
    });

    test('microseconds (.u), and the wall clock of a zone', () {
      final run = make(_micros)
        ..setAttr('run_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456))
        ..setAttr('local_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456));
      expect(run.attributes['run_at'], '2026-01-02 03:04:05.123456');
      // Asia/Makassar is UTC+8 all year.
      expect(run.attributes['local_at'], '2026-01-02 11:04:05.123456');
    });

    test('query updates, soft deletes and increments stamp it too', () async {
      await make(_millis).save();
      Clock.travel(const Duration(seconds: 1, milliseconds: 5));
      await query(_millis).update({'name': 'x'});
      expect(
        (await db.table('runs').sole())['updated_at'],
        '2026-03-04 05:06:08.896',
      );
      Clock.travel(const Duration(milliseconds: 1));
      final run = (await query(_millis).first())!;
      await run.increment('hits');
      expect(
        (await db.table('runs').sole())['updated_at'],
        '2026-03-04 05:06:08.897',
      );
      // A model that does not exist is written by its key, without events.
      Clock.travel(const Duration(milliseconds: 1));
      await (make(_millis)..setAttr('id', run.key)).increment('hits');
      expect(
        (await db.table('runs').sole())['updated_at'],
        '2026-03-04 05:06:08.898',
      );
      Clock.travel(const Duration(milliseconds: 1));
      await query(_millis).delete();
      final row = await db.table('runs').sole();
      expect(row['deleted_at'], '2026-03-04 05:06:08.899');
      expect(row['updated_at'], '2026-03-04 05:06:08.899');
    });

    test('without one, seconds as before', () async {
      final run = make(_seconds)
        ..setAttr('run_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456))
        ..setAttr('local_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456));
      expect(run.attributes['run_at'], '2026-01-02 03:04:05');
      expect(run.attributes['local_at'], '2026-01-02 11:04:05');
      await run.save();
      await query(_seconds).update({'name': 'x'});
      final row = await db.table('runs').sole();
      expect(row['run_at'], '2026-01-02 03:04:05');
      expect(row['updated_at'], '2026-03-04 05:06:07');
    });
  });
}

ModelDefinition<_Run> _definition(String? dateFormat) {
  late final ModelDefinition<_Run> definition;
  return definition = ModelDefinition<_Run>(
    table: 'runs',
    factory: () => _Run(definition),
    guarded: const [],
    softDeletes: true,
    dateFormat: dateFormat,
    casts: {
      'run_at': Cast.dateTime,
      'local_at': Cast.dateTimeIn('Asia/Makassar'),
    },
  );
}

final ModelDefinition<_Run> _millis = _definition('Y-m-d H:i:s.v');
final ModelDefinition<_Run> _micros = _definition('Y-m-d H:i:s.u');
final ModelDefinition<_Run> _seconds = _definition(null);

final class _Run extends Model {
  _Run(this._definition);

  final ModelDefinition<_Run> _definition;

  @override
  ModelDefinition<_Run> get modelDefinition => _definition;
}

/// Each database keeps the fraction a `precision: 3` column and a model
/// with `dateFormat` write, and reads it back: `daravel_mysql`'s
/// `orm_matrix_test.dart` runs it on MySQL and MariaDB.
void datetimePrecisionTests(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = open();
    schema = await freshSchema(db, const ['precise_runs']);
  });
  tearDown(() async {
    Clock.restore();
    await schema.dropIfExists('precise_runs');
    await db.closeAll();
  });

  test('precision: 3 columns keep the milliseconds a model writes', () async {
    await schema.create('precise_runs', (t) {
      t.id();
      t.dateTime('run_at', precision: 3).nullable();
      t.timestamp('plain_at').nullable();
      t.timestamps(precision: 3);
    });
    final columns = {
      for (final c in await schema.getColumns('precise_runs')) c.name: c.type,
    };
    switch (db.dialectOf()) {
      case SqlDialect.postgres:
        expect(columns['run_at'], 'timestamp(3) without time zone');
        expect(columns['plain_at'], 'timestamp(0) without time zone');
      case SqlDialect.mysql || SqlDialect.mariadb:
        expect(columns['run_at'], 'datetime(3)');
        expect(columns['plain_at'], 'timestamp');
      case SqlDialect.sqlite:
        expect(columns['run_at'], 'DATETIME');
    }

    Clock.fake(DateTime.utc(2026, 3, 4, 5, 6, 7, 891));
    late final ModelDefinition<_PreciseRun> definition;
    definition = ModelDefinition<_PreciseRun>(
      table: 'precise_runs',
      factory: () => _PreciseRun(definition),
      guarded: const [],
      dateFormat: 'Y-m-d H:i:s.v',
      casts: {'run_at': Cast.dateTime},
    );
    final run = definition.factory()
      ..attachDatabase(db)
      ..setAttr('run_at', DateTime.utc(2026, 1, 2, 3, 4, 5, 123));
    await run.save();
    final read = (await ModelQuery<_PreciseRun>(
      definition,
      db: db,
    ).find(run.key!))!;
    expect(
      read.getAttr<DateTime>('run_at'),
      DateTime.utc(2026, 1, 2, 3, 4, 5, 123),
    );
    // Uncast, the timestamps are written in the format and stay a
    // DateTime on the saved model.
    expect(
      run.attributes['created_at'],
      DateTime.utc(2026, 3, 4, 5, 6, 7, 891),
    );
    expect(run.attributes['updated_at'], isA<DateTime>());
    expect(
      parseDateTime(read.attributes['created_at']),
      DateTime.utc(2026, 3, 4, 5, 6, 7, 891),
    );
    Clock.travel(const Duration(milliseconds: 4));
    await run.touch();
    expect(
      run.attributes['updated_at'],
      DateTime.utc(2026, 3, 4, 5, 6, 7, 895),
    );
    final touched = (await ModelQuery<_PreciseRun>(
      definition,
      db: db,
    ).find(run.key!))!;
    expect(
      parseDateTime(touched.attributes['updated_at']),
      DateTime.utc(2026, 3, 4, 5, 6, 7, 895),
    );
  });

  test(
    'PostgreSQL reports time, timestamptz and a default precision',
    () async {
      if (db.dialectOf() != SqlDialect.postgres) {
        markTestSkipped('PostgreSQL only');
        return;
      }
      await schema.create('precise_runs', (t) {
        t.id();
        t.dateTime('six_at', precision: null).nullable();
        t.time('clock', precision: 2).nullable();
      });
      await db.statement(
        'ALTER TABLE precise_runs ADD COLUMN zoned_at timestamptz, '
        'ADD COLUMN zoned3_at timestamp(3) with time zone, '
        'ADD COLUMN raw_clock time(4), ADD COLUMN plain_clock time',
      );
      final types = {
        for (final c in await schema.getColumns('precise_runs')) c.name: c.type,
      };
      expect(types, {
        'id': 'bigint',
        'six_at': 'timestamp without time zone',
        'clock': 'time(2) without time zone',
        'zoned_at': 'timestamp with time zone',
        'zoned3_at': 'timestamp(3) with time zone',
        'raw_clock': 'time(4) without time zone',
        'plain_clock': 'time without time zone',
      });
    },
  );
}

final class _PreciseRun extends Model {
  _PreciseRun(this._definition);

  final ModelDefinition<_PreciseRun> _definition;

  @override
  ModelDefinition<_PreciseRun> get modelDefinition => _definition;
}
