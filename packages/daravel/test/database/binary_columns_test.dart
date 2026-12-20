import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class BinaryRow extends Model {
  static final ModelDefinition<BinaryRow> definition =
      ModelDefinition<BinaryRow>(
        table: 'binary_rows',
        factory: BinaryRow.new,
        guarded: [],
        timestamps: false,
      );
  @override
  ModelDefinition<BinaryRow> get modelDefinition => BinaryRow.definition;
}

void main() {
  forEachDatabase(binaryColumnTests);
}

/// A UUID as 16 bytes: six of them are not valid UTF-8 (#522).
final Uint8List uuidBytes = Uint8List.fromList([
  0x0B, 0x9A, 0x2F, 0x8E, 0x5C, 0x1D, 0x4C, 0x47, //
  0x9A, 0x3E, 0x2F, 0x0D, 0x6C, 0x7B, 0x8A, 0x91,
]);

/// Binary columns hold bytes and give them back as bytes, as Laravel's
/// PDO does: `binary()` (BLOB, BYTEA), and on MySQL and MariaDB also
/// `BINARY(16)` and `VARBINARY(255)`, which were read as UTF-8 text (#522).
/// With a binding and without one (the two protocols of MySQL), through a
/// model, and in a `where`. Also run by the MySQL driver's ORM matrix.
void binaryColumnTests(DatabaseOpener open) {
  late DatabaseManager db;
  late bool mysql;
  final short = Uint8List.fromList([0xC0, 0xFF, 0xEE]);

  setUp(() async {
    db = open();
    mysql = db.dialectOf() == SqlDialect.mysql;
    final schema = await freshSchema(db, ['binary_rows']);
    await schema.create('binary_rows', (t) {
      t.id();
      t.binary('blob');
      if (!mysql) {
        t.binary('fixed_bytes');
        t.binary('var_bytes');
      }
    });
    if (mysql) {
      await db.statement(
        'ALTER TABLE binary_rows ADD fixed_bytes BINARY(16) NOT NULL, '
        'ADD var_bytes VARBINARY(255) NOT NULL',
      );
    }
    await db.table('binary_rows').insert({
      'blob': uuidBytes,
      'fixed_bytes': uuidBytes,
      'var_bytes': short,
    });
  });
  tearDown(() => db.closeAll());

  void expectBytes(Map<String, Object?> row) {
    for (final (column, bytes) in [
      ('blob', uuidBytes),
      ('fixed_bytes', uuidBytes),
      ('var_bytes', short),
    ]) {
      expect(row[column], isA<Uint8List>(), reason: column);
      expect(row[column], bytes, reason: column);
    }
  }

  test('read without a binding and with one', () async {
    expectBytes((await db.select('SELECT * FROM binary_rows')).single);
    expectBytes(
      (await db.select('SELECT * FROM binary_rows WHERE id = ?', [1])).single,
    );
    expectBytes((await db.table('binary_rows').where('id', 1).first())!);
  });

  test(
    'a model holds the bytes, and a List<int> accessor reads them',
    () async {
      final row = (await BinaryRow.definition.query(db: db).first())!;
      expect(row.getAttr<List<int>>('fixed_bytes'), uuidBytes);
      expect(row.getAttr<List<int>>('var_bytes'), short);
      final created = await BinaryRow.definition.query(db: db).create({
        'blob': short,
        'fixed_bytes': uuidBytes,
        'var_bytes': uuidBytes,
      });
      final read = (await BinaryRow.definition
          .query(db: db)
          .find(created.getAttr<Object>('id')))!;
      expect(read.getAttr<List<int>>('var_bytes'), uuidBytes);
    },
  );

  test('a List<int> binding is bytes too', () async {
    if (db.dialectOf() == SqlDialect.postgres) {
      // package:postgres sends a List<int> as an array: bytea stores its
      // text. Bind a Uint8List there.
      markTestSkipped('PostgreSQL: bind a Uint8List');
      return;
    }
    final plain = <int>[...uuidBytes];
    await db.table('binary_rows').insert({
      'blob': plain,
      'fixed_bytes': plain,
      'var_bytes': <int>[0xC0, 0xFF, 0xEE],
    });
    expect(
      await db.table('binary_rows').where('fixed_bytes', plain).count(),
      2,
    );
    final rows = await db.table('binary_rows').orderBy('id').get();
    expect(rows.last['blob'], uuidBytes);
    expect(rows.last['fixed_bytes'], uuidBytes);
    expect(rows.last['var_bytes'], short);
  });

  test('MySQL: other lists stay JSON text, and a List<int> that is not '
      'bytes is refused', () async {
    if (!mysql) {
      markTestSkipped('MySQL and MariaDB only');
      return;
    }
    await db.statement('ALTER TABLE binary_rows ADD doc JSON NULL');
    final decoded = jsonDecode('[1, 2]') as List<Object?>;
    for (final list in [
      <Object?>[1, 'a'],
      decoded,
      <String>['x'],
    ]) {
      await db.table('binary_rows').where('id', 1).update({'doc': list});
      final doc = (await db.table('binary_rows').where('id', 1).first())!;
      expect(jsonDecode('${doc['doc']}'), list);
    }
    await db.table('binary_rows').where('id', 1).update({
      'doc': <String, Object?>{},
    });
    await db.table('binary_rows').where('id', 1).update({
      'doc->flags': [1, 2],
    });
    final doc = (await db.table('binary_rows').where('id', 1).first())!;
    expect(jsonDecode('${doc['doc']}'), {
      'flags': [1, 2],
    });
    await expectLater(
      db.table('binary_rows').where('id', 1).update({
        'doc': <int>[1, 1000],
      }),
      throwsA(predicate((Object e) => '$e'.contains('1000 is not a byte'))),
    );
  });

  test('a where on bytes finds the row', () async {
    expect(
      await db.table('binary_rows').where('fixed_bytes', uuidBytes).count(),
      1,
    );
    expect(await db.table('binary_rows').where('var_bytes', short).count(), 1);
  });
}
