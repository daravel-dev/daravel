import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Clock {
  Clock(this.label);
  final String label;
}

final class Cache {
  Cache(this.clock);
  final Clock clock;
}

final class _ClockProvider extends ServiceProvider {
  const _ClockProvider(this.log);
  final List<String> log;

  @override
  void register(Container container) {
    log.add('clock.register');
    container.singleton<Clock>((_) => Clock('wall'));
  }

  @override
  Future<void> boot(Container container) async {
    log.add('clock.boot');
  }
}

final class _CacheProvider extends DeferredServiceProvider {
  const _CacheProvider(this.log);
  final List<String> log;

  @override
  List<Type> get provides => const [Cache];

  @override
  void registerDeferred(Container container) {
    log.add('cache.register');
    container.singleton<Cache>((c) => Cache(c.make<Clock>()));
  }

  @override
  Future<void> boot(Container container) async {
    log.add('cache.boot');
  }
}

/// Boots until [open] ends.
final class _SlowProvider extends ServiceProvider {
  _SlowProvider(this.open) {
    open.ignore();
  }

  final Future<void> open;
  final Completer<void> started = Completer<void>();
  bool booted = false;

  @override
  void register(Container container) {}

  @override
  Future<void> boot(Container container) async {
    started.complete();
    await open;
    booted = true;
  }
}

ApplicationBuilder _builder(Map<String, String> env) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env});

void main() {
  tearDown(() => Container.setRoot(null));

  test('what an earlier withJobs configured stays', () async {
    final configured = <String>[];
    final app = _builder({})
        .withJobs(const [], configure: (_) => configured.add('first'))
        .withJobs(const [])
        .withJobs(const [], configure: (_) => configured.add('third'))
        .create();
    addTearDown(app.shutdown);
    await app.boot();
    expect(configured, ['first', 'third']);
  });

  test('the listeners, tasks and limits of an earlier call stay', () async {
    final heard = <String>[];
    final app = _builder({})
        .withEvents((events) => events.listen<_Paid>((_) => heard.add('app')))
        .withEvents(
          (events) => events.listen<_Paid>((_) => heard.add('payments')),
        )
        .withSchedule((schedule) => schedule.call(() {}).daily().named('a'))
        .withSchedule((schedule) => schedule.call(() {}).daily().named('b'))
        .withRateLimits(
          (limiter) => limiter.define('a', (_) => Limit.perMinute(1)),
        )
        .withRateLimits(
          (limiter) => limiter.define('b', (_) => Limit.perMinute(1)),
        )
        .create();
    addTearDown(app.shutdown);
    await app.boot();
    await app.container.make<EventDispatcher>().dispatch(_Paid());
    final limiter = app.container.make<RateLimiter>();
    expect(
      (
        heard: heard.join(' '),
        tasks: [
          for (final task in app.container.make<Schedule>().tasks) task.name,
        ].join(' '),
        limits: [
          for (final name in ['a', 'b'])
            if (limiter.hasLimiter(name)) name,
        ].join(' '),
      ),
      (heard: 'app payments', tasks: 'a b', limits: 'a b'),
    );
  });

  for (final (name, value) in [
    ('UPSTREAM_SHADOW_SAMPLE', '0,01'),
    ('UPSTREAM_SHADOW_SAMPLE', '1%'),
    ('UPSTREAM_SHADOW_SAMPLE', 'NaN'),
    ('UPSTREAM_SHADOW_MAX_CONCURRENCY', 'many'),
  ]) {
    test('$name=$value is refused, not taken for unset', () async {
      final app = _builder({'UPSTREAM_SHADOW_SAMPLE': '1', name: value})
          .withUpstream(url: 'http://127.0.0.1:1')
          .create();
      addTearDown(app.shutdown);
      await expectLater(
        app.boot(),
        throwsA(isA<Exception>().having((e) => '$e', 'text', contains(name))),
      );
    });
  }

  // The second is read with a sample above 0 only.
  for (final sample in ['', '1']) {
    test(
      'empty shadow settings are unset, with the sample "$sample"',
      () async {
        final app = _builder({
          'UPSTREAM_SHADOW_SAMPLE': sample,
          'UPSTREAM_SHADOW_MAX_CONCURRENCY': '',
        }).withUpstream(url: 'http://127.0.0.1:1').create();
        addTearDown(app.shutdown);
        await app.boot();
      },
    );
  }

  group('two applications in one isolate (#889)', () {
    Application? appOf() => Container.currentOrNull?.make<Application>();

    test('each resolves its own bindings in its zone, and the shutdown of '
        'the second gives the root back to the first', () async {
      final first = _builder({}).create();
      final second = _builder({}).create();
      await first.boot();
      expect(appOf(), same(first));
      await second.boot();
      // Outside any zone, the root is the one booted last.
      expect(appOf(), same(second));
      expect(await first.run(appOf), same(first));
      expect(await second.run(appOf), same(second));
      await second.shutdown();
      expect(Container.rootOrNull, same(first.container));
      expect(appOf(), same(first));
      expect(await first.run(appOf), same(first));
      await first.shutdown();
      expect(Container.rootOrNull, isNull);
    });

    test('the first shut down first leaves the second the root', () async {
      final first = _builder({}).create();
      final second = _builder({}).create();
      await first.boot();
      await second.boot();
      await first.shutdown();
      expect(appOf(), same(second));
      expect(await second.run(appOf), same(second));
      await second.shutdown();
      expect(Container.rootOrNull, isNull);
    });

    test('an application whose container was already the root is the '
        'root once, and none after its shutdown', () async {
      final app = _builder({}).create();
      Container.setRoot(app.container);
      await app.boot();
      expect(Container.rootOrNull, same(app.container));
      await app.shutdown();
      expect(Container.rootOrNull, isNull);
    });

    test('setRoot replaces every root: an application shut down later '
        'brings none back', () async {
      final first = _builder({}).create();
      final second = _builder({}).create();
      await first.boot();
      await second.boot();
      Container.setRoot(null);
      expect(Container.rootOrNull, isNull);
      await second.shutdown();
      expect(Container.rootOrNull, isNull, reason: 'not the first again');
      final other = Container();
      Container.setRoot(other);
      await first.shutdown();
      expect(Container.rootOrNull, same(other));
    });
  });

  group('Application.overrideEnv', () {
    test('wins over withEnv and the environment, and the config checks at '
        'boot see it', () async {
      final seen = <String?>[];
      final app = _builder({'APP_NAME': 'builder', 'APP_SPARE': 'builder'})
          .withConfigCheck((env, config) {
            seen.add(env.maybeString('APP_NAME'));
            return const <ConfigIssue>[];
          })
          .create();
      app.overrideEnv({'APP_NAME': 'host'});
      app.overrideEnv({'DB_IDLE_TRANSACTION_TIMEOUT': '9'});
      await app.boot();
      addTearDown(app.shutdown);
      expect(app.env.maybeString('APP_NAME'), 'host');
      expect(app.env.maybeString('APP_SPARE'), 'builder');
      expect(seen, ['host']);
      expect(
        app.config
            .section<DatabaseConfig>()
            .connections['pgsql']!
            .options['idle_transaction_timeout'],
        '9',
      );
    });

    test('is refused once boot was called', () async {
      final app = _builder({}).create();
      final booting = app.boot();
      expect(() => app.overrideEnv({'A': 'b'}), throwsStateError);
      await booting;
      addTearDown(app.shutdown);
      expect(() => app.overrideEnv({'A': 'b'}), throwsStateError);
    });

    test('stays with its application, not the builder', () async {
      final builder = _builder({});
      final first = builder.create()..overrideEnv({'APP_NAME': 'first'});
      final second = builder.create();
      await first.boot();
      addTearDown(first.shutdown);
      Container.setRoot(null);
      await second.boot();
      addTearDown(second.shutdown);
      expect(first.env.maybeString('APP_NAME'), 'first');
      expect(second.env.maybeString('APP_NAME'), isNot('first'));
    });
  });

  test(
    'providers register before any boot; deferred ones register lazily',
    () async {
      final log = <String>[];
      final app = _builder({})
          .withProviders([_CacheProvider(log), _ClockProvider(log)])
          .create();
      await app.boot();

      expect(log, ['clock.register', 'clock.boot']);
      expect(app.container.bound<Cache>(), isTrue);

      final cache = app.container.make<Cache>();
      expect(log, ['clock.register', 'clock.boot', 'cache.register']);
      expect(cache.clock.label, 'wall');
      expect(identical(cache, app.container.make<Cache>()), isTrue);
      await app.shutdown();
    },
  );

  test('boot is idempotent and freezes configuration', () async {
    final app = _builder({'APP_NAME': 'Frozen'}).create();
    await Future.wait([app.boot(), app.boot()]);
    expect(app.booted, isTrue);
    expect(app.config.frozen, isTrue);
    expect(
      () => app.config.set('app.name', 'x'),
      throwsA(isA<ConfigException>()),
    );
    await app.run(() async => expect(Config.get<String>('app.name'), 'Frozen'));
    await app.shutdown();
  });

  test('requests that come during the boot wait for its end', () async {
    final open = Completer<void>();
    final provider = _SlowProvider(open.future);
    final app = _builder({})
        .withProviders([provider])
        .withRouting(api: (router) => router.get('/up', (_) => provider.booted))
        .create();
    addTearDown(app.shutdown);
    var answered = 0;
    Future<String> ask() async {
      final response = await app.handle(Request.fake(path: '/api/up'));
      answered++;
      return utf8.decode(await response.bodyBytes());
    }

    final first = ask();
    await provider.started.future;
    final second = ask();
    await pumpEventQueue();
    expect(answered, 0);
    expect(app.booted, isFalse);

    open.complete();
    expect(await Future.wait([first, second]), ['true', 'true']);
    expect(await ask(), 'true');
  });

  test('a boot that failed refuses every request with its error', () async {
    final app = _builder({})
        .withProviders([_SlowProvider(Future.error(StateError('no boot')))])
        .create();
    for (var i = 0; i < 2; i++) {
      await expectLater(
        app.handle(Request.fake(path: '/api/up')),
        throwsA(isA<StateError>().having((e) => e.message, '', 'no boot')),
      );
      expect(app.booted, isFalse);
    }
    await app.shutdown();
    await expectLater(
      app.handle(Request.fake(path: '/api/up')),
      throwsStateError,
    );
  });

  test('shutdown is safe before boot, as a failed setUp leaves it', () async {
    // A test's tearDown shuts down an application whose boot timed out or
    // threw: that must not hide the real failure behind its own error.
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .create();
    await app.shutdown();
    expect(app.booted, isFalse);
  });

  test(
    'debug mode in production aborts the boot unless explicitly allowed',
    () async {
      final strict = _builder({'APP_ENV': 'production', 'APP_DEBUG': 'true'})
          .create();
      await expectLater(strict.boot(), throwsA(isA<ConfigException>()));

      final allowed = _builder({
        'APP_ENV': 'production',
        'APP_DEBUG': 'true',
        'APP_ALLOW_DEBUG_IN_PRODUCTION': 'true',
      }).create();
      await allowed.boot();
      expect(allowed.exceptions.debug, isTrue);
      await allowed.shutdown();
    },
  );

  test('APP_KEY and DB_CONNECTION are validated', () async {
    final badKey = _builder({'APP_KEY': 'not-base64'}).create();
    await expectLater(badKey.boot(), throwsA(isA<ConfigException>()));

    final shortKey = _builder({'APP_KEY': 'base64:AAAA'}).create();
    await expectLater(shortKey.boot(), throwsA(isA<ConfigException>()));

    final badDb = _builder({'DB_CONNECTION': 'oracle'}).create();
    await expectLater(badDb.boot(), throwsA(isA<ConfigException>()));

    final good = _builder({
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
    }).create();
    await good.boot();
    await good.shutdown();
  });

  test('withConfig registers a section under its own type', () async {
    final app = _builder({'BILLING_CURRENCY': 'EUR'})
        .withConfig(_BillingConfig.fromEnv)
        .create();
    await app.boot();
    // section<T>() found nothing before: it was stored as ConfigSection.
    expect(app.config.section<_BillingConfig>().currency, 'EUR');
    expect(app.config.get<String>('billing.currency'), 'EUR');
    await app.shutdown();
  });

  test('custom config checks participate in validation', () async {
    final app = _builder({})
        .withConfigCheck(
          (env, config) => [
            if (!env.has('PAYMENT_KEY'))
              const ConfigIssue(ConfigIssueLevel.error, 'PAYMENT_KEY missing'),
          ],
        )
        .create();
    await expectLater(
      app.boot(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('PAYMENT_KEY'),
        ),
      ),
    );
  });

  test(
    'serving an in-memory SQLite database on several isolates is refused',
    () async {
      final app = _builder({}).create();
      await app.boot();
      await expectLater(
        app.serve(options: const ServeOptions(isolates: 4, port: 0)),
        throwsA(isA<ConfigException>()),
      );
      await app.shutdown();
    },
  );
}

final class _BillingConfig implements ConfigSection {
  const _BillingConfig(this.currency);

  factory _BillingConfig.fromEnv(Env env) =>
      _BillingConfig(env.string('BILLING_CURRENCY', 'IDR'));

  final String currency;

  @override
  String get key => 'billing';

  @override
  Map<String, Object?> toMap() => {'currency': currency};
}

final class _Paid {}
