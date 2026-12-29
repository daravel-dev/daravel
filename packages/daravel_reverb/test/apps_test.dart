import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_reverb/daravel_reverb.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final String secret = 's' * 32;

Application appWith(Map<String, String> env, {ReverbAppsFactory? apps}) {
  final builder =
      Application.configure(
            basePath: Directory.systemTemp.createTempSync('reverb_apps_').path,
          )
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
          .withLogLevel(LogLevel.critical)
          .withMigrations(const [CreateReverbAppsTable()])
          .withBroadcasting(authMiddleware: const []);
  return (apps == null ? builder.withReverb() : builder.withReverb(apps: apps))
      .create();
}

void main() {
  tearDown(travelBack);

  group('config', () {
    test('empty REVERB_APPS: the app of the settings alone', () async {
      final app = appWith({
        'REVERB_APP_ID': '42',
        'REVERB_APP_KEY': 'key-a',
        'REVERB_APP_SECRET': secret,
      });
      await app.boot();
      addTearDown(app.shutdown);
      final provider = ReverbApps.fromEnv(app.container);
      expect(provider, isA<SingleAppProvider>());
      expect((await provider.byKey('key-a'))?.id, '42');
    });

    test('two apps, with the settings app unless listed', () async {
      final listed = jsonEncode([
        {'app_id': '7', 'key': 'key-b', 'secret': secret},
        {'app_id': '8', 'key': 'key-c', 'secret': secret},
      ]);
      final app = appWith({
        'REVERB_APP_ID': '42',
        'REVERB_APP_KEY': 'key-a',
        'REVERB_APP_SECRET': secret,
        'REVERB_APPS': listed,
      });
      await app.boot();
      addTearDown(app.shutdown);
      final provider = ReverbApps.fromEnv(app.container) as ListAppProvider;
      expect(provider.apps.map((a) => a.id), ['42', '7', '8']);
      expect((provider.byKey('key-c'))?.id, '8');
      expect(provider.byId('9'), isNull);

      // Without REVERB_APP_*: only the list.
      final bare = appWith({'REVERB_APPS': listed});
      await bare.boot();
      addTearDown(bare.shutdown);
      final only = ReverbApps.fromEnv(bare.container) as ListAppProvider;
      expect(only.apps.map((a) => a.id), ['7', '8']);
      expect(bare.container.make<BroadcastManager>().server?.relay, isNull);

      // They share their frames and members between servers as well.
      final scaled = appWith({
        'REVERB_APPS': listed,
        'REVERB_SCALING_ENABLED': 'true',
      });
      await scaled.boot();
      addTearDown(scaled.shutdown);
      expect(
        scaled.container.make<BroadcastManager>().server?.relay,
        isA<DatabaseBroadcastRelay>(),
      );
    });
  });

  group('database', () {
    late Application app;
    late DatabaseAppProvider provider;

    setUp(() async {
      app = appWith({
        'REVERB_APPS_PROVIDER': 'database',
        'REVERB_APPS_CACHE_TTL': '60s',
        'REVERB_APP_ID': '42',
        'REVERB_APP_KEY': 'key-a',
        'REVERB_APP_SECRET': secret,
      });
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
      await app.run(
        () => DB.table('reverb_apps').insert({
          'app_id': '7',
          'key': 'key-b',
          'secret': secret,
          'allowed_origins': jsonEncode(['b.example.com']),
          'max_connections': 3,
          'rate_limiting': jsonEncode({'enabled': true, 'max_attempts': 5}),
        }),
      );
      provider = ReverbApps.fromSource(app.container) as DatabaseAppProvider;
    });

    tearDown(() => app.shutdown());

    test('reads a row by key and by id; the settings app needs none', () async {
      final b = (await provider.byKey('key-b'))!;
      expect(b.id, '7');
      expect(b.allowedOrigins, ['b.example.com']);
      expect(b.maxConnections, 3);
      expect(b.rateLimiting?.maxAttempts, 5);
      expect((await provider.byId('7'))?.key, 'key-b');
      expect((await provider.byKey('key-a'))?.id, '42');
      expect(await provider.byKey('key-x'), isNull);
    });

    test('keeps what it read for the TTL, misses too', () async {
      freezeTime();
      expect(await provider.byKey('key-b'), isNotNull);
      expect(await provider.byKey('key-new'), isNull);
      await app.run(() async {
        await DB.table('reverb_apps').where('app_id', '7').delete();
        await DB.table('reverb_apps').insert({
          'app_id': '9',
          'key': 'key-new',
          'secret': secret,
        });
      });
      // Kept: no query per connection.
      expect(await provider.byKey('key-b'), isNotNull);
      expect(await provider.byKey('key-new'), isNull);
      travel(const Duration(seconds: 61));
      expect(await provider.byKey('key-b'), isNull);
      expect((await provider.byKey('key-new'))?.id, '9');
      // forget() reads again at once.
      await app.run(
        () => DB.table('reverb_apps').where('app_id', '9').delete(),
      );
      expect(await provider.byKey('key-new'), isNotNull);
      provider.forget();
      expect(await provider.byKey('key-new'), isNull);
    });

    test('what a lookup read before forget() is not kept after it, a refusal '
        'neither', () async {
      await app.run(
        () => DB.table('reverb_apps').insert({
          'app_id': '8',
          'key': 'key-bad',
          'secret': secret,
          'rate_limiting': 'no json',
        }),
      );
      for (final key in ['key-b', 'key-bad', 'key-none']) {
        // On its way as the row changes and the application says so.
        final before = Future.sync(() => provider.byKey(key));
        provider.forget();
        try {
          await before;
        } on BroadcastAppRefused catch (_) {}
        expect(provider.cached, 0, reason: key);
      }
      // It is told, but not that it lasts.
      final told = <String>[];
      final telling = DatabaseAppProvider(
        app.container.make<DatabaseManager>(),
        onRefused: told.add,
      );
      final refused = Future.sync(() => telling.byKey('key-bad'));
      telling.forget();
      await expectLater(refused, throwsA(isA<BroadcastAppRefused>()));
      expect(told.single, startsWith('Reverb application refused: '));
      // One that began after it is, also when an older one ends later.
      final older = Future.sync(() => provider.byKey('key-b'));
      provider.forget();
      await Future.wait([older, Future.sync(() => provider.byKey('key-b'))]);
      expect(provider.cached, 1);
    });

    test('a key no application can have costs no query and no entry', () async {
      var queries = 0;
      final stop = app.container.make<DatabaseManager>().listen(
        (_) => queries++,
      );
      addTearDown(stop);
      for (final key in [
        '',
        'x' * 129,
        'key b',
        'key/b',
        "key'b",
        'kéy',
        '../key',
      ]) {
        expect(await provider.byKey(key), isNull, reason: key);
        expect(await provider.byId(key), isNull, reason: key);
      }
      expect(queries, 0);
      expect(provider.cached, 0);
      // A valid one is read once, then kept.
      expect(await provider.byKey('key-b'), isNotNull);
      expect(await provider.byKey('key-b'), isNotNull);
      expect(queries, 1);
    });

    test('a refused row is kept for the TTL: told once, thrown again '
        'without a query', () async {
      freezeTime();
      await app.run(
        () => DB.table('reverb_apps').insert({
          'app_id': '8',
          'key': 'key-bad',
          'secret': secret,
          'max_message_size': 0,
        }),
      );
      final told = <String>[];
      final refusing = DatabaseAppProvider(
        app.container.make<DatabaseManager>(),
        onRefused: told.add,
      );
      var queries = 0;
      final stop = app.container.make<DatabaseManager>().listen(
        (_) => queries++,
      );
      addTearDown(stop);
      final refused = throwsA(
        isA<BroadcastAppRefused>().having(
          (e) => e.message,
          'message',
          contains('max_message_size'),
        ),
      );
      for (var i = 0; i < 3; i++) {
        await expectLater(() async => refusing.byKey('key-bad'), refused);
        await expectLater(() async => refusing.byId('8'), refused);
      }
      expect(queries, 2, reason: 'one read by key, one by id');
      expect(told, hasLength(2));
      expect(told.first, contains('reverb_apps row 8'));
      // Corrected, it is served once the TTL is over.
      await app.run(
        () => DB.table('reverb_apps').where('app_id', '8').update({
          'max_message_size': 5000,
        }),
      );
      await expectLater(() async => refusing.byKey('key-bad'), refused);
      travel(const Duration(seconds: 61));
      expect((await refusing.byKey('key-bad'))?.maxMessageSize, 5000);
      expect(told, hasLength(2));
    });

    test('a JSON column that does not parse is a refusal naming it, kept '
        'as the others', () async {
      await app.run(
        () => DB.table('reverb_apps').insert({
          'app_id': '9',
          'key': 'key-list',
          'secret': secret,
          // The form REVERB_APPS takes, not JSON.
          'allowed_origins': 'example.com,app.example.com',
        }),
      );
      final told = <String>[];
      final refusing = DatabaseAppProvider(
        app.container.make<DatabaseManager>(),
        onRefused: told.add,
      );
      var queries = 0;
      final stop = app.container.make<DatabaseManager>().listen(
        (_) => queries++,
      );
      addTearDown(stop);
      final refused = throwsA(
        isA<BroadcastAppRefused>().having(
          (e) => e.message,
          'message',
          allOf(contains('reverb_apps row 9'), contains('"allowed_origins"')),
        ),
      );
      await expectLater(() async => refusing.byKey('key-list'), refused);
      await expectLater(() async => refusing.byKey('key-list'), refused);
      expect(queries, 1);
      expect(told, hasLength(1));
    });

    test('a database fault (the connection missing) is no refused row: '
        'thrown as it is, every time, and told to nobody', () async {
      final told = <String>[];
      final faulty = DatabaseAppProvider(
        app.container.make<DatabaseManager>(),
        connection: 'tenants',
        onRefused: told.add,
      );
      for (var i = 0; i < 2; i++) {
        await expectLater(
          () async => faulty.byKey('key-b'),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains('tenants'),
            ),
          ),
        );
      }
      expect(faulty.cached, 0);
      expect(told, isEmpty);
    });

    test('at most maxEntries lookups are kept, however many keys clients '
        'try', () async {
      freezeTime();
      for (var i = 0; i < 10000; i++) {
        await provider.byKey('random-$i');
      }
      expect(provider.cached, lessThanOrEqualTo(provider.maxEntries));
      // The newest stay; the oldest went first.
      var queries = 0;
      final stop = app.container.make<DatabaseManager>().listen(
        (_) => queries++,
      );
      addTearDown(stop);
      await provider.byKey('random-9999');
      expect(queries, 0);
      await provider.byKey('random-0');
      expect(queries, 1);
      // Past the TTL the expired ones make room before the oldest.
      travel(const Duration(seconds: 61));
      await provider.byKey('fresh');
      expect(provider.cached, 1);
    });
  });
}
