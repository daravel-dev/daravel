import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final String _key =
    'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}';
final String _old =
    'base64:${base64.encode(List<int>.generate(32, (i) => i + 9))}';

ApplicationBuilder _builder(Map<String, String> env) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env});

/// A port nothing listens on now.
Future<int> _freePort() async {
  final socket = await ServerSocket.bind('127.0.0.1', 0);
  final port = socket.port;
  await socket.close();
  return port;
}

void main() {
  tearDown(() => Container.setRoot(null));

  group('AppConfig: APP_KEY and APP_PREVIOUS_KEYS (#350)', () {
    test('are app.key and app.previous_keys, as in config/app.php', () async {
      final app = _builder({'APP_KEY': _key, 'APP_PREVIOUS_KEYS': ' $_old ,, '})
          .create();
      await app.boot();
      await app.run(() async {
        expect(Config.get<String>('app.key', ''), _key);
        expect(Config.section<AppConfig>().appKey, _key);
        expect(Config.get<List<Object?>>('app.previous_keys'), [_old]);
        expect(Config.section<AppConfig>().previousKeys, [_old]);
        expect(
          () => Config.section<AppConfig>().previousKeys.add('x'),
          throwsUnsupportedError,
        );
        // The section's own name is still `app`.
        expect(Config.section<AppConfig>().key, 'app');
      });
      await app.shutdown();
    });

    test('are empty when unset', () {
      final config = AppConfig.fromEnv(Env.fromMap(const {}));
      expect(config.appKey, '');
      expect(config.previousKeys, isEmpty);
      expect(config.toMap()['key'], '');
      expect(config.toMap()['previous_keys'], isEmpty);
    });

    test('toString names every setting but not the keys', () {
      final config = AppConfig.fromEnv(
        Env.fromMap({
          'APP_NAME': 'Shop',
          'APP_KEY': _key,
          'APP_PREVIOUS_KEYS': _old,
        }),
      );
      final text = '$config';
      expect(text, contains('Shop'));
      expect(text, contains('key: [redacted]'));
      expect(text, contains('previous_keys: [1 redacted]'));
      expect(text, isNot(contains(_key.substring(7))));
      expect(text, isNot(contains(_old.substring(7))));
      final unset = '${AppConfig.fromEnv(Env.fromMap(const {}))}';
      expect(unset, contains('key: [empty]'));
      expect(unset, contains('previous_keys: []'));
    });
  });

  group('Config.get on a key no section defines (#350)', () {
    test('reports it once per key through onUndefinedKey', () {
      final reported = <String>[];
      final config = ConfigRepository()
        ..onUndefinedKey = ((key, _) => reported.add(key))
        ..register(AppConfig.fromEnv(Env.fromMap(const {})))
        ..set('services.mail.token', 'abc')
        ..set('services.mail.domain', null);
      expect(config.get<String>('app.demo_password', 'password'), 'password');
      expect(config.get<String>('app.demo_password', 'password'), 'password');
      expect(config.get<String?>('billing.currency'), isNull);
      expect(config.get<String>('app.name.first', 'x'), 'x');
      expect(reported, [
        'app.demo_password',
        'billing.currency',
        'app.name.first',
      ]);
    });

    test('is quiet for defined keys, null values, has() and without a '
        'listener', () {
      final reported = <String>[];
      final config = ConfigRepository()
        ..onUndefinedKey = ((key, _) => reported.add(key))
        ..register(AppConfig.fromEnv(Env.fromMap(const {})))
        ..set('services.mail.domain', null);
      expect(config.get<String>('app.name'), 'Daravel');
      expect(config.get<String?>('services.mail.domain'), isNull);
      expect(config.get<String>('services.mail.domain', 'd'), 'd');
      expect(
        config.get<Map<String, Object?>>('services'),
        isA<Map<String, Object?>>(),
      );
      expect(config.has('nothing.here'), isFalse);
      expect(reported, isEmpty);
      // No listener: nothing to call, the fallback as before.
      expect(ConfigRepository().get<String>('a.b', 'c'), 'c');
    });

    test('tracks at most undefinedKeyLimit keys, then says so once', () {
      final reported = <(String, bool)>[];
      final config = ConfigRepository()
        ..onUndefinedKey = ((key, limit) => reported.add((key, limit)))
        ..set('defined', null);
      const limit = ConfigRepository.undefinedKeyLimit;
      expect(config.get<String?>('defined'), isNull, reason: 'tracked too');
      for (var i = 0; i < limit - 1; i++) {
        config.get<String?>('missing.$i');
      }
      expect(reported, hasLength(limit - 1));
      expect(reported.every((r) => !r.$2), isTrue);
      config
        ..get<String?>('missing.0') // tracked: not again
        ..get<String?>('defined') // full, but defined: not reported
        ..get<String?>('over.1')
        ..get<String?>('over.2');
      expect(reported, hasLength(limit));
      expect(reported.last, ('over.1', true));
    });

    test('an undotted key is reported too', () {
      final reported = <String>[];
      ConfigRepository()
        ..onUndefinedKey = ((key, _) => reported.add(key))
        ..get<String?>('services');
      expect(reported, ['services']);
    });

    test('a booted application warns through its logger, once', () async {
      final app = _builder({}).create();
      await app.boot();
      await app.run(() async {
        final spy = Log.spy();
        expect(Config.get<String>('app.demo_password', 'password'), 'password');
        expect(Config.get<String>('app.demo_password', 'password'), 'password');
        expect(Config.get<String>('app.name'), 'Daravel');
        final warnings = spy.matching(LogLevel.warning, 'app.demo_password');
        expect(warnings, hasLength(1));
        expect(warnings.single.message, contains('no configuration section'));
        expect(spy.records, hasLength(1));
      });
      await app.shutdown();
    });

    test('a section the application registered is defined', () async {
      final app = _builder({}).withConfig(_Billing.fromEnv).create();
      await app.boot();
      await app.run(() async {
        final spy = Log.spy();
        expect(Config.get<String>('billing.currency'), 'IDR');
        expect(Config.get<String?>('billing.coupon'), isNull);
        expect(spy.records, isEmpty);
      });
      await app.shutdown();
    });
  });

  group('APP_KEY in production (#350)', () {
    test('the boot says what to run for an APP_KEY that cannot be used: '
        'key:generate alone keeps the one that is there', () async {
      for (final key in ['not-base64', 'base64:AAAA', 'base64:%%%']) {
        await expectLater(
          _builder({'APP_KEY': key}).create().boot(),
          throwsA(
            isA<ConfigException>().having(
              (error) => error.message,
              'message',
              contains('`dartisan key:generate --force`'),
            ),
          ),
          reason: key,
        );
      }
    });

    test('a production server does not start without APP_KEY', () async {
      final app = _builder({'APP_ENV': 'production'}).create();
      final port = await _freePort();
      await expectLater(
        app.serve(
          options: ServeOptions(host: '127.0.0.1', port: port),
          onStarted: (_) => fail('bound before refusing'),
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('APP_KEY'), contains('dartisan key:generate')),
          ),
        ),
      );
      // Nothing was bound, not even for a moment that onStarted misses.
      await (await ServerSocket.bind('127.0.0.1', port)).close();
      await app.shutdown();
    });

    for (final (isolates, processes) in [(1, 1), (2, 1), (1, 2)]) {
      test('nor through serveWith, with $isolates isolate(s) and '
          '$processes process(es)', () async {
        Application? built;
        await expectLater(
          Application.serveWith(
            () =>
                built = _builder({'APP_ENV': 'production', 'APP_KEY': ''})
                    .create(),
            host: '127.0.0.1',
            port: 0,
            isolates: isolates,
            processes: processes,
          ),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains('APP_KEY'),
            ),
          ),
        );
        await built?.shutdown();
      });
    }

    test('a production boot without serving still works and warns', () async {
      // `dartisan migrate`, `db:seed`, `about`, `doctor` in a deploy
      // pipeline boot without serving.
      final app = _builder({'APP_ENV': 'production'}).create();
      final issues = ConfigValidator().validate(
        Env.fromMap(const {'APP_ENV': 'production'}),
        ConfigRepository()..register(
          AppConfig.fromEnv(Env.fromMap(const {'APP_ENV': 'production'})),
        ),
      );
      expect(issues.where((i) => i.isError), isEmpty);
      expect(
        issues.single.message,
        allOf(contains('APP_KEY is not set'), contains('production')),
      );
      await app.boot();
      expect(app.booted, isTrue);
      await app.shutdown();
    });

    test('a broadcasting-only server needs it only to answer '
        '/broadcasting/auth', () async {
      final pusherOnly = _builder({'APP_ENV': 'production'}).create()
        ..serveBroadcastingOnly();
      await pusherOnly.serve(
        options: const ServeOptions(host: '127.0.0.1', port: 0),
        onStarted: (engine) => unawaited(engine.stop()),
      );
      await pusherOnly.shutdown();

      final withAuth = _builder({'APP_ENV': 'production'}).create()
        ..serveBroadcastingOnly(auth: true);
      await expectLater(
        withAuth.serve(
          options: const ServeOptions(port: 0),
          onStarted: (_) => fail('bound before refusing'),
        ),
        throwsA(isA<ConfigException>()),
      );
      await withAuth.shutdown();
    });

    test('outside production a server starts without APP_KEY', () async {
      final app = _builder({'APP_ENV': 'local'}).create();
      await app.serve(
        options: const ServeOptions(host: '127.0.0.1', port: 0),
        onStarted: (engine) => unawaited(engine.stop()),
      );
      await app.shutdown();
    });

    test('a production server with APP_KEY starts', () async {
      final app = _builder({'APP_ENV': 'production', 'APP_KEY': _key}).create();
      await app.serve(
        options: const ServeOptions(host: '127.0.0.1', port: 0),
        onStarted: (engine) => unawaited(engine.stop()),
      );
      await app.shutdown();
    });
  });
}

final class _Billing implements ConfigSection {
  const _Billing(this.currency);

  factory _Billing.fromEnv(Env env) =>
      _Billing(env.string('BILLING_CURRENCY', 'IDR'));

  final String currency;

  @override
  String get key => 'billing';

  @override
  Map<String, Object?> toMap() => {'currency': currency, 'coupon': null};
}
