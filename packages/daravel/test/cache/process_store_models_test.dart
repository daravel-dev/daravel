import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Models in the `process` store of a server with several isolates. A model
/// loaded by a query knows the [DatabaseManager] it came through, which
/// holds what cannot cross isolates (sockets, timers, native handles): the
/// model must cross without it, and use the manager of the isolate that
/// reads it.
final class _Author extends Model {
  static final ModelDefinition<_Author> definition = ModelDefinition<_Author>(
    table: 'authors',
    factory: _Author.new,
    timestamps: false,
    fillable: const ['name'],
    observers: const [_Saving()],
    relations: {
      'posts': () =>
          HasMany<_Post>(() => _Post.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<_Author> get modelDefinition => definition;
}

/// Records the names of the authors about to be saved.
final class _Saving extends ModelObserver<_Author> {
  const _Saving();

  static final List<Object?> names = [];

  @override
  bool saving(_Author author) {
    names.add(author['name']);
    return true;
  }
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'posts',
    factory: _Post.new,
    timestamps: false,
    fillable: const ['title', 'author_id'],
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

/// Runs [body] in an application of its own, on a SQLite database in memory
/// with the author [name] and two posts.
Future<T> _application<T>(
  String name,
  Future<T> Function(DatabaseManager db) body,
) async {
  final base = Directory.systemTemp.createTempSync('daravel_cached_models');
  final app = Application.configure(basePath: base.path)
      .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
      .withLogLevel(LogLevel.critical)
      .create();
  await app.boot();
  try {
    return await app.run(() async {
      final db = Container.current.make<DatabaseManager>();
      await _seed(db, name);
      return body(db);
    });
  } finally {
    await app.shutdown();
    await deleteTempDirectory(base);
  }
}

Future<void> _seed(DatabaseManager db, String name) async {
  await db.statement(
    'CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT)',
  );
  await db.statement(
    'CREATE TABLE posts '
    '(id INTEGER PRIMARY KEY, title TEXT, author_id INTEGER)',
  );
  await db.table('authors').insert({'id': 1, 'name': name});
  await db.table('posts').insert({'id': 1, 'title': 'one', 'author_id': 1});
  await db.table('posts').insert({'id': 2, 'title': 'two', 'author_id': 1});
}

/// Another isolate of the server, with a database of its own (author
/// `reader`): what it reads of the cache, and what the models do there.
Future<List<Object?>> _readElsewhere(SendPort port) => Isolate.run(() async {
  final channel = RemoteCoordinatorChannel(port);
  try {
    final cache = CacheRepository(ProcessStore(channel));
    return await _application('reader', (db) async {
      final author = (await cache.get<_Author>('first'))!;
      final all = (await cache.get<ModelCollection<_Author>>('all'))!;
      final fresh = (await author.fresh())!;
      author['name'] = 'saved';
      await author.save();
      return [
        all.length,
        identical(author.database, db),
        all.first.relationLoaded('posts'),
        fresh.getAttr<String>('name'),
        await db.table('authors').value<String>('name'),
      ];
    });
  } finally {
    channel.close();
  }
});

void main() {
  late Coordinator coordinator;

  setUp(() => coordinator = createStandardCoordinator());
  tearDown(() => coordinator.close());

  test('models of a query are cached by one isolate and read by another, '
      'which uses its own database', () async {
    final port = coordinator.listen();
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    final cache = CacheRepository(ProcessStore(channel));
    const ttl = Duration(minutes: 1);
    await _application('writer', (db) async {
      await cache.put('first', await _Author.definition.query().first());
      final all = await cache.remember(
        'all',
        ttl,
        () => _Author.definition.query().with_(['posts']).get(),
      );
      // The one that was cached keeps its manager here.
      expect(all.first.database, same(db));
      await cache.put('page', await _Author.definition.query().paginate());
      await cache.put('new', await _Author.definition.query().firstOrNew({}));
    });
    expect(await _readElsewhere(port), [1, true, true, 'reader', 'saved']);
  });

  test('a model cached inside withoutEvents fires its events again when it '
      'is read', () async {
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    final cache = CacheRepository(ProcessStore(channel));
    await _application('observed', (_) async {
      final saving = _Saving.names..clear();
      final author = await _Author.definition.query().firstOrFail();
      await author.withoutEvents(() async {
        await cache.put('quiet', author);
        author['name'] = 'quiet';
        await author.save();
      });
      expect(saving, isEmpty);
      final copy = (await cache.get<_Author>('quiet'))!..['name'] = 'loud';
      await copy.save();
      expect(saving, ['loud']);
      author['name'] = 'again';
      await author.save();
      expect(saving, ['loud', 'again']);
    });
  });

  test('a model keeps the manager it was loaded through', () async {
    await _application('container', (db) async {
      final other = db.forConnection(
        'other',
        db.config.connections.values.first,
      );
      addTearDown(other.closeAll);
      await _seed(other, 'other');
      final author = await _Author.definition.query(db: other).firstOrFail();
      expect(author.database, same(other));
      expect(author.replicate().database, same(other));
      author.attachDatabase(null);
      expect(author.database, isNot(same(other)));
    });
  });
}
