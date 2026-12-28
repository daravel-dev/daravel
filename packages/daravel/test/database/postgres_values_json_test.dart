import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class _Place extends Model {
  static final ModelDefinition<_Place> definition = ModelDefinition<_Place>(
    table: 'pg_places',
    factory: _Place.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<_Place> get modelDefinition => definition;
}

enum _Mood { ok, sad }

final class _Guest extends Model {
  static final ModelDefinition<_Guest> definition = ModelDefinition<_Guest>(
    table: 'pg_guests',
    factory: _Guest.new,
    guarded: [],
    timestamps: false,
    casts: {'mood': const EnumCast(_Mood.values), 'name': Cast.string},
  );
  @override
  ModelDefinition<_Guest> get modelDefinition => definition;
}

/// A type and the values of it that are written.
const Map<String, List<String>> _values = {
  'timetz': ['10:20:30+07', '00:00:00-05:30', '24:00:00+00:00:15', '1:2:3Z'],
  'bit(3)': ['101', '000'],
  'varbit': ['10101010101', '1', ''],
  'xml': ['<a b="1">é</a>', 'text'],
  '"char"': ['c', ''],
  'pg_lsn': ['16/B374D848', '0/0'],
  'int4range': ['[1,5)', '(1,5]', '(,5)', '[1,)', '(,)', 'empty'],
  'int8range': ['[-9223372036854775808,5)', '[1,1]'],
  'numrange': ['[1.50,5)', '(-0.001,1e20]', '(,2)', 'empty', '[1.0,1]'],
  'daterange': ['[2026-01-01,2026-01-05]', '(,2026-01-01)', 'empty'],
  'tsrange': [
    '[2026-01-01 02:03:04.5,2026-01-02)',
    '(,2026-01-02]',
    '[2026-01-01,2026-01-01]',
    '["0044-03-15 BC",)',
    'empty',
  ],
  'tstzrange': ['[2026-01-01 02:03:04+07,2026-01-02 00:00Z)', '(,)', 'empty'],
  'int4multirange': ['{[1,3),[5,7)}', '{}', '{(,1)}'],
  'int8multirange': ['{[1,3)}'],
  'nummultirange': ['{[1.5,3),(3,)}'],
  'datemultirange': ['{[2026-01-01,2026-01-05)}'],
  'tsmultirange': ['{[2026-01-01 02:03:04,2026-01-02)}'],
  'tstzmultirange': ['{[2026-01-01 02:03:04Z,infinity)}'],
  'point': [
    '(1,2)',
    '(1.5,-0.25)',
    '(0.0001,0.00001)',
    '(123456789012345,1234567890123456)',
    '(1e300,-1.5e-300)',
    '(Infinity,NaN)',
    '(-0,0.1)',
  ],
  'line': ['{1,2.5,-3}'],
  'lseg': ['[(1,2),(3,4)]'],
  'box': ['(3,4),(1,2)'],
  'path': ['((1,2),(3,4))', '[(1,2),(3,4)]'],
  'polygon': ['((1,2),(3,4),(5,6))'],
  'circle': ['<(1,2),3.5>'],
  'tsvector': ["'cat':2A 'fat':1A,3", "a b:7 'it''s' 'back\\\\slash'"],
  'pg_places_mood': ['ok', 'nicht so übel'],
};

/// What the driver reads as an object of its own, or not at all, goes to
/// JSON as the text the server shows (`DARAVEL_TEST_PG`), which PDO gives
/// Laravel.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group(
    'JSON of a column PostgreSQL has a type of its own for',
    tags: 'integration',
    skip: url == null ? 'DARAVEL_TEST_PG is not set' : false,
    () {
      for (final client in ['daravel', 'package']) {
        test('of a model, of a row, and as Cast.string reads it: $client', () async {
          final db = postgresFromUrl(url!, client: client);
          Future<void> drop() async {
            await db.statement('DROP TABLE IF EXISTS pg_places');
            await db.statement('DROP TYPE IF EXISTS pg_places_mood');
          }

          addTearDown(() async {
            await drop();
            await db.closeAll();
          });
          await drop();
          await db.statement(
            "CREATE TYPE pg_places_mood AS ENUM ('ok', 'nicht so übel')",
          );
          final names = [for (final (i, _) in _values.keys.indexed) 'c$i'];
          await db.statement(
            'CREATE TABLE pg_places (id SERIAL PRIMARY KEY, '
            '${[for (final (i, type) in _values.keys.indexed) 'c$i $type'].join(', ')})',
          );
          for (final (i, entry) in _values.entries.indexed) {
            for (final value in entry.value) {
              await db.statement(
                'INSERT INTO pg_places (c$i) VALUES (?::text::${entry.key})',
                [value],
              );
            }
          }
          final expected = await db.select(
            'SELECT id, ${[for (final name in names) '$name::text AS $name'].join(', ')} '
            'FROM pg_places ORDER BY id',
          );
          expect(expected, hasLength(greaterThan(names.length)));

          final models = await _Place.definition
              .query(db: db)
              .orderBy('id')
              .get();
          final rows = await db.select('SELECT * FROM pg_places ORDER BY id');
          for (final (i, row) in expected.indexed) {
            final type = [
              for (final (c, type) in _values.keys.indexed)
                if (row['c$c'] != null) type,
            ];
            expect(
              jsonDecode(Response.encodeJson(rows[i])),
              row,
              reason: '$type',
            );
            expect(models[i].toJson(), row, reason: 'a model with $type');
            for (final name in names) {
              expect(
                Cast.string.get(rows[i][name]),
                row[name],
                reason: '$type',
              );
            }
          }
          for (final response in [
            Response.json(models),
            Response.json(rows, phpCompatible: true),
          ]) {
            expect(jsonDecode(await response.bodyText()), expected);
          }
        });
      }

      test('an enum of the database under an enum cast', () async {
        final db = postgresFromUrl(url!);
        Future<void> drop() async {
          await db.statement('DROP TABLE IF EXISTS pg_guests');
          await db.statement('DROP TYPE IF EXISTS pg_guests_mood');
        }

        addTearDown(() async {
          await drop();
          await db.closeAll();
        });
        await drop();
        await db.statement("CREATE TYPE pg_guests_mood AS ENUM ('ok', 'sad')");
        await db.statement(
          'CREATE TABLE pg_guests '
          '(id SERIAL PRIMARY KEY, mood pg_guests_mood, name pg_guests_mood)',
        );
        final guests = _Guest.definition.query(db: db);
        final made = await guests.create({'mood': _Mood.sad, 'name': 'ok'});
        final read = (await guests.find(made.key!))!;
        expect(read.getAttr<Object?>('mood'), _Mood.sad);
        expect(read.getAttr<Object?>('name'), 'ok');
        expect(read.toJson(), {'id': 1, 'mood': 'sad', 'name': 'ok'});
        await read.update({'mood': _Mood.ok});
        expect(await guests.where('mood', _Mood.ok).count(), 1);
      });
    },
  );

  group('JSON of a value made in Dart', () {
    pg.UndecodedBytes bytes(int oid, List<int> bytes) => pg.UndecodedBytes(
      typeOid: oid,
      isBinary: true,
      bytes: Uint8List.fromList(bytes),
      encoding: utf8,
    );

    test('a range and a point', () {
      expect(
        jsonDecode(
          Response.encodeJson([
            pg.IntRange(1, 5, pg.Bounds(.inclusive, .inclusive)),
            pg.DateRange(
              DateTime.utc(2026),
              null,
              pg.Bounds(.inclusive, .exclusive),
            ),
            pg.DateTimeRange(
              DateTime.utc(2026, 1, 1, 2, 3, 4, 0, 50),
              DateTime.utc(2026, 1, 2),
              pg.Bounds(.exclusive, .inclusive),
            ),
            const pg.Point(1, 2.5),
          ]),
        ),
        [
          '[1,6)',
          '[2026-01-01,)',
          '("2026-01-01 02:03:04.00005","2026-01-02 00:00:00"]',
          '(1,2.5)',
        ],
      );
    });

    test('bytes that say no text stay an error', () {
      for (final value in [
        // 12.34 in `lc_monetary` of en_US, 1234 in that of ja_JP.
        bytes(790, [0, 0, 0, 0, 0, 0, 4, 210]),
        // A composite, an array of `timetz` and a type of an extension.
        bytes(2249, [0, 0, 0, 0]),
        bytes(1270, [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 242]),
        bytes(16400, [0, 1, 65]),
        // Not UTF-8.
        bytes(16400, [65, 255]),
      ]) {
        expect(
          () => Response.encodeJson(value),
          throwsA(isA<JsonUnsupportedObjectError>()),
          reason: '${value.typeOid}',
        );
      }
    });
  });
}
