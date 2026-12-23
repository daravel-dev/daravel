@Tags(['integration', 'security'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// Revoked JWTs in the `database` store of a real server. The rules
/// themselves are tested on SQLite in `test/auth/jwt_denylist*`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('JWT denylist (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  group(
    'PostgreSQL',
    () => jwtDenylistDatabaseTests(StoreServer.postgres(url, 'jwt_denylist')),
  );
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void jwtDenylistDatabaseTests(StoreServer server) {
  server.prepare();

  /// What a middleware around the logout does.
  late Future<Response> Function(Future<Response> Function() route) around;
  setUp(() => around = (route) => route());

  Future<Application> boot({
    Map<String, String> env = const {},
    ServerProxy? proxy,
  }) => server.boot(
    env: env,
    proxy: proxy,
    build: (builder) => builder
        .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
        .withRouting(
          apiPrefix: '',
          api: (r) => r
            ..get(
              '/me',
              (_) async => {'id': await Auth.id()},
            ).middleware(['auth:jwt'])
            ..post('/logout', (_) async {
              await Auth.jwtGuard().invalidate();
              return Response.noContent();
            }).middleware([
              'auth:jwt',
              FunctionalMiddleware(
                (request, next) => around(() => next(request)),
              ),
            ]),
        ),
  );

  Future<int> send(Application app, String method, String path, String token) =>
      app
          .handle(
            Request.fake(
              method: method,
              path: path,
              headers: {
                'accept': 'application/json',
                'authorization': 'Bearer $token',
              },
            ),
          )
          .then((response) => response.status);
  Future<int> me(Application app, String token) =>
      send(app, 'GET', '/me', token);
  Future<int> logout(Application app, String token) =>
      send(app, 'POST', '/logout', token);

  Future<String> token(
    Application app,
    String jti, {
    Duration ttl = const Duration(hours: 1),
  }) => app.run(
    () => Auth.jwtGuard().codec.sign({
      'sub': '1',
      'jti': jti,
      'exp': DateTime.now().add(ttl).millisecondsSinceEpoch ~/ 1000,
    }),
  );

  test('a logout holds in every process, for that token alone', () async {
    final apps = [await boot(), await boot()];
    final (a, b) = await apps.first.run(
      () async => (
        await Auth.jwtGuard().issue(const _User(1)),
        await Auth.jwtGuard().issue(const _User(1)),
      ),
    );
    for (final app in apps) {
      expect((await me(app, a), await me(app, b)), (200, 200));
    }
    expect(await logout(apps.first, a), 204);
    for (final app in apps) {
      expect((await me(app, a), await me(app, b)), (401, 200));
    }
    expect(await logout(apps.last, a), 401);
  });

  test('many logouts at once, of one token and of many, all hold', () async {
    final apps = [await boot(), await boot()];
    final tokens = [
      for (var i = 0; i < 40; i++) await token(apps.first, 'many-$i'),
    ];
    // Of one token: each is done, or finds the token revoked.
    final same = await Future.wait([
      for (var i = 0; i < 20; i++) logout(apps[i % 2], tokens.first),
    ]);
    expect(same, everyElement(anyOf(204, 401)));
    expect(same, contains(204));
    expect(await me(apps.last, tokens.first), 401);

    expect(
      await Future.wait([
        for (final (i, token) in tokens.indexed.skip(1))
          logout(apps[i % 2], token),
      ]),
      everyElement(204),
    );
    for (final app in apps) {
      expect(
        await Future.wait([for (final token in tokens) me(app, token)]),
        everyElement(401),
      );
    }
  });

  for (final (zone, env) in [
    ('the usual time zone', const <String, String>{}),
    if (server.otherZone.isNotEmpty) ('another time zone', server.otherZone),
  ]) {
    test(
      'a revocation is kept until its end and no longer, in $zone',
      () async {
        final app = await boot(env: env);
        Future<int> prune() => app.run(
          () => (Cache.store().store as PrunableCacheStore).pruneExpired(),
        );
        await app.run(() async {
          final list = Auth.jwtGuard().denylist!;
          final now = DateTime.now().toUtc();
          await list.add('short', now.add(const Duration(seconds: 2)));
          await list.add('long', now.add(const Duration(hours: 1)));
          await list.add('for good', DateTime.utc(9999, 12, 31, 23, 59, 59));
          for (final jti in ['short', 'long', 'for good']) {
            expect(await list.contains(jti), isTrue, reason: jti);
          }
          // `cache:prune-expired` leaves them alone.
          expect(await prune(), 0);
          expect(await list.contains('short'), isTrue);
          await Future<void>.delayed(const Duration(milliseconds: 3100));
          expect(await list.contains('short'), isFalse);
          await prune();
          // Two rows for each: under the id, and under its hash.
          expect(await DB.table('cache').count(), 4);
          expect(await list.contains('long'), isTrue);
          expect(await list.contains('for good'), isTrue);
        });
      },
    );
  }

  test('a store that is away: a 503, not "not revoked", and a logout is not '
      'answered as done', () async {
    final proxy = await server.proxy();
    final app = await boot(proxy: proxy);
    final revoked = await token(app, 'revoked');
    final good = await token(app, 'good');
    expect(await logout(app, revoked), 204);
    expect((await me(app, revoked), await me(app, good)), (401, 200));

    proxy.away();
    expect((await me(app, revoked), await me(app, good)), (503, 503));
    expect(await logout(app, good), 503);
    await app.run(
      () => expectLater(
        Auth.jwtGuard().invalidate(good),
        throwsA(isA<ServiceUnavailableHttpException>()),
      ),
    );

    proxy.back();
    expect((await me(app, revoked), await me(app, good)), (401, 200));
    expect(await logout(app, good), 204);
    expect(await me(app, good), 401);
  });

  test('so does one that does not answer', () async {
    final proxy = await server.proxy();
    final app = await boot(
      proxy: proxy,
      env: const {'DB_QUERY_TIMEOUT': '1', 'DB_CONNECT_TIMEOUT': '1'},
    );
    final revoked = await token(app, 'revoked');
    expect(await logout(app, revoked), 204);
    proxy.silent = true;
    expect(await me(app, revoked), 503);
  });

  test('an id of any characters and of any length', () async {
    final app = await boot();
    // A key of the table has 255 characters at most, this before the id.
    const prefix = 'daravel_cache_jwt_denylist:';
    for (final (i, jti) in [
      'plain',
      "it's \\ % _ ? \" ; --",
      '\u015ei\u015fli \u6771\u4eac \u{1F375}',
      'tab\tand\nline',
      'a\u0000b',
      '\u{1F375}'.padRight(255 - prefix.length, 'x'),
      'https://id.example/tokens/${'0' * 150}',
      'https://id.example/tokens/${'0' * 1000}',
    ].indexed) {
      final revoked = await token(app, jti);
      // The next in line, to see that it is this one's row that counts.
      final other = await token(app, 'other $i');
      expect((await me(app, revoked), await me(app, other)), (200, 200));
      expect(await logout(app, revoked), 204, reason: jti);
      expect(await me(app, revoked), 401, reason: jti);
      expect(await me(app, other), 200, reason: jti);
    }
  });

  test('a second revocation does not end the first one sooner', () async {
    final app = await boot();
    await app.run(() async {
      final list = Auth.jwtGuard().denylist!;
      final now = DateTime.now().toUtc();
      await list.add('twice', now.add(const Duration(hours: 1)));
      await list.add('twice', now.add(const Duration(seconds: 1)));
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(await list.contains('twice'), isTrue);
      await list.add('longer', now.add(const Duration(seconds: 4)));
      await list.add('longer', now.add(const Duration(hours: 1)));
      await Future<void>.delayed(const Duration(milliseconds: 3100));
      expect(await list.contains('longer'), isTrue);
    });
  });

  test('servers of 1.31 and this one know what the other revoked', () async {
    final app = await boot();
    await app.run(() async {
      final list = Auth.jwtGuard().denylist!;
      final end = DateTime.now().toUtc().add(const Duration(hours: 1));
      // What 1.31 asks for, and what it writes.
      String key(String jti) => 'daravel_cache_jwt_denylist:$jti';
      final store = Cache.store().store;
      for (final jti in [
        'here',
        'h'.padRight(255 - key('').length, 'x'),
        // PostgreSQL has no text with it, so 1.31 has no such row there.
        if (server.connection != 'pgsql') 'a\u0000b',
      ]) {
        await list.add(jti, end);
        expect(await store.get(key(jti)), isTrue, reason: jti);
      }
      await store.put(key('there'), true, ttl: const Duration(hours: 1));
      expect(await list.contains('there'), isTrue);
      expect(await list.contains('nowhere'), isFalse);
    });
  });

  for (final (name, damage) in [
    ('empty', (String _) => ''),
    ('cut off', (String value) => value.substring(0, value.length - 1)),
    ("another program's", (String _) => 'b:1;'),
  ]) {
    test('a revocation whose row is $name still holds', () async {
      final app = await boot();
      final revoked = await token(app, 'revoked');
      expect(await logout(app, revoked), 204);
      await app.run(() async {
        final value = (await DB.table('cache').first())!['value']! as String;
        await DB.table('cache').update({'value': damage(value)});
      });
      expect(await me(app, revoked), 401);
      expect(await me(app, await token(app, 'good')), 200);
    });
  }

  group('in a transaction of the application', () {
    test('a logout holds once it committed', () async {
      final apps = [await boot(), await boot()];
      final gone = await token(apps.first, 'gone');
      around = (route) => DB.transaction(() async {
        await DB.table('orders').insert({'item': 'last'});
        return route();
      });
      expect(await logout(apps.first, gone), 204);
      expect(
        (await me(apps.first, gone), await me(apps.last, gone)),
        (401, 401),
      );
    });

    test('one that is rolled back is not answered as done, and can be sent '
        'again', () async {
      final apps = [await boot(), await boot()];
      final kept = await token(apps.first, 'kept');
      around = (route) => DB.transaction(() async {
        await route();
        throw const HttpException(500, 'after the logout');
      });
      expect(await logout(apps.first, kept), 500);
      expect(await me(apps.last, kept), 200);
      around = (route) => route();
      expect(await logout(apps.first, kept), 204);
      expect(await me(apps.last, kept), 401);
    });

    test('of two logouts at once, one in a transaction, each holds', () async {
      final apps = [await boot(), await boot()];
      final gone = await token(apps.first, 'gone');
      final done = Completer<void>();
      final end = Completer<void>();
      around = (route) => DB.transaction(() async {
        await route();
        done.complete();
        await end.future;
        throw const HttpException(500, 'after the logout');
      });
      final first = logout(apps.first, gone);
      await done.future;
      around = (route) => route();
      // Waits for the row the transaction holds, and is not undone with it.
      final second = logout(apps.last, gone);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      end.complete();
      expect(await first, 500);
      expect(await second, 204);
      expect(
        (await me(apps.first, gone), await me(apps.last, gone)),
        (401, 401),
      );
    });
  });
}

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
