@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres_infinity.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class _Term extends Model {
  static final ModelDefinition<_Term> definition = ModelDefinition<_Term>(
    table: 'pg_terms',
    factory: _Term.new,
    guarded: [],
    timestamps: false,
    casts: {'ends_at': Cast.dateTime},
  );
  @override
  ModelDefinition<_Term> get modelDefinition => definition;
}

/// PostgreSQL (`DARAVEL_TEST_PG`) holds `infinity` and `-infinity` in a
/// `date`, `timestamp` and `timestamptz`, which no [DateTime] can: a row
/// gives the text PDO gives Laravel.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('infinity', () {
    late DatabaseManager db;

    setUp(() => db = postgresFromUrl(url!));
    tearDown(() => db.closeAll());

    for (final type in ['date', 'timestamp', 'timestamptz']) {
      test('a $type gives the text, and the other rows their dates', () async {
        final rows = await db.select('''
          SELECT d::$type AS d, n FROM (VALUES
            ('2024-01-02', 1), ('infinity', 2), ('-infinity', 3), (NULL, 4)
          ) v(d, n) ORDER BY n''');
        expect(rows.map((row) => row['n']), [1, 2, 3, 4]);
        expect(rows[0]['d'], DateTime.utc(2024, 1, 2));
        expect(rows[0]['d'], isA<DatabaseDateTime>());
        expect(rows[1]['d'], 'infinity');
        expect(rows[2]['d'], '-infinity');
        expect(rows[3]['d'], isNull);
      });

      test('a $type[] gives the text beside its dates', () async {
        final row = (await db.select('''
          SELECT '{2024-01-02,infinity,NULL,-infinity}'::$type[] AS mixed,
            '{infinity}'::$type[] AS one,
            '{{infinity,2024-01-02},{2024-01-03,-infinity}}'::$type[] AS nested,
            '[5:6]={2024-01-02,infinity}'::$type[] AS bounds,
            '{2024-01-02,NULL}'::$type[] AS finite,
            '{}'::$type[] AS empty,
            NULL::$type[] AS missing,
            7 AS n''')).single;
        final day = DateTime.utc(2024, 1, 2);
        expect(row['mixed'], [day, 'infinity', null, '-infinity']);
        expect(row['one'], ['infinity']);
        expect(row['nested'], [
          ['infinity', day],
          [DateTime.utc(2024, 1, 3), '-infinity'],
        ]);
        expect(row['bounds'], [day, 'infinity']);
        expect(row['finite'], [day, null]);
        expect(row['finite'], isA<List<DateTime?>>());
        expect(row['empty'], isA<List<DateTime?>>());
        expect(row['empty'], isEmpty);
        expect(row['missing'], isNull);
        expect(row['n'], 7);
        // Text and dates in one list reach JSON.
        final json = jsonDecode(Response.encodeJson(row['mixed'])) as List;
        expect(json, [
          '2024-01-02T00:00:00.000000Z',
          'infinity',
          null,
          '-infinity',
        ]);
      });

      test('a $type[] is still written, bound to a column', () async {
        final schema = await freshSchema(db, ['pg_terms']);
        await schema.create('pg_terms', (t) => t.id());
        await db.statement('ALTER TABLE pg_terms ADD COLUMN days $type[] NULL');
        final days = [DateTime.utc(2024, 1, 2), DateTime.utc(2024, 1, 3)];
        await db.table('pg_terms').insert({'days': days});
        expect((await db.table('pg_terms').get()).single['days'], days);
        // A typed binding goes through the codec of the array.
        final typed = pg.TypedValue(switch (type) {
          'date' => pg.Type.dateArray,
          'timestamp' => pg.Type.timestampArray,
          _ => pg.Type.timestampTzArray,
        }, days);
        expect((await db.select('SELECT ? AS days', [typed])).single, {
          'days': days,
        });
      });
    }

    test('an array the server sends as text is left as its text', () async {
      final uri = Uri.parse(url!);
      final [username, password] = uri.userInfo.split(':');
      final connection = await pg.Connection.open(
        pg.Endpoint(
          host: uri.host,
          port: uri.port,
          database: uri.pathSegments.single,
          username: username,
          password: password,
        ),
        settings: pg.ConnectionSettings(
          sslMode: pg.SslMode.disable,
          typeRegistry: postgresTypes,
        ),
      );
      addTearDown(connection.close);
      for (final type in ['date', 'timestamp', 'timestamptz']) {
        final row = (await connection.execute(
          "SELECT '{infinity,-infinity}'::$type[], '-infinity'::$type",
          queryMode: pg.QueryMode.simple,
        )).single;
        expect(
          [for (final value in row) (value! as pg.UndecodedBytes).asString],
          ['{infinity,-infinity}', '-infinity'],
        );
      }
    });

    test('a transaction reads it and goes on', () async {
      final read = await db.transaction(() async {
        final row = (await db.select(
          "SELECT '{infinity}'::timestamptz[] AS a, 'infinity'::date AS d",
        )).single;
        return [row, (await db.select('SELECT 1 AS one')).single];
      });
      expect(read, [
        {
          'a': ['infinity'],
          'd': 'infinity',
        },
        {'one': 1},
      ]);
    });

    test('a model reads its other columns, and its date cast says what '
        'the column holds', () async {
      final schema = await freshSchema(db, ['pg_terms']);
      await schema.create('pg_terms', (t) {
        t.id();
        t.string('name');
        t.timestamp('ends_at').nullable();
      });
      await db.table('pg_terms').insert({'name': 'a', 'ends_at': 'infinity'});
      final term = (await _Term.definition.query(db: db).first())!;
      expect(term.getAttr<String>('name'), 'a');
      expect(term.attributes['ends_at'], 'infinity');
      expect(
        () => term.getAttr<DateTime?>('ends_at'),
        throwsA(isA<FormatException>()),
      );
      term.setAttr('name', 'b');
      expect(await term.save(), isTrue);
      final row = (await db.table('pg_terms').get()).single;
      expect((row['name'], row['ends_at']), ('b', 'infinity'));
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
