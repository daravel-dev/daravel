import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Callers that miss a key together wait for one computation. What each of
/// them gets is its own to change, as what a later read gives: a list one
/// request adds to must not be the list another one answers with. A store
/// that hands out the object it keeps (`memory`) does so here too.
void main() {
  const minute = Duration(minutes: 1);
  const window = (Duration(minutes: 1), Duration(minutes: 10));

  late Directory dir;
  late Coordinator coordinator;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_shared_value');
    coordinator = createStandardCoordinator();
  });
  tearDown(() async {
    coordinator.close();
    await deleteTempDirectory(dir);
  });

  /// The `process` store of a server of one isolate.
  CacheRepository process() =>
      CacheRepository(ProcessStore(LocalCoordinatorChannel(coordinator)));

  /// The one of a server of several.
  CacheRepository remote() {
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    return CacheRepository(ProcessStore(channel));
  }

  CacheRepository file() => CacheRepository(FileStore(dir.path));

  /// The ways to compute a missing value, by name.
  Map<String, Future<T> Function(FutureOr<T> Function())> ways<T>(
    CacheRepository Function() cache,
  ) => {
    'remember': (compute) => cache().remember<T>('k', minute, compute),
    'rememberForever': (compute) => cache().rememberForever<T>('k', compute),
    'flexible': (compute) => cache().flexible<T>('k', window, compute),
  };

  /// [count] callers that miss at once, each changing with [change], as soon
  /// as it has it, what it got.
  Future<List<T>> together<T>(
    Future<T> Function(FutureOr<T> Function()) way,
    T Function() make, {
    int count = 3,
    void Function(T value, int caller)? change,
  }) async {
    var computed = 0;
    Future<T> compute() async {
      computed++;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return make();
    }

    Future<T> call(int caller) async {
      final value = await way(compute);
      change?.call(value, caller);
      return value;
    }

    final got = await Future.wait([for (var i = 0; i < count; i++) call(i)]);
    expect(computed, 1, reason: 'one computation');
    return got;
  }

  final stores = <String, CacheRepository Function()>{
    'process': process,
    'process, several isolates': remote,
    'process tags': () => process().tags(['a', 'b']),
    'file': file,
    'a store that is gone': () => CacheRepository(_GoneStore()),
  };

  for (final MapEntry(key: name, value: open) in stores.entries) {
    for (final how in ['remember', 'rememberForever', 'flexible']) {
      test('$name, $how: what one caller changes no other caller sees, at '
          'any depth', () async {
        final cache = open();
        final got = await together<List<Object?>>(
          ways<List<Object?>>(() => cache)[how]!,
          () => <Object?>[
            'home',
            <String, Object?>{'seen': <Object?>[]},
          ],
          count: 4,
          change: (menu, caller) {
            menu.add('caller $caller');
            ((menu[1]! as Map<String, Object?>)['seen']! as List<Object?>).add(
              caller,
            );
          },
        );
        expect(got, [
          for (var caller = 0; caller < 4; caller++)
            [
              'home',
              {
                'seen': [caller],
              },
              'caller $caller',
            ],
        ]);
      });
    }
  }

  for (final how in ['remember', 'flexible']) {
    test('$how: who waited gets the type of who computed, on a store that '
        'keeps JSON', () async {
      final cache = file();
      final got = await together<List<Map<String, Object?>>>(
        ways<List<Map<String, Object?>>>(() => cache)[how]!,
        () => [
          {
            'id': 1,
            'counts': <String, int>{'a': 1},
          },
        ],
        change: (rows, caller) => rows.add({'id': caller}),
      );
      for (final rows in got) {
        expect(rows, hasLength(2));
        expect(rows.first['counts'], isA<Map<String, int>>());
      }
    });

    test('$how: an object of your own is copied too', () async {
      final cache = file();
      final got = await together<_Basket>(
        ways<_Basket>(() => cache)[how]!,
        () => _Basket(['apple']),
        change: (basket, caller) => basket.items.add('$caller'),
      );
      expect(got.map((basket) => basket.items), [
        for (var caller = 0; caller < 3; caller++) ['apple', '$caller'],
      ]);
    });

    test('$how: an object that cannot be copied is given to all, and nobody '
        'waits for good', () async {
      final cache = file();
      final port = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(port.close);
      final got = await together<_Basket>(
        ways<_Basket>(() => cache)[how]!,
        () => _Basket(['apple'], port),
      );
      expect(got, everyElement(same(got.first)));
    });

    test('$how: a null reaches everyone', () async {
      final cache = file();
      final got = await together<List<Object?>?>(
        ways<List<Object?>?>(() => cache)[how]!,
        () => null,
      );
      expect(got, [null, null, null]);
    });

    test(
      '$how: callers in error zones of their own, as requests are',
      () async {
        final cache = file();
        Future<List<Object?>> request(int caller) {
          final done = Completer<List<Object?>>();
          runZonedGuarded(() async {
            final list = await ways<List<Object?>>(() => cache)[how]!(() async {
              await Future<void>.delayed(const Duration(milliseconds: 20));
              return <Object?>['home'];
            });
            done.complete(list..add(caller));
          }, done.completeError);
          return done.future;
        }

        expect(
          await Future.wait([request(1), request(2), request(3)])
              .timeout(const Duration(seconds: 10)),
          [
            ['home', 1],
            ['home', 2],
            ['home', 3],
          ],
        );
      },
    );

    test('$how: the memory store gives everyone the object it keeps, as a '
        'later read does', () async {
      final cache = CacheRepository(MemoryStore());
      final way = ways<List<Object?>>(() => cache)[how]!;
      final got = await together(way, () => <Object?>['home']);
      expect(got, everyElement(same(got.first)));
      expect(await way(() => []), same(got.first));
    });

    test('$how: so does the process store of one isolate with a typed list, '
        'and not with several isolates', () async {
      for (final (cache, one) in [(process(), true), (remote(), false)]) {
        final way = ways<List<String>>(() => cache)[how]!;
        final got = await together(way, () => ['home']);
        final read = await way(() => []);
        await cache.flush();
        expect(read, ['home']);
        expect(identical(got[0], got[1]), one);
        expect(identical(got[1], got[2]), one);
        expect(identical(got[0], read), one);
      }
    });
  }

  test('a caller that comes while the first copy is made gets one of its '
      'own, untouched, and computes nothing', () async {
    // A store that is gone: a late caller finds nothing there and joins.
    final cache = CacheRepository(_GoneStore());
    final late = Completer<List<Object?>>();
    var computed = 0;
    Future<List<Object?>> call() async {
      final list = await cache.remember<List<Object?>>('k', minute, () async {
        computed++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // Runs after this value is there and before its copy has arrived.
        Timer.run(() => late.complete(call()));
        return <Object?>['home'];
      });
      return list..add('changed');
    }

    final got = [
      ...await Future.wait([call(), call()]),
      await late.future,
    ];
    expect(got, everyElement(['home', 'changed']));
    expect(computed, 1);
  });

  test('two requests that miss together: what one adds for its user is not '
      'in the answer of the other', () async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            for (final how in ['remember', 'flexible']) {
              router.get('/$how', (request) async {
                final menu = await ways<List<Object?>>(Cache.store)[how]!(
                  () async {
                    await Future<void>.delayed(
                      const Duration(milliseconds: 20),
                    );
                    return <Object?>['home'];
                  },
                );
                if (request.header('x-role') == 'admin') {
                  menu.add('secret panel');
                }
                await Future<void>.delayed(const Duration(milliseconds: 5));
                return menu;
              });
            }
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<Object?> get(String path, String role) async {
      final response = await app.handle(
        Request.fake(path: path, headers: {'x-role': role}),
      );
      return jsonDecode(utf8.decode((response.body as BytesBody).bytes));
    }

    for (final path in ['/remember', '/flexible']) {
      await Cache.flush();
      expect(
        await Future.wait([
          get(path, 'admin'),
          get(path, 'guest'),
          get(path, 'guest'),
        ]),
        [
          ['home', 'secret panel'],
          ['home'],
          ['home'],
        ],
        reason: path,
      );
    }
  });

  test('the database store, and models: who waited has rows and models of '
      'its own, and saves through the database of the application', () async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'database',
        })
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final db = Container.current.make<DatabaseManager>();
      await const CreateCacheTable().up(SchemaBuilder(await db.connection()));
      await db.statement(
        'CREATE TABLE fruits (id INTEGER PRIMARY KEY, name TEXT)',
      );
      await db.table('fruits').insert({'id': 1, 'name': 'apple'});
      for (final how in ['remember', 'flexible']) {
        await Cache.flush();
        final rows = await together(
          ways<List<Map<String, Object?>>>(Cache.store)[how]!,
          () => [
            <String, Object?>{'id': 1},
          ],
          change: (rows, caller) => rows.first['id'] = caller,
        );
        expect(rows.map((rows) => rows.first['id']), [0, 1, 2]);

        await Cache.flush();
        final fruit = (await _Fruit.definition.query().first())!;
        final fruits = await together(
          ways<_Fruit>(Cache.store)[how]!,
          () => fruit,
          change: (fruit, caller) => fruit['name'] = '$how $caller',
        );
        expect(fruits.map((fruit) => fruit['name']), [
          for (var caller = 0; caller < 3; caller++) '$how $caller',
        ]);
        await fruits.last.save();
        expect(await db.table('fruits').value<String>('name'), '$how 2');
      }
    });
  });

  test('once() gives one object to the calls of a request, and never to '
      'another request', () async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/', (request) async {
            List<Object?> menu() => once('menu', () => <Object?>['home']);
            menu().add(request.header('x-role'));
            await Future<void>.delayed(const Duration(milliseconds: 5));
            return menu();
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<Object?> get(String role) async {
      final response = await app.handle(
        Request.fake(path: '/', headers: {'x-role': role}),
      );
      return jsonDecode(utf8.decode((response.body as BytesBody).bytes));
    }

    expect(await Future.wait([get('admin'), get('guest')]), [
      ['home', 'admin'],
      ['home', 'guest'],
    ]);
  });
}

final class _Fruit extends Model {
  static final ModelDefinition<_Fruit> definition = ModelDefinition<_Fruit>(
    table: 'fruits',
    factory: _Fruit.new,
    timestamps: false,
    fillable: const ['name'],
  );

  @override
  ModelDefinition<_Fruit> get modelDefinition => definition;
}

/// A class of an application's own that goes to JSON.
final class _Basket {
  _Basket(this.items, [this.held]);

  final List<String> items;
  final Object? held;

  Map<String, Object?> toJson() => {'items': items};
}

final class _Gone implements CacheUnreachableException {}

/// A store that cannot be reached: nothing is read, stored or locked.
final class _GoneStore implements StrictReadCacheStore {
  @override
  StateScope get scope => StateScope.cluster;

  @override
  Object? noSuchMethod(Invocation invocation) => throw _Gone();
}
