import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _File extends Model {
  static final ModelDefinition<_File> d = ModelDefinition<_File>(
    table: 'files',
    factory: _File.new,
    guarded: const [],
    timestamps: false,
  );
  @override
  ModelDefinition<_File> get modelDefinition => d;
}

/// What an application does to a row after it made a model of it is not a
/// change of the model.
void main() {
  test('bytes, lists and maps of the row', () {
    final row = <String, Object?>{
      'id': 1,
      'data': Uint8List.fromList([1, 2]),
      'meta': {
        'tags': ['a'],
      },
    };
    for (final file in [_File()..hydrateFrom(row), _File.d.hydrate(row)]) {
      final data = row['data']! as Uint8List;
      final tags = (row['meta']! as Map)['tags']! as List;
      data[0] = 9;
      tags.add('b');
      for (final held in [file.original, file.attributes]) {
        expect(held['data'], [1, 2]);
        expect(held['data'], isA<Uint8List>());
        expect(held['meta'], {
          'tags': ['a'],
        });
      }
      expect(file.getDirty(), isEmpty);
      data[0] = 1;
      tags.removeLast();
    }
  });

  test('a row read with a query, edited after', () async {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE files (id INTEGER PRIMARY KEY, data BLOB)',
    );
    await db.table('files').insert({
      'id': 1,
      'data': Uint8List.fromList([1, 2]),
    });
    final row = (await db.table('files').first())!;
    final file = _File.d.hydrate(row, db: db);
    (row['data']! as Uint8List)[0] = 9;
    file['data'] = row['data'];
    await file.save();
    expect(await db.table('files').value<Uint8List>('data'), [9, 2]);
  });
}
