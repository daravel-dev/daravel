import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_scout/daravel_scout.dart';
import 'package:test/test.dart';

final class Post extends Model with Searchable {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    timestamps: false,
    casts: const {'embedding': Cast.vector},
  );

  @override
  ModelDefinition<Post> get modelDefinition => definition;

  @override
  Map<String, Object?> toSearchableArray() => const {
    'id': null,
    'title': null,
    'body': null,
  };

  @override
  List<String> get searchUsingPrefix => const ['title'];

  @override
  String? get searchableEmbeddingColumn => 'embedding';

  @override
  Object? toSearchableEmbedding() => getAttr<String>('body');
}

/// Names its embedding column with the table, and counts it as searchable.
final class Qualified extends Model with Searchable {
  static final ModelDefinition<Qualified> definition =
      ModelDefinition<Qualified>(
        table: 'posts',
        factory: Qualified.new,
        timestamps: false,
        casts: const {'embedding': Cast.vector},
      );

  @override
  ModelDefinition<Qualified> get modelDefinition => definition;

  @override
  Map<String, Object?> toSearchableArray() => const {
    'title': null,
    'embedding': null,
  };

  @override
  String? get searchableEmbeddingColumn => 'posts.embedding';

  @override
  Object? toSearchableEmbedding() => const [7.25, 1.0];
}

final class Plain extends Model {
  static final ModelDefinition<Plain> definition = ModelDefinition<Plain>(
    table: 'posts',
    factory: Plain.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Plain> get modelDefinition => definition;
}

final class FullText extends Model with Searchable {
  static final ModelDefinition<FullText> definition = ModelDefinition<FullText>(
    table: 'posts',
    factory: FullText.new,
    timestamps: false,
  );

  @override
  ModelDefinition<FullText> get modelDefinition => definition;

  @override
  Map<String, Object?> toSearchableArray() => const {'body': null};

  @override
  List<String> get searchUsingFullText => const ['body'];
}

final class Kept extends Model with Searchable {
  static final ModelDefinition<Kept> definition = ModelDefinition<Kept>(
    table: 'posts',
    factory: Kept.new,
    timestamps: false,
    softDeletes: true,
  );

  @override
  ModelDefinition<Kept> get modelDefinition => definition;

  @override
  Map<String, Object?> toSearchableArray() => const {'title': null};
}

final class NoColumns extends Model with Searchable {
  static final ModelDefinition<NoColumns> definition =
      ModelDefinition<NoColumns>(
        table: 'posts',
        factory: NoColumns.new,
        timestamps: false,
      );

  @override
  ModelDefinition<NoColumns> get modelDefinition => definition;

  @override
  Map<String, Object?> toSearchableArray() => const {};
}

void main() {
  late Application app;

  setUp(() async {
    final base = Directory.systemTemp.createTempSync('daravel_scout');
    addTearDown(() => base.deleteSync(recursive: true));
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await DB.statement(
        'CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT, body TEXT, '
        'category TEXT, embedding TEXT)',
      );
      await DB.table('posts').insert([
        {'id': 1, 'title': 'Laravel tips', 'body': 'routes', 'category': 'a'},
        {
          'id': 2,
          'title': 'Dart tips',
          'body': 'about laravel',
          'category': 'b',
        },
        {'id': 3, 'title': 'Cooking', 'body': 'rice', 'category': 'a'},
        {'id': 12, 'title': 'Twelve', 'body': 'x', 'category': 'a'},
      ]);
    });
    Scout.embedder = null;
  });

  Future<List<Object?>> ids(ScoutBuilder<Post> search) =>
      app.run(() async => [for (final p in await search.get()) p.key]);

  test('LIKE on every column, newest key first', () async {
    expect(await ids(Scout.search(Post.definition, 'laravel')), [2, 1]);
  });

  test('a prefix column matches only at the start', () async {
    expect(await ids(Scout.search(Post.definition, 'tips')), isEmpty);
    expect(await ids(Scout.search(Post.definition, 'Dart')), [2]);
  });

  test('a numeric query also finds the key', () async {
    expect(await ids(Scout.search(Post.definition, '12')), [12]);
  });

  test('a non-numeric query skips LIKE on an autoInt primary key', () async {
    await app.run(() async {
      final (_, _, queries) = await DB.withQueryCount(
        () => Scout.search(Post.definition, 'laravel').get(),
      );
      expect(queries.single.sql, isNot(contains('"posts"."id" LIKE')));
    });
  });

  test('an empty query lists everything', () async {
    expect(await ids(Scout.search(Post.definition)), [12, 3, 2, 1]);
  });

  test('no searchable column: the query adds no condition', () async {
    // The text group is empty, and an empty group adds nothing, as
    // Laravel's addNestedWhereQuery (it used to be WHERE (), an error).
    final keys = await app.run(
      () async => [
        for (final p in await Scout.search(NoColumns.definition, 'x').get())
          p.key,
      ],
    );
    expect(keys, [12, 3, 2, 1]);
  });

  test('where, whereIn, whereNotIn, take and orderBy', () async {
    expect(
      await ids(Scout.search(Post.definition).where('category', 'a').take(2)),
      [12, 3],
    );
    expect(await ids(Scout.search(Post.definition).whereIn('id', [1, 3])), [
      3,
      1,
    ]);
    expect(await ids(Scout.search(Post.definition).whereNotIn('id', [12, 3])), [
      2,
      1,
    ]);
    expect(await ids(Scout.search(Post.definition).orderBy('title').take(2)), [
      3,
      2,
    ]);
  });

  test('constrain adds to the database query', () async {
    expect(
      await ids(
        Scout.search(
          Post.definition,
          'tips',
        ).constrain((q) => q.where('category', 'b')),
      ),
      isEmpty,
    );
  });

  test('constrain refuses an async closure: its filter would be lost', () {
    return expectLater(
      ids(
        Scout.search(Post.definition, 'tips').constrain((q) async {
          final category = await Future.value('b');
          q.where('category', category);
        }),
      ),
      throwsArgumentError,
    );
  });

  test('first, keys and paginate', () async {
    await app.run(() async {
      expect((await Scout.search(Post.definition, 'laravel').first())!.key, 2);
      expect(await Scout.search(Post.definition, 'laravel').keys(), [2, 1]);
      final page = await Scout.search(Post.definition).paginate(perPage: 3);
      expect(page.total, 4);
      expect([for (final p in page.items) p.key], [12, 3, 2]);
    });
  });

  test('first leaves the search as it was', () async {
    await app.run(() async {
      final search = Scout.search(Post.definition).take(3);
      final both = (search.first(), search.get());
      expect((await both.$1)!.key, 12);
      expect(await both.$2, hasLength(3));
      expect(await search.get(), hasLength(3));
      expect(await Scout.search(Post.definition).take(0).first(), isNull);
    });
  });

  test('full text needs a database that has it', () async {
    await app.run(() async {
      await expectLater(
        Scout.search(FullText.definition, 'rice').get(),
        throwsUnsupportedError,
      );
    });
  });

  test('semantic and hybrid ask for what they need', () async {
    expect(
      () => Scout.search(Post.definition).semantic(),
      throwsA(isA<ScoutException>()),
    );
    expect(
      () => Scout.search(Post.definition, 'x').hybrid(textWeight: 0),
      throwsA(isA<ScoutException>()),
    );
    await app.run(() async {
      await expectLater(
        Scout.search(Post.definition, 'x').semantic().get(),
        throwsUnsupportedError,
        reason: 'SQLite has no vector distance',
      );
    });
  });

  test('a weight that is no finite number is refused', () {
    final search = Scout.search(Post.definition, 'x');
    for (final weight in [double.nan, double.infinity]) {
      expect(
        () => search.hybrid(textWeight: weight),
        throwsA(isA<ScoutException>()),
      );
      expect(
        () => search.hybrid(semanticWeight: weight),
        throwsA(isA<ScoutException>()),
      );
    }
  });

  test('an embedding column named with its table is written, and is no '
      'text to search in', () async {
    await app.run(() async {
      final post = (await Qualified.definition.query().find(1))!;
      await Scout.makeSearchable([post]);

      expect(post.getAttr<Object?>('embedding'), [7.25, 1.0]);
      expect(post.attributes, isNot(contains('posts.embedding')));
      final row = await DB.table('posts').where('id', 1).first();
      expect(row!['embedding'], '[7.25,1.0]');
      expect(await Scout.search(Qualified.definition, '7.25').keys(), isEmpty);
    });
  });

  test('a model without Searchable is refused', () {
    expect(
      () => Scout.search(Plain.definition, 'x').get(),
      throwsArgumentError,
    );
  });

  test('fuse ranks by weighted reciprocal rank, ties by key', () {
    Post post(int id) => Post()..forceFill({'id': id});
    final a = post(1), b = post(2), c = post(3);
    expect(
      [
        for (final p in Scout.fuse([a, b], [b, c])) p.key,
      ],
      [2, 1, 3],
      reason: 'b is in both; a and c tie, and 1 sorts before 3',
    );
    expect(
      [
        for (final p in Scout.fuse(
          [a, b],
          [b, c],
          textWeight: 1,
          semanticWeight: 3,
        ))
          p.key,
      ],
      [2, 3, 1],
    );
  });

  test('makeSearchable writes a model whose key was changed and not saved '
      'to the row it was read as', () async {
    Scout.embedder = (texts) async => [
      for (final t in texts) [t.length.toDouble(), 1.0],
    ];
    await app.run(() async {
      final first = (await Post.definition.query().find(1))!;
      first.setAttr('id', 2);
      await Scout.makeSearchable([first]);
      final written = await DB.table('posts').where('id', 1).first();
      final other = await DB.table('posts').where('id', 2).first();
      expect(written!['embedding'], isNotNull);
      expect(other!['embedding'], isNull);
    });
  });

  test('soft deleted models are found when the query takes them', () async {
    await app.run(() async {
      await DB.statement('ALTER TABLE posts ADD COLUMN deleted_at TEXT');
      await (await Kept.definition.query().findOrFail(1)).delete();
      ScoutBuilder<Kept> search() => Scout.search(Kept.definition, 'tips');
      expect(await search().keys(), [2]);
      expect(await search().constrain((q) => q.withTrashed()).keys(), [2, 1]);
      expect(await search().constrain((q) => q.onlyTrashed()).keys(), [1]);
    });
  });

  test('makeSearchable fills the vectors of a table in chunks', () async {
    await app.run(() async {
      Scout.embedder = (texts) async => [
        for (final text in texts) [text.length.toDouble(), 1],
      ];
      await Post.definition.query().chunkById(3, Scout.makeSearchable);
      final empty = DB.table('posts').whereNull('embedding');
      expect(await empty.count(), 0);
    });
  });

  test('makeSearchable writes the vectors', () async {
    Scout.embedder = (texts) async => [
      for (final t in texts) [t.length.toDouble(), 1.0],
    ];
    await app.run(() async {
      final posts = await Post.definition.query().get();
      await Scout.makeSearchable(posts);
      final row = await DB.table('posts').where('id', 3).first();
      expect(row!['embedding'], '[4.0,1.0]');
    });
  });

  for (final (many, vectors) in const [('more', 5), ('fewer', 3)]) {
    test('an embedder that gives $many vectors than texts writes '
        'none', () async {
      // As one that cuts a long text into pieces, or leaves out what it has
      // seen before: nobody can say whose vector is whose.
      Scout.embedder = (_) async => List.filled(vectors, [1.0, 2.0]);
      await app.run(() async {
        final posts = await Post.definition.query().get();
        await expectLater(
          Scout.makeSearchable(posts),
          throwsA(
            isA<ScoutException>().having(
              (e) => e.message,
              'message',
              contains('$vectors vectors for 4 texts'),
            ),
          ),
        );
        expect(await DB.table('posts').whereNotNull('embedding').count(), 0);
      });
    });
  }
}
