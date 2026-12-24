import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The pivot of a relation with a `relatedKey` holds that column of the
/// related model, not its primary key: models given to the pivot methods
/// are written, found and removed by it.
final class Reader extends Model {
  static final ModelDefinition<Reader> definition = ModelDefinition<Reader>(
    table: 'readers',
    factory: Reader.new,
    guarded: [],
    timestamps: false,
    relations: {
      'books': () => BelongsToMany<Book>(
        () => Book.definition,
        pivotTable: 'loans',
        foreignPivotKey: 'reader_id',
        relatedPivotKey: 'isbn',
        relatedKey: 'isbn',
        withPivot: ['days'],
      ),
      'marked': () => MorphToMany<Book>(
        () => Book.definition,
        morphName: 'marker',
        pivotTable: 'marks',
        relatedPivotKey: 'isbn',
        relatedKey: 'isbn',
      ),
    },
  );

  @override
  ModelDefinition<Reader> get modelDefinition => definition;
}

final class Book extends Model {
  static final ModelDefinition<Book> definition = ModelDefinition<Book>(
    table: 'books',
    factory: Book.new,
    guarded: [],
    timestamps: false,
  );

  @override
  ModelDefinition<Book> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  late Reader reader;
  late Book red;
  late Book blue;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement('CREATE TABLE readers (id INTEGER PRIMARY KEY)');
    await db.statement(
      'CREATE TABLE books (id INTEGER PRIMARY KEY, isbn INTEGER)',
    );
    await db.statement(
      'CREATE TABLE loans (reader_id INTEGER, isbn INTEGER, days INTEGER)',
    );
    await db.statement(
      'CREATE TABLE marks (marker_id INTEGER, marker_type TEXT, isbn INTEGER)',
    );
    reader = await Reader.definition.query(db: db).create({'id': 1});
    // The key of each is the isbn of the other.
    red = await Book.definition.query(db: db).create({'id': 7, 'isbn': 9});
    blue = await Book.definition.query(db: db).create({'id': 9, 'isbn': 7});
  });
  tearDown(() => db.closeAll());

  Future<Object?> loans() => db.table('loans').orderBy('isbn').pluck('isbn');

  test('attach writes it, of one model and of a list', () async {
    await reader.attach('books', red);
    expect(await loans(), [9]);
    expect((await reader.relatedQuery<Book>('books').firstOrFail()).key, 7);
    await reader.attach('books', [blue, 11]);
    expect(await loans(), [7, 9, 11]);
  });

  test('detach removes the row of the model given', () async {
    await reader.attach('books', [9, 7]);
    expect(await reader.detach('books', red), 1);
    expect(await loans(), [7]);
    expect(await reader.detach('books', [blue]), 1);
    expect(await loans(), isEmpty);
  });

  test('sync and syncWithoutDetaching compare by it', () async {
    await reader.attach('books', red);
    expect(await reader.sync('books', [red]), {
      'attached': isEmpty,
      'detached': isEmpty,
      'updated': isEmpty,
    });
    expect((await reader.syncWithoutDetaching('books', [blue]))['attached'], [
      7,
    ]);
    expect((await reader.sync('books', blue))['detached'], [9]);
    expect(await loans(), [7]);
  });

  test('toggle does', () async {
    expect(await reader.toggle('books', red), {
      'attached': [9],
      'detached': isEmpty,
    });
    expect(await reader.toggle('books', [red, blue]), {
      'attached': [7],
      'detached': [9],
    });
  });

  test('updateExistingPivot takes a model, and a key as before', () async {
    await reader.attach('books', [9, 7], pivot: {'days': 1});
    expect(await reader.updateExistingPivot('books', red, {'days': 5}), 1);
    expect(await reader.updateExistingPivot('books', 7, {'days': 3}), 1);
    expect(await db.table('loans').orderBy('isbn').pluck('days'), [3, 5]);
  });

  test('so does a polymorphic pivot', () async {
    await reader.attach('marked', red);
    expect(await db.table('marks').pluck('isbn'), [9]);
    expect(await reader.detach('marked', blue), 0);
    expect(await reader.detach('marked', red), 1);
  });

  test('a model read without that column is refused', () async {
    await reader.attach('books', [9, 7]);
    final partial = await Book.definition.query(db: db).select([
      'id',
    ]).firstOrFail();
    final refuses = throwsA(
      isA<MissingAttributeException>().having(
        (e) => (e.attribute, e.table),
        'column',
        ('isbn', 'books'),
      ),
    );
    await expectLater(reader.attach('books', partial), refuses);
    await expectLater(reader.detach('books', [partial]), refuses);
    await expectLater(reader.sync('books', [partial]), refuses);
    await expectLater(reader.toggle('books', partial), refuses);
    await expectLater(
      reader.updateExistingPivot('books', partial, {'days': 1}),
      refuses,
    );
    expect(await loans(), [7, 9]);
  });
}
