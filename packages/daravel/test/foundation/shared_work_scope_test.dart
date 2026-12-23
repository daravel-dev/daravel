import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_values.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class Visitor {
  Visitor(this.name);
  final String name;
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    timestamps: false,
    relations: {
      'notes': () =>
          HasMany<Note>(() => Note.definition, foreignKey: 'post_id'),
    },
  );
  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    timestamps: false,
  );
  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

/// Work that one request starts and others wait for: the request that
/// started it may end first, and what ended with it (its scope, its
/// transaction) must not become the error of the others.
void main() {
  late Application app;
  late Directory dir;
  late DatabaseManager manager;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_shared_work');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_DEBUG': 'true',
          'DB_DATABASE': p.join(dir.path, 'a.sqlite'),
        })
        .withLogLevel(LogLevel.critical)
        .withBindings((c) => c.scoped((c) => Visitor(c.currentScope!.name)))
        .create();
    await app.boot();
    manager = app.container.make<DatabaseManager>();
    await app.run(() async {
      await DB.statement('create table posts (id integer primary key)');
      await DB.statement(
        'create table notes (id integer primary key, post_id integer)',
      );
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// [body] as a request; what it leaves behind may fail unseen.
  Future<R> request<R>(String name, FutureOr<R> Function() body) =>
      app.container.runScoped(name, (_) => body(), onUncaughtError: (_, _) {});

  /// What [body] gives, or its error, as text: an error does not leave the
  /// error zone of a request.
  Future<String> outcome(String name, Future<Object?> Function() body) =>
      request(name, () async {
        try {
          return '${await body()}';
        } on Object catch (error) {
          return '$error';
        }
      }).timeout(const Duration(seconds: 5));

  group('Cache.remember', () {
    test('does not fail a request with the end of another one', () async {
      final gate = Completer<void>();
      final cache = CacheRepository(MemoryStore());
      var computed = 0;
      Future<String> load() => cache.remember('k', null, () async {
        computed++;
        await gate.future;
        return App.make<Visitor>().name;
      });

      await request('A', () => load().ignore());
      final others = [
        for (final name in ['B', 'C', 'D']) outcome(name, load),
      ];
      await pumpEventQueue();
      gate.complete();
      // One of those that waited computes it, once, for all of them.
      expect(await Future.wait(others), everyElement('B'));
      expect(computed, 2);
    });

    test('gives the error of the work itself to all of them', () async {
      final gate = Completer<void>();
      final cache = CacheRepository(MemoryStore());
      var computed = 0;
      Future<String> load() => cache.remember('k', null, () async {
        computed++;
        await gate.future;
        throw const FormatException('no such rate');
      });
      final all = [
        for (final name in ['A', 'B', 'C']) outcome(name, load),
      ];
      await pumpEventQueue();
      gate.complete();
      expect(await Future.wait(all), everyElement(contains('no such rate')));
      expect(computed, 1);
    });

    test('is not computed again for requests that are over too', () async {
      final gate = Completer<void>();
      final cache = CacheRepository(MemoryStore());
      var computed = 0;
      Future<String> load() => cache.remember('k', null, () async {
        computed++;
        await gate.future;
        throw const FormatException('no such rate');
      });
      for (final name in ['A', 'B', 'C']) {
        await request(name, () => load().ignore());
      }
      gate.complete();
      await pumpEventQueue();
      expect(computed, 1);
    });
  });

  group('the column types of a table', () {
    Future<Object?> read() async =>
        (await ColumnValueTypes.of(manager, null, 'posts', 'id')) != null;

    test('are read for others though the first request is over', () async {
      // A listener that keeps something of the request that runs the query.
      final stop = DB.listen((event) => Context.add('last', event.sql));
      addTearDown(stop);
      await manager.closeAll(); // The read waits for a new connection.
      await request('A', () => read().ignore());
      expect(await outcome('B', read), 'true');
    });

    test('are not shared by a transaction that is over', () async {
      final gate = Completer<void>();
      await request(
        'A',
        () => DB.transaction(() async {
          unawaited(gate.future.then((_) => read().ignore()));
        }),
      );
      final other = Completer<String>();
      unawaited(gate.future.then((_) => other.complete(outcome('B', read))));
      gate.complete();
      expect(await other.future, 'true');
    });
  });

  test(
    'the server version is read in no request, since all share it',
    () async {
      final scopes = <String?>[];
      final stop = DB.listen((event) {
        if (event.sql.contains('sqlite_version')) {
          scopes.add(Container.current.currentScope?.name);
        }
      });
      addTearDown(stop);
      await app.run(() async {
        await DB.table('posts').insert({'id': 1});
        await DB.table('notes').insert({'id': 1, 'post_id': 1});
      });
      await request('A', () async {
        final posts = await Post.definition.query().with_({
          'notes': (ModelQuery<Model> query) => query.limit(1),
        }).get();
        expect(posts, hasLength(1));
      });
      expect(scopes, [null]);
    },
  );

  test('a query left behind by a request runs with APP_DEBUG on', () async {
    final gate = Completer<void>();
    final left = Completer<String>();
    await request('A', () {
      unawaited(
        gate.future.then((_) async {
          try {
            left.complete('${await DB.table('posts').count()}');
          } on Object catch (error) {
            left.complete('$error');
          }
        }),
      );
    });
    gate.complete();
    expect(await left.future, '0');
  });
}
