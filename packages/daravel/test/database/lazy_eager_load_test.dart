import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `lazy()` loads the relations of the rows of a page together, as `chunk`
/// does and as Laravel does, and not once for each row.
final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    guarded: [],
    timestamps: false,
    relations: {
      'books': () =>
          HasMany<Book>(() => Book.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<Author> get modelDefinition => definition;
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

/// A book that never comes without its author.
final class SignedBook extends Model {
  static final ModelDefinition<SignedBook> definition =
      ModelDefinition<SignedBook>(
        table: 'books',
        factory: SignedBook.new,
        guarded: [],
        timestamps: false,
        relations: {
          'author': () => BelongsTo<Author>(() => Author.definition),
          'siblings': () => HasMany<Book>(
            () => Book.definition,
            foreignKey: 'author_id',
            localKey: 'author_id',
          ),
        },
        globalScopes: [
          (query) => query.with_(['author']).withExists('siblings'),
        ],
      );

  @override
  ModelDefinition<SignedBook> get modelDefinition => definition;
}

final class Signer extends Model {
  static final ModelDefinition<Signer> definition = ModelDefinition<Signer>(
    table: 'authors',
    factory: Signer.new,
    guarded: [],
    timestamps: false,
    relations: {
      'books': () => HasMany<SignedBook>(
        () => SignedBook.definition,
        foreignKey: 'author_id',
      ),
    },
  );

  @override
  ModelDefinition<Signer> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  late List<String> queries;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement('CREATE TABLE authors (id INTEGER PRIMARY KEY)');
    await db.statement(
      'CREATE TABLE books (id INTEGER PRIMARY KEY, author_id INTEGER)',
    );
    await db.table('authors').insert([
      for (var id = 1; id <= 25; id++) {'id': id},
    ]);
    await db.table('books').insert([
      for (var id = 1; id <= 50; id++) {'id': id, 'author_id': (id + 1) ~/ 2},
    ]);
    queries = [];
    db.listen((query) => queries.add(query.sql));
  });
  tearDown(() => db.closeAll());

  test('the relations of a page are loaded with one query', () async {
    final seen = <Object?, List<Object?>>{};
    final authors = Author.definition
        .query(db: db)
        .with_(['books'])
        .orderBy('id');
    await for (final author in authors.lazy(10)) {
      seen[author.key] = [
        for (final book in author.relations['books']! as List<Book>) book.key,
      ];
    }
    expect(seen, {
      for (var id = 1; id <= 25; id++) id: [id * 2 - 1, id * 2],
    });
    expect(queries.where((sql) => sql.contains('books')), hasLength(3));
    expect(queries, hasLength(6));
  });

  test('a page that nobody reads on to is not read', () async {
    final authors = Author.definition
        .query(db: db)
        .with_(['books'])
        .orderBy('id');
    final first = await authors.lazy(10).take(10).toList();
    expect(first.map((author) => author.key), [
      for (var id = 1; id <= 10; id++) id,
    ]);
    expect(queries, hasLength(2));
  });

  test('what a global scope of the related model loads comes along', () async {
    final signer = await Signer.definition.query(db: db).findOrFail(3);
    await signer.load('books');
    final books = signer.relations['books']! as List<SignedBook>;
    expect(books.map((book) => book.key), [5, 6]);
    for (final book in books) {
      expect((book.relations['author']! as Author).key, 3);
      expect(book.attributes['siblings_exists'], isTrue);
    }
  });

  test(
    'a relation goes by the key set on the model, not by the one read',
    () async {
      final books = await SignedBook.definition
          .query(db: db)
          .whereIn('id', [1, 3])
          .orderBy('id')
          .get();
      books.first.setAttr('author_id', 9);
      await SignedBook.definition.eagerLoad(books, 'author', db: db);
      expect(
        [for (final book in books) (book.relations['author']! as Author).key],
        [9, 2],
      );

      final author = await Author.definition.query(db: db).findOrFail(1);
      author.setAttr('id', 4);
      await Author.definition.eagerLoad([author], 'books', db: db);
      expect((author.relations['books']! as List<Book>).map((b) => b.key), [
        7,
        8,
      ]);
    },
  );

  test(
    'a relation that is not there fails in the future of the load',
    () async {
      final author = await Author.definition.query(db: db).findOrFail(1);
      for (final wanted in ['pens', 'pens.nibs']) {
        late final Future<void> load;
        expect(
          () => load = Author.definition.eagerLoad([author], wanted, db: db),
          returnsNormally,
        );
        await expectLater(load, throwsStateError);
      }
    },
  );
}
