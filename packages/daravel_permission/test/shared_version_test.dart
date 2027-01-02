import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

/// What two servers share, with a switch that takes it away: every call
/// fails while [down], but for reads, which are misses when [readsAsMiss]
/// (as the Redis store's are).
final class SwitchedStore implements CacheStore {
  final MemoryStore _store = MemoryStore();
  bool down = false;
  bool readsAsMiss = true;
  int reads = 0;
  int writes = 0;

  /// While true, a write fails for its caller and is kept in [late], as a
  /// command that timed out but reaches the server afterwards.
  bool timesOut = false;

  /// The key that is neither written nor forgotten: the store fails for one of
  /// two writes, or for [refusesAll].
  String? refuses;
  Set<String> refusesAll = const {};

  /// The key whose write has no answer until [goesOn].
  String? hangs;
  bool waits = false;
  final Completer<void> goesOn = Completer<void>();

  /// Done when that write has its answer, or has failed.
  final Completer<void> answered = Completer<void>();

  /// The key whose write is done at once, and answered with [goesOn].
  String? answersLate;
  final List<Future<void> Function()> late = [];

  Future<T> _write<T>(Future<T> Function() run, [String? key]) {
    writes++;
    if (key != null && (key == refuses || refusesAll.contains(key))) {
      throw SocketException('Not $key');
    }
    if (key != null && key == hangs) {
      waits = true;
      return goesOn.future
          .then((_) {
            hangs = null;
            return _write(run, key);
          })
          .whenComplete(answered.complete);
    }
    if (key != null && key == answersLate) {
      return run().then((done) => goesOn.future.then((_) => done));
    }
    if (down) {
      throw const SocketException('The store is down');
    }
    if (timesOut) {
      late.add(run);
      throw const SocketException('No answer in time');
    }
    return run();
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
    reads++;
    if (down) {
      return readsAsMiss
          ? null
          : throw const SocketException('The store is down');
    }
    return _store.get(key);
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _write(() => _store.add(key, value, ttl: ttl));

  @override
  Future<int> increment(String key, [int by = 1]) =>
      _write(() => _store.increment(key, by));

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _write(() => _store.put(key, value, ttl: ttl));

  @override
  Future<void> forever(String key, Object? value) =>
      _write(() => _store.forever(key, value), key);

  @override
  Future<bool> forget(String key) => _write(() => _store.forget(key), key);

  @override
  Future<void> flush() => _write(_store.flush);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const String versionKey = 'daravel_permission:version';

/// Two servers (or two processes of one machine): two applications with one
/// database and one cache store, each with its own coordinator. A change on
/// one is seen by the other at its next read of the shared version,
/// whatever became of the version meanwhile.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_perm_'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// An application on the store [cacheStore], or on [shared].
  Future<Application> server({
    String cacheStore = 'database',
    SwitchedStore? shared,
    CoordinatorChannel? coordinator,
    LogLevel logs = LogLevel.emergency,
    Map<String, String> env = const {},
    void Function(_LosingSqlite driver)? losing,
  }) async {
    final builder = Application.configure(basePath: dir.path);
    if (losing != null) {
      builder.withDatabaseDriver('sqlite', (name, config) {
        final driver = _LosingSqlite(SqliteDriver.fromConfig(name, config));
        losing(driver);
        return driver;
      });
    }
    if (shared != null) {
      builder.withCacheStore('shared', (_) => shared);
    }
    final app = builder
        .withPermissions()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'CACHE_STORE': shared == null ? cacheStore : 'shared',
          ...env,
        })
        .withMigrations(const [
          CreateUsers(),
          CreatePermissionTables(),
          CreateCacheTable(),
        ])
        .withAuth(
          (auth) => auth.register(
            'token',
            ClosureGuard<User>(
              name: 'token',
              resolver: (request) async {
                final token = request.bearerToken();
                return token == null
                    ? null
                    : User.definition.query().find(int.parse(token));
              },
            ),
          ),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/admin', (_) => {'ok': true}).middleware(const [
              'role:admin',
            ]);
          },
        )
        .withLogLevel(logs)
        .create();
    if (coordinator != null) {
      app.coordinator = coordinator;
    }
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<void> seed(Application app) => app.run(() async {
    await App.make<Migrator>().run();
    await Role.create('admin');
    await Role.create('other');
    for (final name in ['Ana', 'Budi']) {
      final user = await User.definition.query().create({'name': name});
      await user.assignRole('admin');
    }
  });

  Future<int> admin(Application app, {int id = 1}) async => (await app.handle(
    Request.fake(
      path: '/admin',
      headers: {'authorization': 'Bearer $id', 'accept': 'application/json'},
    ),
  )).status;

  Future<void> revoke(Application app, {int id = 1}) => app.run(
    () async => (await User.definition.query().find(id))!.removeRole('admin'),
  );

  Future<Object?> version(Application app, {String? store}) =>
      app.run(() => Cache.store(store).get<Object>(versionKey));

  /// Past the interval at which the shared version is read.
  Future<void> nextRead() =>
      Future<void>.delayed(const Duration(milliseconds: 1100));

  for (final store in ['database', 'file']) {
    test('$store store: a change is seen by the other server although the '
        'cache was cleared', () async {
      final a = await server(cacheStore: store);
      await seed(a);
      final b = await server(cacheStore: store);
      expect(await admin(b), 200);

      final before = (await version(a))! as int;
      // The version starts over, and other changes follow: as many as a
      // count needs to be where it was.
      await a.run(() => Cache.store().flush());
      for (var i = 1; i < min(before, 10); i++) {
        await a.run(
          () => PermissionRegistrar.current.forgetCachedPermissions(),
        );
      }
      await revoke(a);
      expect(await admin(a), 403);
      await nextRead();
      expect(await admin(b), 403);
    });
  }

  test('a change drops the list that a Laravel application on the same cache '
      'keeps for a day', () async {
    final a = await server(cacheStore: 'database');
    await seed(a);
    await a.run(() async {
      final kept = DB
          .table('cache')
          .where('key', '${Cache.store().prefix}spatie.permission.cache');
      Future<void> laravelKeeps() => DB.table('cache').insert({
        'key': '${Cache.store().prefix}spatie.permission.cache',
        'value': 'a:0:{}',
        'expiration': 2000000000,
      });
      await laravelKeeps();
      await Permission.findOrCreate('posts.edit');
      expect(await kept.exists(), isFalse, reason: 'a new permission');
      await laravelKeeps();
      await (await Role.findByName('other')).givePermissionTo('posts.edit');
      expect(await kept.exists(), isFalse, reason: 'one given to a role');
    });
  });

  group('of the list that Laravel keeps and the version of the others, one '
      'that cannot be written does not hold up the other:', () {
    late SwitchedStore shared;
    late Application a;
    late String list;

    setUp(() async {
      shared = SwitchedStore();
      a = await server(shared: shared);
      await seed(a);
      list = await a.run(
        () async => '${Cache.store().prefix}spatie.permission.cache',
      );
      await shared.forever(list, 'a:0:{}');
    });

    /// Until the list is gone, however long that takes.
    Future<void> gone() async {
      while (await shared.get(list) != null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('the list, which goes later without anybody asking', () async {
      final b = await server(shared: shared);
      expect(await admin(b), 200);
      shared.refuses = list;
      await expectLater(revoke(a), throwsA(isA<SocketException>()));
      await nextRead();
      expect(await admin(b), 403, reason: 'the other server was told');
      expect(await shared.get(list), isNotNull);

      shared.refuses = null;
      await gone();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('the list, which is not waited for once the application has shut '
        'down', () async {
      const task = "Laravel's list of permissions";
      final tasks = a.container.make<DetachedTasks>();
      shared.refuses = list;
      await expectLater(revoke(a), throwsA(isA<SocketException>()));
      expect(tasks.names, contains(task));
      await a.shutdown();
      expect(tasks.names, isNot(contains(task)));
    });

    test('the list, which goes too when its isolate has ended before the '
        'store is back', () async {
      final channel = LocalCoordinatorChannel(createStandardCoordinator());
      final one = await server(shared: shared, coordinator: channel);
      final other = await server(shared: shared, coordinator: channel);
      expect(await admin(other), 200);
      shared.down = true;
      await expectLater(revoke(one), throwsA(isA<SocketException>()));
      while (await admin(other) != 403) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await one.shutdown();
      shared.down = false;
      await gone();
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('the list, which Laravel read again between two changes: the late '
        'answer to the first does not stand for the second', () async {
      shared.answersLate = list;
      final first = revoke(a);
      await gone();
      shared.answersLate = null;
      await shared.forever(list, 'a:0:{}');
      shared.refuses = list;
      await expectLater(revoke(a, id: 2), throwsA(isA<SocketException>()));
      shared.goesOn.complete();
      await first;
      expect(await shared.get(list), isNotNull);

      shared.refuses = null;
      await gone();
    }, timeout: const Timeout(Duration(minutes: 1)));

    for (final (moment, during) in [
      ('between two tries', false),
      ('during one', true),
    ]) {
      test('the list, which a registrar closed $moment does not try '
          'again', () async {
        await a.run(() async {
          final registrar = PermissionRegistrar(
            PermissionRegistrar.current.config,
            Cache.store,
          );
          final tasks = a.container.make<DetachedTasks>();
          bool triesOn() =>
              tasks.names.contains("Laravel's list of permissions");
          during ? shared.hangs = list : shared.refuses = list;
          final change = expectLater(
            registrar.forgetCachedPermissions(),
            throwsA(isA<SocketException>()),
          );
          if (during) {
            while (!shared.waits) {
              await Future<void>.delayed(Duration.zero);
            }
            await registrar.close();
            shared.refuses = list;
            shared.goesOn.complete();
            await change;
          } else {
            await change;
            expect(triesOn(), isTrue);
            await registrar.close();
          }
          expect(triesOn(), isFalse);
        });
      });
    }

    test('the list, which is given up after an hour with a line in the '
        'log', () async {
      var wall = DateTime.utc(2026, 12, 14, 9);
      final b = await server(shared: shared, logs: LogLevel.warning);
      await b.run(() async {
        final registrar = PermissionRegistrar(
          PermissionRegistrar.current.config,
          Cache.store,
          wallClock: () => wall,
        );
        final spy = Log.spy();
        List<Object> lines() =>
            spy.matching(LogLevel.warning, 'Permission: the list');
        shared.refuses = list;
        await expectLater(
          registrar.forgetCachedPermissions(),
          throwsA(isA<SocketException>()),
        );
        expect(lines(), isEmpty);
        wall = wall.add(const Duration(hours: 1));
        while (lines().isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(lines(), hasLength(1));
      });
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('the list, where a late failure of a try for an older change leaves '
        'the tries for a newer one', () async {
      var wall = DateTime.utc(2026, 12, 14, 9);
      final b = await server(shared: shared, logs: LogLevel.warning);
      await b.run(() async {
        final registrar = PermissionRegistrar(
          PermissionRegistrar.current.config,
          Cache.store,
          wallClock: () => wall,
        );
        addTearDown(registrar.close);
        final spy = Log.spy();
        Future<void> change() => expectLater(
          registrar.forgetCachedPermissions(),
          throwsA(isA<SocketException>()),
        );
        shared.refuses = list;
        await change();
        // Its next try has no answer yet when the newer change fails.
        shared
          ..refuses = null
          ..hangs = list;
        while (!shared.waits) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        wall = wall.add(const Duration(minutes: 59));
        shared
          ..hangs = null
          ..refuses = list;
        await change();
        shared.goesOn.complete();
        // The older one fails while its own hour is not over yet. What the
        // registrar does about it follows in the same turn of the event loop.
        await shared.answered.future;
        await pumpEventQueue();
        // Now it is, and that of the newer one is not.
        wall = wall.add(const Duration(minutes: 2));
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        expect(spy.matching(LogLevel.warning, 'Permission: the list'), isEmpty);
        shared.refuses = null;
        await gone();
      });
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('both, of which the version is told', () async {
      final key = await a.run(() async => '${Cache.store().prefix}$versionKey');
      shared.refusesAll = {list, key};
      await expectLater(
        revoke(a),
        throwsA(
          isA<SocketException>().having(
            (error) => error.message,
            'message',
            contains(key),
          ),
        ),
      );
    });

    test('the version, which has no answer', () async {
      shared.hangs = await a.run(
        () async => '${Cache.store().prefix}$versionKey',
      );
      final revoked = revoke(a);
      await gone();
      shared.goesOn.complete();
      await revoked;
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('the version', () async {
      final before = await version(a);
      shared.refuses = await a.run(
        () async => '${Cache.store().prefix}$versionKey',
      );
      await expectLater(revoke(a), throwsA(isA<SocketException>()));
      expect(await shared.get(list), isNull);

      shared.refuses = null;
      await nextRead();
      expect(await admin(a), 403);
      expect(await version(a), isNot(before));
    });
  });

  test('a COMMIT without an answer while the store is down too leaves no '
      'uncaught error, and is told once the store is back', () async {
    final shared = SwitchedStore();
    late _LosingSqlite driver;
    final a = await server(shared: shared, losing: (made) => driver = made);
    await seed(a);
    final before = await version(a);
    final uncaught = <Object>[];
    await runZonedGuarded(
      () => a.run(() async {
        await expectLater(
          DB.transaction(() async {
            await (await User.definition.query().find(1))!.removeRole('admin');
            driver.next = _Ending.lostAndThere;
            shared.down = true;
          }),
          throwsA(isA<UnknownCommitException>()),
        );
        final writes = shared.writes;
        // Told again after 1 second, and after 3.
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(shared.writes, greaterThan(writes), reason: 'it was tried');
        shared.down = false;
        await Future<void>.delayed(const Duration(seconds: 2));
      }),
      (Object error, _) => uncaught.add(error),
    );
    expect(uncaught, isEmpty);
    expect(await version(a), isNot(before));
  });

  group('A COMMIT without an answer, of a change of roles:', () {
    late Application a;
    late Application b;
    late _LosingSqlite driver;

    setUp(() async {
      a = await server(losing: (made) => driver = made);
      await seed(a);
      b = await server();
      expect((await admin(a), await admin(b)), (200, 200));
    });

    /// Takes the role away in a transaction that ends as [ending] says.
    Future<void> revokeInside(_Ending ending) => a.run(
      () => expectLater(
        DB.transaction(() async {
          await (await User.definition.query().find(1))!.removeRole('admin');
          driver.next = ending;
        }),
        throwsA(
          ending == _Ending.refused
              ? isNot(isA<UnknownCommitException>())
              : isA<UnknownCommitException>(),
        ),
      ),
    );

    test('it is there, and every server sees it', () async {
      await revokeInside(_Ending.lostAndThere);
      expect(await admin(a), 403);
      await nextRead();
      expect(await admin(b), 403);
    });

    test('it appears after both servers have read the old roles once more, '
        'and they do not keep those', () async {
      await revokeInside(_Ending.lostAndNotThere);
      await nextRead();
      expect((await admin(a), await admin(b)), (200, 200));
      // The server gets to the end of its COMMIT.
      await b.run(
        () => DB.table('model_has_roles').where('model_id', 1).delete(),
      );
      expect((await admin(a), await admin(b)), (200, 200));
      // Told at 1, 3 and 7 seconds.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect((await admin(a), await admin(b)), (403, 403));
    });

    test('a rollback tells nobody, then or later', () async {
      final before = await version(a);
      await revokeInside(_Ending.refused);
      expect(await version(a), before);
      await nextRead();
      expect(await version(a), before);
      expect((await admin(a), await admin(b)), (200, 200));
    });

    test('nobody is told any more once the application has shut '
        'down', () async {
      await revokeInside(_Ending.lostAndNotThere);
      await a.shutdown();
      final before = await version(b);
      await nextRead();
      expect(await version(b), before);
    });
  });

  test('a version missing from the store gets a new value, one for all '
      'servers, and what was kept is read again', () async {
    final a = await server();
    await seed(a);
    final b = await server();
    expect(await admin(a), 200);
    expect(await admin(b), 200);
    final before = await version(a);

    // Another writer of the tables, which tells nobody: seen once the
    // version is gone, as nothing says that the copies are current.
    await a.run(() => DB.table('model_has_roles').delete());
    expect(await admin(b), 200);
    await a.run(() => Cache.store().forget(versionKey));
    await nextRead();
    expect(await Future.wait([admin(a), admin(b)]), [403, 403]);
    final after = await version(a);
    expect(after, isA<int>());
    expect(after, isNot(before));

    // Both servers settled on it: reads leave it as it is.
    await nextRead();
    await Future.wait([admin(a), admin(b)]);
    expect(await version(b), after);
  });

  test('servers of an older release, which count the version up, are heard '
      'and can go on counting', () async {
    final a = await server();
    await seed(a);
    final b = await server();
    expect(await admin(b), 200);

    // The older server's change: the row, then an increment.
    Future<int> olderRevoke(int id) => a.run(() async {
      await DB.table('model_has_roles').where('model_id', id).delete();
      return Cache.store().increment(versionKey);
    });
    final counted = await olderRevoke(1);
    await nextRead();
    expect(await admin(b), 403);
    expect(await version(b), counted, reason: 'left as the older one wrote it');

    // It starts from nothing after a clear: a count that small may have
    // been used before, so it does not stay.
    expect(await admin(b, id: 2), 200);
    await a.run(() => Cache.store().flush());
    expect(await olderRevoke(2), 1);
    await nextRead();
    expect(await admin(b, id: 2), 403);
    expect(await version(b), greaterThan(1 << 32));
    await a.run(() => Cache.store().increment(versionKey));
  });

  test('a value that is no number does not stop checks or changes', () async {
    final a = await server();
    await seed(a);
    final b = await server();
    await a.run(() => Cache.store().forever(versionKey, 'text'));
    await nextRead();
    expect(await admin(a), 200);
    expect(await admin(b), 200);
    expect(await version(a), isA<int>(), reason: 'replaced');
    await revoke(a);
    expect(await admin(a), 403);
    await nextRead();
    expect(await admin(b), 403);
  });

  test('a version the store held before does not come back (a store restored '
      'from an older copy of itself)', () async {
    final a = await server();
    await seed(a);
    final b = await server();
    expect(await admin(a), 200);
    expect(await admin(b), 200);
    final copy = await version(a);
    await revoke(a);
    expect(await admin(a), 403);
    await a.run(() => Cache.store().forever(versionKey, copy));
    await nextRead();
    expect(await admin(a), 403);
    await nextRead();
    expect(await admin(b), 403);
  });

  test('with PERMISSION_TEAMS=true too', () async {
    const env = {'PERMISSION_TEAMS': 'true'};
    final a = await server(env: env);
    await a.run(() async {
      await App.make<Migrator>().run();
      setPermissionsTeamId(7);
      await Role.create('admin');
      final ana = await User.definition.query().create({'name': 'Ana'});
      await ana.assignRole('admin');
    });
    final b = await server(env: env);
    Future<bool> has(Application app) => app.run(() async {
      setPermissionsTeamId(7);
      return (await User.definition.query().find(1))!.hasRole('admin');
    });
    expect(await has(b), isTrue);
    final count = (await version(a))! as int;
    await a.run(() => Cache.store().flush());
    await a.run(() async {
      setPermissionsTeamId(7);
      for (var i = 1; i < min(count, 10); i++) {
        await PermissionRegistrar.current.forgetCachedPermissions();
      }
      await (await User.definition.query().find(1))!.removeRole('admin');
    });
    await nextRead();
    expect(await has(b), isFalse);
  });

  group('a change inside a transaction, with a store outside it,', () {
    for (final store in ['shared', 'file']) {
      Future<(Application, Application)> servers() async {
        final shared = store == 'shared' ? SwitchedStore() : null;
        final a = await server(cacheStore: store, shared: shared);
        await seed(a);
        return (a, await server(cacheStore: store, shared: shared));
      }

      test('is seen by the other server once it is committed, although that '
          'one read the version before ($store store)', () async {
        final (a, b) = await servers();
        expect(await admin(b), 200);
        await a.run(
          () => DB.transaction(() async {
            await (await User.definition.query().find(1))!.removeRole('admin');
            await nextRead();
            expect(await admin(b), 200, reason: 'not committed yet');
          }),
        );
        expect(await admin(a), 403);
        await nextRead();
        expect(await admin(b), 403);
      });

      test('that renames a role with save() is seen by the other server once '
          'it is committed ($store store)', () async {
        final (a, b) = await servers();
        await a.run(
          () => DB.transaction(() async {
            final role = await Role.findByName('admin');
            role.setAttr('name', 'owner');
            await role.save();
            await nextRead();
            // Reads the old name again after the save, and caches it.
            expect(await admin(b), 200, reason: 'not committed yet');
          }),
        );
        await nextRead();
        expect(await admin(b), 403);
        expect(await admin(a), 403);
      });

      test('that is rolled back changes nothing: not in the memory of its '
          'own server either ($store store)', () async {
        final (a, b) = await servers();
        final before = await version(a, store: store);
        await expectLater(
          a.run(
            () => DB.transaction(() async {
              final ana = (await User.definition.query().find(1))!;
              await ana.removeRole('admin');
              await ana.assignRole('other');
              expect(await ana.hasRole('admin'), isFalse);
              expect(await ana.hasRole('other'), isTrue);
              await Permission.create('temporary');
              expect(await ana.hasPermissionTo('temporary'), isFalse);
              throw StateError('rolled back');
            }),
          ),
          throwsStateError,
        );
        expect(await version(a, store: store), before);
        expect(await admin(a), 200);
        expect(await admin(b), 200);
        await a.run(() async {
          final ana = (await User.definition.query().find(1))!;
          expect(await ana.hasRole('other'), isFalse);
          await expectLater(
            ana.hasPermissionTo('temporary'),
            throwsA(isA<PermissionDoesNotExist>()),
          );
        });
      });
    }
  });

  group('while the store cannot be reached', () {
    for (final readsAsMiss in [true, false]) {
      final reads = readsAsMiss ? 'reads are misses' : 'reads fail';
      test('a change is seen by the isolates of its server at once, and by '
          'the other servers once the store is back ($reads)', () async {
        final shared = SwitchedStore()..readsAsMiss = readsAsMiss;
        final channel = LocalCoordinatorChannel(createStandardCoordinator());
        final a1 = await server(shared: shared, coordinator: channel);
        await seed(a1);
        final a2 = await server(shared: shared, coordinator: channel);
        final b = await server(shared: shared);
        expect(await admin(a1), 200);
        expect(await admin(a2), 200);
        expect(await admin(b), 200);

        shared.down = true;
        // The change is saved, and its caller is told that not every
        // server knows of it.
        await expectLater(revoke(a1), throwsA(isA<SocketException>()));
        expect(await admin(a1), 403);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(await admin(a2), 403, reason: 'told by the coordinator');

        // Checks go on without the store, from the database.
        await nextRead();
        expect(await Future.wait([admin(a1), admin(a2), admin(b)]), [
          403,
          403,
          403,
        ]);
        expect(await admin(b, id: 2), 200);

        shared.down = false;
        await nextRead();
        // Announced by whichever isolate is asked first.
        expect(await admin(a2), 403);
        await nextRead();
        expect(await admin(b), 403);

        // Told once: nothing is written from now on.
        expect(await admin(a1), 403);
        final writes = shared.writes;
        await nextRead();
        expect(await Future.wait([admin(a1), admin(a2), admin(b)]), [
          403,
          403,
          403,
        ]);
        expect(shared.writes, writes);
      });
    }

    test('a write that failed and arrives late, after the change of another '
        'server, does not hide that change', () async {
      final shared = SwitchedStore();
      final a = await server(shared: shared);
      await seed(a);
      final b = await server(shared: shared);
      expect(await admin(a), 200);
      // The version is a count of an older release, which b replaces.
      final key = await a.run(() async => '${Cache.store().prefix}$versionKey');
      await shared.forever(key, 5);
      shared.timesOut = true;
      expect(await admin(b), 200);
      shared.timesOut = false;
      expect(shared.late, hasLength(1));

      await revoke(a);
      await shared.late.single();
      await nextRead();
      expect(await admin(b), 403);
    });

    test('a server that has not read the version yet announces its change '
        'too', () async {
      final shared = SwitchedStore();
      final a = await server(shared: shared);
      await seed(a);
      expect(await admin(a), 200);
      final started = await server(shared: shared);
      shared.down = true;
      await expectLater(revoke(started), throwsA(isA<SocketException>()));
      shared.down = false;
      expect(await admin(started), 403);
      await nextRead();
      // Told at the latest with its next read of the version.
      await admin(started);
      await nextRead();
      expect(await admin(a), 403);
    });

    test('what another server changes meanwhile is seen within the interval '
        'too, in one outage after the other', () async {
      final shared = SwitchedStore();
      final a = await server(shared: shared);
      await seed(a);
      final b = await server(shared: shared);
      for (final id in [1, 2]) {
        expect(await admin(b, id: id), 200);
        shared.down = true;
        await nextRead();
        expect(await admin(b, id: id), 200, reason: 'checks go on');
        await expectLater(revoke(a, id: id), throwsA(isA<SocketException>()));
        await nextRead();
        expect(await admin(b, id: id), 403);
        shared.down = false;
        await nextRead();
        await admin(a);
      }
    });
  });

  test('isolates that keep near copies of the process store see a change at '
      'once, and go on seeing it', () async {
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    Future<Application> isolate() => server(
      cacheStore: 'process',
      coordinator: channel,
      env: const {'CACHE_PROCESS_L1_TTL': '60s'},
    );
    final a = await isolate();
    await seed(a);
    final b = await isolate();
    Future<List<int>> both(int id) async => [
      await admin(a, id: id),
      await admin(b, id: id),
    ];
    // Read twice, so that both have a near copy of the version.
    expect(await both(1), [200, 200]);
    await nextRead();
    expect(await both(1), [200, 200]);

    await revoke(a);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await both(1), [403, 403]);
    await nextRead();
    expect(await both(1), [403, 403]);

    // A cleared cache has no version: the change after it is seen too.
    await a.run(() => Cache.store().flush());
    expect(await both(2), [200, 200]);
    await revoke(b, id: 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await both(2), [403, 403]);
  });

  test('checks read the shared version at most once a second and write '
      'nothing', () async {
    final shared = SwitchedStore();
    final app = await server(shared: shared);
    await seed(app);
    expect(await admin(app), 200);
    await nextRead();
    shared
      ..reads = 0
      ..writes = 0;
    final watch = Stopwatch()..start();
    for (var i = 0; i < 50; i++) {
      expect(await admin(app), 200);
    }
    expect(shared.reads, inInclusiveRange(1, 1 + watch.elapsed.inSeconds));
    expect(shared.writes, 0);
  });
}

enum _Ending { lostAndThere, lostAndNotThere, refused }

final class _Lost implements UnknownCommitException {
  const _Lost();

  @override
  Object get cause => 'the network';
}

/// SQLite whose next COMMIT ends as [next] says.
final class _LosingSqlite implements DatabaseDriver {
  _LosingSqlite(this._inner);

  final SqliteDriver _inner;
  _Ending? next;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    _Ending? ending;
    final result = await _inner.transaction((tx) async {
      final result = await body(tx);
      ending = next;
      next = null;
      return switch (ending) {
        _Ending.lostAndNotThere => throw const _Lost(),
        _Ending.refused => throw StateError('refused'),
        _ => result,
      };
    });
    return ending == null ? result : throw const _Lost();
  }

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}
