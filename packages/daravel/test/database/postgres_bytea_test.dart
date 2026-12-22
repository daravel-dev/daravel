@Tags(['integration'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class ByteRow extends Model {
  static final ModelDefinition<ByteRow> definition = ModelDefinition<ByteRow>(
    table: 'pg_byte_rows',
    factory: ByteRow.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<ByteRow> get modelDefinition => ByteRow.definition;
}

/// A UUID as 16 bytes: six of them are not valid UTF-8.
final Uint8List _uuid = Uint8List.fromList([
  0x0B, 0x9A, 0x2F, 0x8E, 0x5C, 0x1D, 0x4C, 0x47, //
  0x9A, 0x3E, 0x2F, 0x0D, 0x6C, 0x7B, 0x8A, 0x91,
]);

/// On PostgreSQL (`DARAVEL_TEST_PG`) a `Uint8List` binding is a `bytea`,
/// wherever it is used, and a `bytea` column reads as a `Uint8List`; a
/// plain `List<int>` stays an array, for `int[]` columns and `= ANY(?)`
/// (#898).
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group('bytea bindings', () {
    late DatabaseManager db;

    setUp(() async {
      db = postgresFromUrl(url!);
      final schema = await freshSchema(db, ['pg_byte_rows']);
      await schema.create('pg_byte_rows', (t) {
        t.id();
        t.binary('data');
      });
      await db.statement(
        'ALTER TABLE pg_byte_rows ADD COLUMN ids integer[] NULL',
      );
    });
    tearDown(() => db.closeAll());

    test('a Uint8List is stored and read back as the same bytes, with a '
        'binding and without one, through a model and in a where', () async {
      await db.table('pg_byte_rows').insert({'data': _uuid});
      for (final row in [
        (await db.select('SELECT data FROM pg_byte_rows')).single,
        (await db.select('SELECT data FROM pg_byte_rows WHERE id = ?', [
          1,
        ])).single,
      ]) {
        expect(row['data'], isA<Uint8List>());
        expect(row['data'], _uuid);
      }
      expect(await db.table('pg_byte_rows').where('data', _uuid).count(), 1);
      final created = await ByteRow.definition.query(db: db).create({
        'data': _uuid,
      });
      final read = (await ByteRow.definition
          .query(db: db)
          .find(created.getAttr<Object>('id')))!;
      expect(read.getAttr<List<int>>('data'), _uuid);
    });

    test('a Uint8List is a bytea where the server cannot tell its type '
        'from a column', () async {
      final row = (await db.select(
        'SELECT ? AS b, length(?) AS n, encode(?, \'hex\') AS h',
        [_uuid, _uuid, _uuid],
      )).single;
      expect(row['b'], _uuid);
      expect(row['n'], 16, reason: 'bytes, not the 34 characters of \\x...');
      expect(row['h'], '0b9a2f8e5c1d4c479a3e2f0d6c7b8a91');
    });

    test('a List<int> stays an array: int[] columns and = ANY(?)', () async {
      await db.table('pg_byte_rows').insert({
        'data': _uuid,
        'ids': <int>[1, 2, 300],
      });
      final row = (await db.table('pg_byte_rows').first())!;
      expect(row['ids'], [1, 2, 300]);
      expect(
        await db.select('SELECT id FROM pg_byte_rows WHERE id = ANY(?)', [
          <int>[1, 2],
        ]),
        [
          {'id': 1},
        ],
      );
    });
  }, skip: url == null || url.isEmpty ? 'set DARAVEL_TEST_PG' : false);
}
