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
      'edited': () => BelongsToMany<Book>(
        () => Book.definition,
        pivotTable: 'book_editor',
        foreignPivotKey: 'author_id',
        relatedPivotKey: 'book_id',
      ),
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

/// A book whose class gives a column another name.
final class RenamedBook extends Model {
  static final ModelDefinition<RenamedBook> definition =
      ModelDefinition<RenamedBook>(
        table: 'books',
        factory: RenamedBook.new,
        timestamps: false,
        relations: {
          'author': () => BelongsTo<Author>(
            () => Author.definition,
            foreignKey: 'writer_id',
          ),
          'siblings': () => HasMany<Book>(
            () => Book.definition,
            foreignKey: 'author_id',
            localKey: 'writer_id',
          ),
        },
      );

  @override
  ModelDefinition<RenamedBook> get modelDefinition => definition;

  @override
  Map<String, Object?> get attributes {
    final all = super.attributes;
    return {...all, 'writer_id': all['author_id']};
  }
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

/// Deleted softly, and hidden by a scope from the third on.
final class Seller extends Model {
  static final ModelDefinition<Seller> definition = ModelDefinition<Seller>(
    table: 'authors',
    factory: Seller.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    relations: {
      'books': () =>
          HasMany<Book>(() => Book.definition, foreignKey: 'author_id'),
    },
    globalScopes: [(query) => query.where('id', '<', 3)],
  );

  @override
  ModelDefinition<Seller> get modelDefinition => definition;
}

final class SoldBook extends Model {
  static final ModelDefinition<SoldBook> definition = ModelDefinition<SoldBook>(
    table: 'books',
    factory: SoldBook.new,
    guarded: [],
    timestamps: false,
    relations: {
      'seller': () =>
          BelongsTo<Seller>(() => Seller.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<SoldBook> get modelDefinition => definition;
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

  test('a relation goes by what the class says its attributes are', () async {
    final book = await RenamedBook.definition.query(db: db).findOrFail(1);
    for (final name in ['author', 'siblings']) {
      await RenamedBook.definition.eagerLoad([book], name, db: db);
    }
    final id = book.attributes['author_id'];
    expect((book.relations['author'] as Author?)?.key, id);
    expect(
      (book.relations['siblings']! as List<Book>).map((b) => b.key),
      contains(1),
    );
  });

  test('a relation over a pivot table goes by the key that the model has now, '
      'saved or not', () async {
    await db.statement(
      'CREATE TABLE book_editor (author_id INTEGER, book_id INTEGER)',
    );
    await db.table('book_editor').insert([
      {'author_id': 1, 'book_id': 10},
      {'author_id': 2, 'book_id': 20},
    ]);
    final author = await Author.definition.query(db: db).findOrFail(1);
    author['id'] = 2;
    await Author.definition.eagerLoad([author], 'edited', db: db);
    expect((author.relations['edited']! as List<Book>).map((b) => b.key), [20]);
  });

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

  test('the query of a load has each scope once, and the one a constraint '
      'was given has none of them in it', () async {
    await db.statement('ALTER TABLE authors ADD deleted_at TEXT');
    await db.table('authors').where('id', 2).update({'deleted_at': '2026'});
    final books = await SoldBook.definition
        .query(db: db)
        .whereIn('id', [1, 3, 5])
        .orderBy('id')
        .get();

    queries.clear();
    await SoldBook.definition.eagerLoad(books, 'seller', db: db);
    final own = queries.single;
    expect('deleted_at'.allMatches(own), hasLength(1), reason: own);
    expect('<'.allMatches(own), hasLength(1), reason: own);
    List<Object?> sellers() => [
      for (final book in books) (book.relations['seller'] as Seller?)?.key,
    ];
    expect(sellers(), [1, null, null]);

    for (final behind in [
      <String>[],
      ['seller.books'],
    ]) {
      late ModelQuery<Model> given;
      queries.clear();
      await SoldBook.definition.eagerLoad(books, {
        'seller': (ModelQuery<Model> query) {
          given = query;
        },
        for (final name in behind) name: null,
      }, db: db);
      expect(queries.first, own);
      expect(queries, hasLength(1 + behind.length));
      expect(sellers(), [1, null, null]);
      expect(
        given.builder.toSql(),
        'SELECT * FROM "authors" WHERE "id" IN (?, ?, ?)',
      );
      expect((await given.get()).map((seller) => seller.key), [1]);
    }
  });
}
