import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/es256.dart';
import 'package:test/test.dart';

import 'auth_test.dart' show CreateUsers, TestUser;

/// A revoked JWT must be refused by every worker isolate, not only by the
/// one that handled the logout: two applications on one coordinator are
/// two isolates of one server.
void main() {
  late Directory dir;
  final apps = <Application>[];

  Future<Application> worker(
    CoordinatorChannel channel, {
    Map<String, String> env = const {},
  }) async {
    final app =
        Application.configure(basePath: dir.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': '${dir.path}/app.sqlite',
              // Not the all-zero placeholder, which HS256 refuses.
              'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
              'JWT_TTL': '5',
              ...env,
            })
            .withMigrations(const [CreateUsers(), CreateCacheTable()])
            .withCacheStore('mine', (_) => _OwnStore(StateScope.isolate))
            .withCacheStore('disk', (_) => _OwnStore(StateScope.process))
            .withAuth(
              (auth) => auth.jwt<TestUser>(
                'jwt',
                ModelUserProvider<TestUser>(TestUser.definition),
              ),
            )
            .create()
          ..coordinator = channel;
    await app.boot();
    apps.add(app);
    return app;
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_jwt_'));

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  Future<bool> accepted(Application app, String token) => app.run(() async {
    final request = Request.fake(headers: {'authorization': 'Bearer $token'});
    return Container.current.runScoped('request', (scope) async {
      scope.put<Request>(request);
      return await Auth.guard('jwt').user() != null;
    });
  });

  // `mine` is a store of the application that each isolate keeps.
  for (final store in ['process', 'memory', 'mine']) {
    test(
      'a token revoked on one isolate is refused on the others ($store)',
      tags: 'security',
      () async {
        final channel = LocalCoordinatorChannel(createStandardCoordinator());
        final first = await worker(channel, env: {'CACHE_STORE': store});
        final second = await worker(channel, env: {'CACHE_STORE': store});
        await first.run(() => App.make<Migrator>().run());

        final token = await first.run(() async {
          final user = await TestUser.definition.query().create({
            'name': 'Ana',
            'email': 'ana@x.io',
            'password': 'x',
          });
          return Auth.jwtGuard().issue(user);
        });
        expect(await accepted(second, token), isTrue);

        await first.run(() => Auth.jwtGuard().invalidate(token));
        expect(await accepted(first, token), isFalse);
        expect(await accepted(second, token), isFalse);
      },
    );
  }

  test(
    'a revoked token stays refused through the leeway after it expires',
    tags: 'security',
    () async {
      final channel = LocalCoordinatorChannel(createStandardCoordinator());
      final app = await worker(channel);
      await app.run(() => App.make<Migrator>().run());
      final start = DateTime.now().toUtc();
      Clock.fake(start);
      addTearDown(Clock.restore);
      final token = await app.run(() async {
        final user = await TestUser.definition.query().create({
          'name': 'Bo',
          'email': 'bo@x.io',
          'password': 'x',
        });
        return Auth.jwtGuard().issue(user);
      });
      await app.run(() => Auth.jwtGuard().invalidate(token));
      // Five minutes and ten seconds: past `exp`, inside the 30 s leeway.
      Clock.travelTo(start.add(const Duration(minutes: 5, seconds: 10)));
      expect(await accepted(app, token), isFalse);
    },
  );

  test(
    'a store of the application that says it is the process\'s keeps the '
    'revoked ids itself',
    tags: 'security',
    () async {
      final app = await worker(
        LocalCoordinatorChannel(createStandardCoordinator()),
        env: {'CACHE_STORE': 'disk'},
      );
      await app.run(() async {
        await App.make<Migrator>().run();
        final user = await TestUser.definition.query().create({
          'name': 'Cy',
          'email': 'cy@x.io',
          'password': 'x',
        });
        final token = await Auth.jwtGuard().issue(user);
        await Auth.jwtGuard().invalidate(token);
        final store = Cache.store('disk').store as _OwnStore;
        expect(store.writes, 1);
      });
    },
  );

  for (final store in ['process', 'database', 'file']) {
    test(
      'a revoked token without exp stays refused ($store)',
      tags: 'security',
      () async {
        final app = await worker(
          LocalCoordinatorChannel(createStandardCoordinator()),
          env: {'JWT_REQUIRED_CLAIMS': '', 'CACHE_STORE': store},
        );
        await app.run(() => App.make<Migrator>().run());
        final start = DateTime.now().toUtc();
        Clock.fake(start);
        addTearDown(Clock.restore);
        final (token, other) = await app.run(() async {
          final user = await TestUser.definition.query().create({
            'name': 'Di',
            'email': 'di@x.io',
            'password': 'x',
          });
          final codec = Auth.jwtGuard().codec;
          Future<String> lasting(String jti) =>
              codec.sign({'sub': user.authIdentifier.toString(), 'jti': jti});
          return (await lasting('revoked'), await lasting('kept'));
        });
        expect(await accepted(app, token), isTrue);
        await app.run(() => Auth.jwtGuard().invalidate(token));
        // Its id was kept for 365 days, and the token verified again.
        for (final days in [0, 364, 366, 3000]) {
          Clock.travelTo(start.add(Duration(days: days)));
          expect(await accepted(app, token), isFalse, reason: 'day $days');
          expect(await accepted(app, other), isTrue, reason: 'day $days');
        }
      },
    );
  }

  test(
    'an id of any length is revoked in the cache table, and not for '
    'less than it was',
    tags: 'security',
    () async {
      final app = await worker(
        LocalCoordinatorChannel(createStandardCoordinator()),
        env: {'CACHE_STORE': 'database'},
      );
      await app.run(() => App.make<Migrator>().run());
      final start = DateTime.now().toUtc();
      Clock.fake(start);
      addTearDown(Clock.restore);
      await app.run(() async {
        final list = Auth.jwtGuard().denylist!;
        final long = 'https://id.example/${'x' * 300}';
        for (final jti in [long, 'Short']) {
          await list.add(jti, start.add(const Duration(hours: 1)));
          await list.add(jti, start.add(const Duration(minutes: 1)));
        }
        expect(await list.contains('${long}y'), isFalse);
        // Where 1.31 looks for them, since SQLite goes by no length.
        for (final jti in [long, 'Short', 'a\u0000b']) {
          await list.add(jti, start.add(const Duration(hours: 1)));
          expect(await Cache.has('jwt_denylist:$jti'), isTrue, reason: jti);
        }
        Clock.travelTo(start.add(const Duration(minutes: 59)));
        expect(await list.contains(long), isTrue);
        expect(await list.contains('Short'), isTrue);
        Clock.travelTo(start.add(const Duration(minutes: 61)));
        expect(await list.contains(long), isFalse);
      });
    },
  );

  test('the end written to the cache table fits its 32-bit column', () async {
    final app = await worker(
      LocalCoordinatorChannel(createStandardCoordinator()),
      env: {'JWT_REQUIRED_CLAIMS': '', 'CACHE_STORE': 'database'},
    );
    await app.run(() => App.make<Migrator>().run());
    addTearDown(Clock.restore);
    // Ten years from here are past 2038-01-19, which MySQL and PostgreSQL
    // refuse in an INT; SQLite, which this test runs on, does not.
    Clock.fake(DateTime.utc(2030));
    await app.run(() async {
      final guard = Auth.jwtGuard();
      await guard.invalidate(await guard.codec.sign({'sub': '1', 'jti': 'a'}));
      final row = await DB.table('cache').first();
      const twoDays = 2 * 24 * 60 * 60;
      expect(
        row!['expiration'],
        inInclusiveRange(0x7fffffff - twoDays, 0x7fffffff),
      );
      expect(await guard.denylist!.contains('a'), isTrue);

      // Past that second the cap would write an id that has expired
      // already. A wider column, as SQLite's, holds ten years from now; a
      // narrow one refuses them, so the revocation fails and says so.
      for (final now in [
        DateTime.fromMillisecondsSinceEpoch(0x7fffffff * 1000, isUtc: true),
        DateTime.utc(2039),
      ]) {
        Clock.fake(now);
        final jti = 'at $now';
        await guard.invalidate(
          await guard.codec.sign({'sub': '1', 'jti': jti}),
        );
        Clock.travelTo(now.add(const Duration(days: 3000)));
        expect(await guard.denylist!.contains(jti), isTrue, reason: jti);
      }
    });
  });

  test('a denylist is told an end no clock reaches for a token without '
      'exp', () async {
    final list = _Told();
    final guard = JwtGuard<TestUser>(
      name: 'jwt',
      provider: ModelUserProvider<TestUser>(TestUser.definition),
      codec: JwtCodec.hs256('0123456789abcdef0123456789abcdef'),
      denylist: list,
    );
    await guard.invalidate(await guard.codec.sign({'sub': '1', 'jti': 'a'}));
    expect(list.told, {'a': DateTime.utc(9999, 12, 31, 23, 59, 59)});
  });

  test('a token without a jti is revoked as well', () async {
    final app = await worker(
      LocalCoordinatorChannel(createStandardCoordinator()),
    );
    await app.run(() => App.make<Migrator>().run());
    final (named, current, other) = await app.run(() async {
      final user = await TestUser.definition.query().create({
        'name': 'Cy',
        'email': 'cy@x.io',
        'password': 'x',
      });
      final now = Clock.now().millisecondsSinceEpoch ~/ 1000;
      Future<String> issued(int seconds) => Auth.jwtGuard().codec.sign({
        'sub': '${user.authIdentifier}',
        'iat': now - seconds,
        'exp': now + 300,
      });
      return (await issued(0), await issued(1), await issued(2));
    });
    for (final token in [named, current, other]) {
      expect(await accepted(app, token), isTrue);
    }

    await app.run(() => Auth.jwtGuard().invalidate(named));
    await app.run(
      () => Container.current.runScoped('request', (scope) {
        scope.put<Request>(
          Request.fake(headers: {'authorization': 'Bearer $current'}),
        );
        return Auth.jwtGuard().invalidate();
      }),
    );

    expect(await accepted(app, named), isFalse);
    expect(await accepted(app, current), isFalse);
    expect(await accepted(app, other), isTrue);
  });

  test('a token without a jti is revoked whichever of its signatures it '
      'comes with', () async {
    // An ECDSA signature (r, s) has a twin for the same text, (r, n - s).
    final order = BigInt.parse(
      'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
      radix: 16,
    );
    String twin(String token) {
      final [header, payload, signature] = token.split('.');
      final bytes = base64Url.decode(base64Url.normalize(signature));
      final s = bytes
          .skip(32)
          .fold(BigInt.zero, (sum, byte) => (sum << 8) | BigInt.from(byte));
      final other = (order - s).toRadixString(16).padLeft(64, '0');
      return [
        header,
        payload,
        base64Url
            .encode([
              ...bytes.take(32),
              for (var i = 0; i < 64; i += 2)
                int.parse(other.substring(i, i + 2), radix: 16),
            ])
            .replaceAll('=', ''),
      ].join('.');
    }

    final app = await worker(
      LocalCoordinatorChannel(createStandardCoordinator()),
    );
    await app.run(() => App.make<Migrator>().run());
    await app.run(() async {
      final user = await TestUser.definition.query().create({
        'name': 'Cy',
        'email': 'cy@x.io',
        'password': 'x',
      });
      final scalar = List<int>.filled(32, 7);
      final guard = JwtGuard<TestUser>(
        name: 'es256',
        provider: ModelUserProvider<TestUser>(TestUser.definition),
        codec: JwtCodec(
          keys: [
            Es256JwtKey(
              publicKey: es256PublicKeyOf(scalar),
              privateKey: scalar,
            ),
          ],
        ),
        denylist: Auth.jwtGuard().denylist,
      );
      Future<bool> accepted(String token) =>
          Container.current.runScoped('request', (scope) async {
            scope.put<Request>(
              Request.fake(headers: {'authorization': 'Bearer $token'}),
            );
            return await guard.user() != null;
          });
      final now = Clock.now().millisecondsSinceEpoch ~/ 1000;
      final token = await guard.codec.sign({
        'sub': '${user.authIdentifier}',
        'iat': now,
        'exp': now + 300,
      });
      final other = twin(token);
      expect(other, isNot(token));
      expect(await accepted(token), isTrue);
      expect(await accepted(other), isTrue);

      await guard.invalidate(token);
      expect(await accepted(token), isFalse);
      expect(await accepted(other), isFalse);
    });
  });

  test('claims that came with no token and no jti cannot be revoked', () async {
    final app = await worker(
      LocalCoordinatorChannel(createStandardCoordinator()),
    );
    await app.run(() async {
      final guard = Auth.jwtGuard();
      final user = TestUser()..forceFill({'id': 1});
      guard.setUser(user);
      AuthScope.state().setToken(guard.name, const JwtClaims({'sub': '1'}));
      await expectLater(guard.invalidate(), throwsA(isA<JwtException>()));
    });
  });

  test(
    'application keys filling the process cache do not evict a revoked '
    'token (#169)',
    tags: 'security',
    () async {
      final channel = LocalCoordinatorChannel(
        createStandardCoordinator(processCacheMaxEntries: 10),
      );
      final app = await worker(channel);
      await app.run(() => App.make<Migrator>().run());
      final token = await app.run(() async {
        final user = await TestUser.definition.query().create({
          'name': 'Cy',
          'email': 'cy@x.io',
          'password': 'x',
        });
        return Auth.jwtGuard().issue(user);
      });
      await app.run(() => Auth.jwtGuard().invalidate(token));
      await app.run(() async {
        for (var i = 0; i < 11; i++) {
          await Cache.store('process').put('page:$i', i);
        }
        // The LRU process cache did evict: the first page is gone...
        expect(await Cache.store('process').get<int>('page:0'), isNull);
      });
      // ...but the revoked token is still refused.
      expect(await accepted(app, token), isFalse);
    },
  );

  test('a full denylist store evicts expired ids first and warns once '
      'before it drops a live one (#169)', () async {
    final warnings = <String>[];
    final coordinator = createStandardCoordinator(
      jwtDenylistMaxEntries: 2,
      onWarning: warnings.add,
    );
    final store = ProcessStore(
      LocalCoordinatorChannel(coordinator),
      service: ProcessCacheService.jwtDenylistServiceName,
    );
    Clock.freeze();
    addTearDown(Clock.restore);
    await store.put('expired', true, ttl: const Duration(seconds: 1));
    await store.put('a', true, ttl: const Duration(hours: 1));
    Clock.travel(const Duration(seconds: 2));
    await store.put('b', true, ttl: const Duration(hours: 1));
    expect(warnings, isEmpty, reason: 'only an expired id made room');
    expect(await store.get('a'), isTrue);
    await store.put('c', true, ttl: const Duration(hours: 1));
    await store.put('d', true, ttl: const Duration(hours: 1));
    expect(warnings, hasLength(1));
    expect(warnings.single, contains('JWT_DENYLIST_MAX_ENTRIES'));
    final stats = coordinator.stats()['services']! as Map<String, Object?>;
    expect(
      (stats[ProcessCacheService.jwtDenylistServiceName]!
          as Map)['live_evictions'],
      2,
    );
  });
}

final class _Told implements JwtDenylist {
  final Map<String, DateTime> told = {};

  @override
  Future<void> add(String jti, DateTime expiresAt) async =>
      told[jti] = expiresAt;

  @override
  Future<bool> contains(String jti) async => told.containsKey(jti);
}

/// A store of another class than those of the framework.
final class _OwnStore implements CacheStore {
  _OwnStore(this.scope);

  final MemoryStore _inner = MemoryStore();
  int writes = 0;

  @override
  final StateScope scope;

  @override
  Future<Object?> get(String key) => _inner.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) {
    writes++;
    return _inner.put(key, value, ttl: ttl);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
