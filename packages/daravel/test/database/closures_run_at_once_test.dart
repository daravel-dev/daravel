import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// What a scope of [Writer] does in a test; null for nothing.
Object? Function(Object? query)? _local, _global, _named;

final class Writer extends Model {
  static final ModelDefinition<Writer> definition = ModelDefinition<Writer>(
    table: 'writers',
    factory: Writer.new,
    timestamps: false,
    scopes: {'local': (query, _) => _local?.call(query)},
    globalScopes: [(query) => _global?.call(query)],
    namedGlobalScopes: {'named': (query) => _named?.call(query)},
    relations: {
      'articles': () =>
          HasMany<Article>(() => Article.definition, foreignKey: 'writer_id'),
      'notes': () =>
          MorphMany<Note>(() => Note.definition, morphName: 'notable'),
      'groups': () => BelongsToMany<Article>(
        () => Article.definition,
        pivotTable: 'article_writer',
        foreignPivotKey: 'writer_id',
        relatedPivotKey: 'article_id',
      ),
      'articleNotes': () => HasManyThrough<Note>(
        () => Note.definition,
        through: () => Article.definition,
        firstKey: 'writer_id',
        secondKey: 'notable_id',
      ),
    },
  );

  @override
  ModelDefinition<Writer> get modelDefinition => definition;
}

final class Article extends Model {
  static final ModelDefinition<Article> definition = ModelDefinition<Article>(
    table: 'articles',
    factory: Article.new,
    timestamps: false,
    relations: {
      'writer': () =>
          BelongsTo<Writer>(() => Writer.definition, foreignKey: 'writer_id'),
    },
  );

  @override
  ModelDefinition<Article> get modelDefinition => definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    timestamps: false,
    relations: {
      'notable': () => MorphTo(
        morphName: 'notable',
        types: [() => Writer.definition, () => Article.definition],
      ),
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => definition;
}

/// A closure of one parameter: of any type a place gives it.
typedef _Closure = Object? Function(Object? given);

/// Each place that runs a closure at once, called with [_Closure].
final Map<
  String,
  FutureOr<Object?> Function(DatabaseManager db, _Closure closure)
>
_places = {
  'where': (db, c) => db.table('writers').where(c).get(),
  'orWhere': (db, c) => db.table('writers').orWhere(c).get(),
  'whereNested': (db, c) => db.table('writers').whereNested(c).get(),
  'whereNot': (db, c) => db.table('writers').whereNot(c).get(),
  'orWhereNot': (db, c) => db.table('writers').orWhereNot(c).get(),
  'when': (db, c) => db.table('writers').when(true, c).get(),
  'when, otherwise': (db, c) =>
      db.table('writers').when(false, (_) {}, c).get(),
  'unless': (db, c) => db.table('writers').unless(false, c).get(),
  'tap': (db, c) => db.table('writers').tap(c).get(),
  'join': (db, c) => db.table('writers').join('articles', c).get(),
  'leftJoin': (db, c) => db.table('writers').leftJoin('articles', c).get(),
  'rightJoin': (db, c) => db.table('writers').rightJoin('articles', c).get(),
  'delete with where': (db, c) => db.table('writers').where(c).delete(),
  'model where': (db, c) => _writers(db).where(c).get(),
  'model orWhere': (db, c) => _writers(db).orWhere(c).get(),
  'model whereNested': (db, c) => _writers(db).whereNested(c).get(),
  'model whereNot': (db, c) => _writers(db).whereNot(c).get(),
  'model orWhereNot': (db, c) => _writers(db).orWhereNot(c).get(),
  'model when': (db, c) => _writers(db).when(true, c).get(),
  'model when, otherwise': (db, c) => _writers(db).when(false, (_) {}, c).get(),
  'model tap': (db, c) => _writers(db).tap(c).get(),
  'model join': (db, c) => _writers(db).join('articles', c).get(),
  'whereHas': (db, c) => _writers(db).whereHas('articles', c).get(),
  'orWhereHas': (db, c) => _writers(db).orWhereHas('articles', c).get(),
  'whereHas, nested': (db, c) =>
      _writers(db).whereHas('articles.writer', c).get(),
  'whereHas of a MorphTo': (db, c) => _notes(db).whereHas('notable', c).get(),
  'whereDoesntHave': (db, c) =>
      _writers(db).whereDoesntHave('articles', c).get(),
  'orWhereDoesntHave': (db, c) =>
      _writers(db).orWhereDoesntHave('articles', c).get(),
  'whereHasMorph': (db, c) =>
      _notes(db)
          .whereHasMorph('notable', [Writer.definition], (q, _) => c(q))
          .get(),
  'whereDoesntHaveMorph': (db, c) =>
      _notes(db)
          .whereDoesntHaveMorph('notable', [Writer.definition], (q, _) => c(q))
          .get(),
  'withWhereHas': (db, c) => _writers(db).withWhereHas('articles', c).get(),
  'withCount': (db, c) => _writers(db).withCount({'articles': c}).get(),
  'withSum': (db, c) => _writers(db).withSum({'articles': c}, 'id').get(),
  'withExists': (db, c) => _writers(db).withExists({'articles': c}).get(),
  'with_': (db, c) => _writers(db).with_({'articles': c}).get(),
  'with_, columns': (db, c) => _writers(db).with_({'articles:id': c}).get(),
  'with_, nested': (db, c) => _writers(db).with_({'articles.writer': c}).get(),
  'scope': (db, c) {
    _local = c;
    return _writers(db).scope('local').get();
  },
  'global scope': (db, c) {
    _global = c;
    return _writers(db).get();
  },
  'global scope of a delete': (db, c) {
    _global = c;
    return _writers(db).where('id', 1).delete();
  },
  'named global scope': (db, c) {
    _named = c;
    return _writers(db).get();
  },
  'Schema.create': (db, c) async =>
      SchemaBuilder(await db.executor()).create('fresh', c),
  'Schema.table': (db, c) async =>
      SchemaBuilder(await db.executor()).table('writers', c),
};

/// Eager loads whose closure does not say that it is async: it is found out
/// when it runs, after the statement of the parents.
final Map<
  String,
  FutureOr<Object?> Function(DatabaseManager db, _Closure closure)
>
_eager = {
  'HasMany': (db, c) => _load(_writers(db), 'articles', c),
  'HasMany, columns': (db, c) => _load(_writers(db), 'articles:id', c),
  'HasMany, with a nested one': (db, c) => _writers(db).with_({
    'articles': (ModelQuery<Model> q) => c(q),
    'articles.writer': null,
  }).get(),
  'BelongsTo': (db, c) => _load(Article.definition.query(db: db), 'writer', c),
  'BelongsToMany': (db, c) => _load(_writers(db), 'groups', c),
  'HasManyThrough': (db, c) => _load(_writers(db), 'articleNotes', c),
  'MorphMany': (db, c) => _load(_writers(db), 'notes', c),
  'MorphTo': (db, c) => _load(_notes(db), 'notable', c),
};

Future<Object?> _load(ModelQuery<Model> query, String name, _Closure closure) =>
    query.with_({name: (ModelQuery<Model> q) => closure(q)}).get();

ModelQuery<Writer> _writers(DatabaseManager db) =>
    Writer.definition.query(db: db);

ModelQuery<Note> _notes(DatabaseManager db) => Note.definition.query(db: db);

final Matcher _refusal = isA<ArgumentError>().having(
  (e) => '$e',
  'message',
  allOf(contains('async'), contains('Get the value before')),
);

final Matcher _refused = throwsA(_refusal);

/// A closure that builds a query or a table is run and not waited for, so
/// one that gives a Future is refused: what it adds after its first `await`
/// would be missing.
void main() {
  late DatabaseManager db;
  late List<String> sent;

  setUp(() async {
    _local = _global = _named = null;
    db = sqliteInMemory();
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    await schema.create('writers', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('articles', (t) {
      t.id();
      t.integer('writer_id');
    });
    await schema.create('article_writer', (t) {
      t.integer('writer_id');
      t.integer('article_id');
    });
    await schema.create('notes', (t) {
      t.id();
      t.string('notable_type');
      t.integer('notable_id');
    });
    await db.table('writers').insert({'id': 1, 'name': 'ana'});
    await db.table('articles').insert({'id': 1, 'writer_id': 1});
    await db.table('article_writer').insert({'writer_id': 1, 'article_id': 1});
    await db.table('notes').insert({
      'id': 1,
      'notable_type': Relation.morphClassOf(Writer.definition),
      'notable_id': 1,
    });
    sent = [];
    addTearDown(db.listen((event) => sent.add(event.sql)));
  });

  /// Runs [place] with [closure]; the errors nobody handled.
  Future<List<Object>> refuse(
    FutureOr<Object?> Function(DatabaseManager db, _Closure closure) place,
    _Closure closure,
  ) async {
    final unhandled = <Object>[];
    final done = Completer<Object?>();
    unawaited(
      runZonedGuarded(() async {
        Object? thrown;
        try {
          await place(db, closure);
        } catch (error) {
          thrown = error;
        }
        // What the closure does once it is refused.
        await Future<void>.delayed(const Duration(milliseconds: 5));
        done.complete(thrown);
      }, (error, _) => unhandled.add(error)),
    );
    // Out of the zone, which an error does not leave.
    expect(await done.future, _refusal);
    return unhandled;
  }

  for (final MapEntry(key: name, value: place) in _places.entries) {
    group(name, () {
      test('refuses a closure that awaits, before a statement', () async {
        await refuse(place, (_) async => await Future<void>.value());
        expect(sent, isEmpty);
      });

      test('refuses an async closure without an await', () async {
        await refuse(place, (_) async => null);
        expect(sent, isEmpty);
      });

      test('handles the error of a closure it has refused', () async {
        expect(
          await refuse(place, (_) async {
            await Future<void>.delayed(Duration.zero);
            throw const FormatException('later');
          }),
          isEmpty,
        );
      });

      test('passes on the error of the closure itself', () async {
        const error = FormatException('own');
        await expectLater(
          () async => await place(db, (_) => throw error),
          throwsA(same(error)),
        );
        // An eager load runs its closure once it has the parents.
        if (!name.startsWith('with_')) {
          expect(sent, isEmpty);
        }
      });
    });
  }

  for (final MapEntry(key: name, value: place) in _eager.entries) {
    test('an eager load of $name refuses a Future', () async {
      expect(
        await refuse(place, (_) async {
          await Future<void>.delayed(Duration.zero);
          throw const FormatException('later');
        }),
        isEmpty,
      );
      expect(sent, hasLength(1), reason: 'only the parents: $sent');
    });
  }

  test('a function declared void and async is refused too', () async {
    // ignore: avoid_void_async
    void active(QueryBuilder query) async {
      await Future<void>.value();
      query.where('name', 'ana');
    }

    expect(() => db.table('writers').where(active), _refused);
    expect(() => db.table('writers').tap(active), _refused);
  });

  test('a closure that gives the Future of a query is refused', () async {
    expect(() => db.table('writers').tap((q) => q.count()), _refused);
  });

  test('a refused scope leaves the conditions of the query', () async {
    _local = (_) async => null;
    final query = _writers(db).where('name', 'ana');
    expect(() => query.scope('local'), _refused);
    expect(query.toSql(), contains('"name" = ?'));
  });

  test('the closures of the unique and exists rules', () async {
    final container = Container()..instance<DatabaseManager>(db);
    for (final rule in <Rule>[
      Rules.unique('writers', 'name').where((_) async => null),
      Rules.exists('writers', 'name').where((_) async => null),
    ]) {
      await expectLater(
        () => Validator(
          {'name': 'ana'},
          {
            'name': [rule],
          },
          container: container,
        ).run(),
        _refused,
      );
    }
    expect(sent, isEmpty);
  });

  test('closures without a Future run as before', () async {
    expect(
      await _writers(db)
          .where((QueryBuilder q) => q.where('name', 'ana').orWhere('id', 9))
          .when(true, (q) => q.where('id', 1))
          .whereHas('articles', (q) => q.where('id', 1))
          .with_({'articles': (ModelQuery<Model> q) => q.where('id', 1)})
          .get(),
      hasLength(1),
    );
  });
}
