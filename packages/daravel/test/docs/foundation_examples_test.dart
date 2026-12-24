// Code samples of the foundation pages of the guide (architecture.md,
// configuration.md, localization.md, security.md). Regions marked
// `#region name` are copied into the guides by
// `dart run tool/docs/generate.dart`, so they compile, and the tests below
// run them.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

// -- The services the container examples bind -------------------------------

abstract interface class PaymentGateway {}

final class StripeGateway implements PaymentGateway {
  StripeGateway(this.env);
  final Env env;
}

final class ExchangeRates {
  int refreshed = 0;
  Future<void> refresh() async => refreshed++;
}

final class OrderService {
  OrderService(this.gateway, this.logger);
  final StripeGateway gateway;
  final Logger logger;
}

final class RequestAudit {
  RequestAudit(this.request);
  final Request request;
}

// #region architecture-provider
final class BillingServiceProvider extends ServiceProvider {
  const BillingServiceProvider();

  @override
  void register(Container container) {
    container.singleton<PaymentGateway>((c) => StripeGateway(c.make<Env>()));
  }

  @override
  Future<void> boot(Container container) async {
    // Every provider has registered; resolving is safe here.
  }
}
// #endregion architecture-provider

// #region architecture-provider-shutdown
final class ExchangeRateServiceProvider extends ServiceProvider {
  Timer? _refresh;

  @override
  void boot(Container container) {
    _refresh = Timer.periodic(
      const Duration(minutes: 5),
      (_) => unawaited(container.make<ExchangeRates>().refresh()),
    );
  }

  @override
  void shutdown(Container container) => _refresh?.cancel();
}
// #endregion architecture-provider-shutdown

final class SearchClient {
  bool closed = false;
  Future<void> close() async => closed = true;
}

final class AuditTrail {
  AuditTrail(this.client);
  final SearchClient client;
  bool? flushedOpen;
  Future<void> flush() async => flushedOpen = !client.closed;
}

ApplicationBuilder withSearch(ApplicationBuilder app) => app
    .withBindings((c) {
      c.singleton((c) => SearchClient());
      c.singleton((c) => AuditTrail(c()));
    })
    // #region architecture-shutdown
    // bootstrap/app.dart
    .withShutdown((c) async => c.resolved<AuditTrail>()?.flush())
    .withShutdown(
      (c) async => c.resolved<SearchClient>()?.close(),
      phase: ShutdownPhase.close,
    )
// #endregion architecture-shutdown
;

// #region architecture-inject
final class OrderController {
  OrderController({OrderService? orders}) : orders = orders ?? inject();
  final OrderService orders; // a fake in unit tests
}
// #endregion architecture-inject

// #region architecture-singleton-scope
/// A singleton: it keeps the container, not this request's audit.
final class Invoices {
  Invoices(this._container);
  final Container _container;

  String paidBy() => _container.make<RequestAudit>().request.ip;
}

// .withBindings((c) => c.singleton(Invoices.new))
// #endregion architecture-singleton-scope

// #region config-section
final class BillingConfig implements ConfigSection {
  BillingConfig(this.currency, this.trialDays);

  factory BillingConfig.fromEnv(Env env) => BillingConfig(
    env.string('BILLING_CURRENCY', 'IDR'),
    env.integer('BILLING_TRIAL_DAYS', 14),
  );

  final String currency;
  final int trialDays;

  @override
  String get key => 'billing';

  @override
  Map<String, Object?> toMap() => {
    'currency': currency,
    'trial_days': trialDays,
  };
}
// #endregion config-section

/// The configuration page's reads.
(AppConfig, String?, String) readConfig() {
  // #region config-read
  final app = Config.section<AppConfig>(); // typed
  final name = Config.get<String>('app.name'); // dot notation, like config()
  final key = Config.get<String>('app.key'); // APP_KEY, as config('app.key')
  // #endregion config-read
  return (app, name, key);
}

/// The localization page's calls, in the current locale.
({String welcome, String login, String left, String failed, bool known})
translating() {
  // #region localization-trans
  final welcome = trans('exam.welcome', {'name': 'teo'}); // Welcome, teo!
  final login = trans('Log in'); // Masuk, when the locale is id
  final left = transChoice('exam.minutes', 5); // 5 minutes left
  final failed = Lang.get('auth.failed', {}, 'id'); // in a given locale
  final known = Lang.has('exam.welcome'); // true
  // #endregion localization-trans
  return (
    welcome: welcome,
    login: login,
    left: left,
    failed: failed,
    known: known,
  );
}

void webRoutes(Router router) {
  // #region security-nonce
  router.get(
    '/',
    (request) =>
        Response.html('<script nonce="${request.cspNonce}">start()</script>'),
  );
  // #endregion security-nonce
  router.get('/api/status', (_) => {'ok': true});
  router.get('/ip', (request) => {'ip': request.ip});
  router.get('/welcome', (_) => trans('exam.welcome', {'name': 'teo'}));
  router.get('/audit', (request) {
    final audit = inject<RequestAudit>();
    return {
      'same': identical(audit, inject<RequestAudit>()),
      'request': identical(audit.request, request),
    };
  });
}

/// The global middleware of the security and localization pages.
void globalMiddleware(MiddlewareRegistry middleware) {
  // #region security-trust-proxies
  // bootstrap/app.dart
  middleware.use([
    TrustProxiesMiddleware(
      proxies: ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'],
      // What nginx sets with the usual proxy_set_header lines.
      headers: {ForwardedHeader.forwardedFor, ForwardedHeader.forwardedProto},
    ),
  ]);
  // #endregion security-trust-proxies

  // #region security-csp
  // bootstrap/app.dart
  final csp = Csp()
    ..defaultSrc(['self'])
    ..scriptSrc(['self', Csp.nonce]) // the request's 'nonce-...'
    ..styleSrc(['self', 'unsafe-inline'])
    ..imgSrc(['self', 'data:'])
    ..connectSrc(['self'])
    ..formAction(['self', 'https://pay.example.com'])
    ..frameAncestors(['none'])
    ..baseUri(['none']);

  middleware.use([SecurityHeadersMiddleware(contentSecurityPolicy: csp)]);
  // #endregion security-csp

  // #region localization-middleware
  // bootstrap/app.dart, in withMiddleware
  middleware.use(const [
    SetLocaleMiddleware(supported: ['en', 'id']),
  ]);
  // #endregion localization-middleware
}

Application createApp(String basePath) =>
    Application.configure(basePath: basePath)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'Exam',
          'APP_KEY': Encrypter.generateKey(),
          'DB_DATABASE': ':memory:',
          'BILLING_TRIAL_DAYS': '30',
        })
        .withLogLevel(LogLevel.critical)
        .withProviders(const [BillingServiceProvider()])
        // #region architecture-bindings
        // bootstrap/app.dart
        .withBindings((c) {
          c.singleton((c) => StripeGateway(c())); // c() → Env
          c.singleton((c) => OrderService(c(), c())); // → StripeGateway, Logger
          c.scoped((c) => RequestAudit(c())); // → this request
        })
        // #endregion architecture-bindings
        // #region config-register
        .withConfig(BillingConfig.fromEnv)
        // #endregion config-register
        // #region localization-lines
        .withTranslations({
          'en': {
            'auth': {'failed': 'These credentials do not match our records.'},
            'exam.welcome': 'Welcome, :name!',
            'exam.minutes': '{1} :count minute left|[2,*] :count minutes left',
          },
          'id': {
            'auth.failed': 'Kredensial ini tidak cocok dengan data kami.',
            'exam.welcome': 'Selamat datang, :name!',
            'exam.minutes': ':count menit tersisa',
          },
        })
        // #endregion localization-lines
        .withMiddleware(globalMiddleware)
        .withRouting(web: webRoutes)
        .create();

void main() {
  test('a singleton that keeps the container asks in each request', () async {
    final c = Container()
      ..scoped((c) => RequestAudit(c()))
      ..singleton(Invoices.new);
    for (final ip in ['10.0.0.1', '10.0.0.2']) {
      await c.runScoped('request', (scope) {
        scope.put<Request>(Request.fake(ip: ip));
        expect(c.make<Invoices>().paidBy(), ip);
      });
    }
  });

  late Directory base;
  late Application app;
  late TestClient client;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_foundation_docs');
    Directory('${base.path}/lang').createSync();
    File('${base.path}/lang/id.json').writeAsStringSync(
      jsonEncode({
        'Log in': 'Masuk',
        'Forgot your password?': 'Lupa kata sandi?',
      }),
    );
    app = createApp(base.path);
    await app.boot();
    client = TestClient(app);
  });
  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  group('architecture.md', () {
    // #region architecture-singleton-check
    test('no singleton takes what belongs to one request', () async {
      final failed = await app.buildSingletons();
      expect(failed.values.whereType<ScopeRequiredException>(), isEmpty);
    });
    // #endregion architecture-singleton-check

    test('withShutdown writes what is left before it closes the '
        'client', () async {
      final search = withSearch(
        Application.configure(basePath: base.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical),
      ).create();
      await search.boot();
      final audit = search.container.make<AuditTrail>();
      await search.shutdown();
      expect(audit.flushedOpen, isTrue);
      expect(audit.client.closed, isTrue);
    });

    test('a provider stops at shutdown what it started at boot', () async {
      final timers = <Timer>[];
      await runZoned(
        () async {
          final rates = Application.configure(basePath: base.path)
              .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
              .withLogLevel(LogLevel.critical)
              .withBindings((c) => c.instance(ExchangeRates()))
              .withProviders([ExchangeRateServiceProvider()])
              .create();
          await rates.boot();
          expect(timers.single.isActive, isTrue);
          await rates.shutdown();
          expect(timers.single.isActive, isFalse);
        },
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, tick) {
            final timer = parent.createPeriodicTimer(zone, period, tick);
            if (period == const Duration(minutes: 5)) {
              timers.add(timer);
            }
            return timer;
          },
        ),
      );
    });

    test('the provider binds the gateway as a singleton', () async {
      await app.run(() {
        final gateway = App.make<PaymentGateway>();
        expect(gateway, isA<StripeGateway>());
        expect(App.make<PaymentGateway>(), same(gateway));
      });
    });

    test('withBindings resolves the arguments from the container, and '
        'inject() does the same in application code', () async {
      await app.run(() {
        final controller = OrderController();
        expect(controller.orders.gateway, same(App.make<StripeGateway>()));
        expect(controller.orders.gateway.env, same(App.make<Env>()));
        expect(controller.orders.logger, same(App.make<Logger>()));
        expect(OrderController().orders, same(controller.orders));

        final fake = OrderService(
          StripeGateway(App.make<Env>()),
          App.make<Logger>(),
        );
        expect(OrderController(orders: fake).orders, same(fake));
      });
    });

    test(
      'a scoped binding is one instance per request, of that request',
      () async {
        // The second request gets its own instance, holding it.
        for (final _ in [1, 2]) {
          (await client.get('/audit'))
            ..assertOk()
            ..assertExactJson({'same': true, 'request': true});
        }
      },
    );
  });

  group('configuration.md', () {
    test('sections are typed, and read with dot notation', () async {
      await app.run(() {
        final (app, name, key) = readConfig();
        expect(app.name, 'Exam');
        expect(name, 'Exam');
        expect(key, startsWith('base64:'));
        expect(key, app.appKey);

        final billing = Config.section<BillingConfig>();
        expect(billing.currency, 'IDR'); // the default
        expect(billing.trialDays, 30); // from .env
        expect(Config.get<int>('billing.trial_days'), 30);
      });
    });
  });

  group('localization.md', () {
    test('keyed lines, JSON lines, placeholders and plurals', () async {
      await app.run(() {
        App.setLocale('en');
        final en = translating();
        expect(en.welcome, 'Welcome, teo!');
        expect(en.login, 'Log in'); // JSON lines do not fall back
        expect(en.left, '5 minutes left');
        expect(en.failed, 'Kredensial ini tidak cocok dengan data kami.');
        expect(en.known, isTrue);
        expect(transChoice('exam.minutes', 1), '1 minute left');
        expect(trans('auth.failed'), startsWith('These credentials'));

        App.setLocale('id');
        final id = translating();
        expect(id.welcome, 'Selamat datang, teo!');
        expect(id.login, 'Masuk');
        expect(id.left, '5 menit tersisa');
      });
    });

    test(
      'the middleware picks the locale from ?lang= or Accept-Language',
      () async {
        (await client.get(
          '/welcome',
          headers: {'accept-language': 'id-ID,id;q=0.9,en;q=0.8'},
        )).assertSee('Selamat datang, teo!');
        (await client.get(
          '/welcome?lang=en',
          headers: {'accept-language': 'id'},
        )).assertSee('Welcome, teo!');
        (await client.get(
          '/welcome',
          headers: {'accept-language': 'fr'},
        )).assertSee('Welcome, teo!');
      },
    );
  });

  group('security.md', () {
    test('a forwarded address counts only from a trusted proxy', () async {
      // The test client connects from 127.0.0.1, which is not in the list.
      (await client.get(
        '/ip',
        headers: {'x-forwarded-for': '203.0.113.7'},
      )).assertJsonPath('ip', '127.0.0.1');

      Future<Object?> ipFrom(String peer) async {
        final response = await app.handle(
          Request.fake(
            path: '/ip',
            ip: peer,
            headers: {'x-forwarded-for': '203.0.113.7'},
          ),
        );
        return (jsonDecode(utf8.decode(await response.bodyBytes()))
            as Map)['ip'];
      }

      expect(await ipFrom('10.1.2.3'), '203.0.113.7');
      expect(await ipFrom('172.20.0.1'), '203.0.113.7');
      expect(await ipFrom('203.0.113.99'), '203.0.113.99');
    });

    test('HTML gets the policy with the nonce of its own scripts; JSON gets '
        'none', () async {
      final page = await client.get('/');
      page.assertOk();
      final policy = page.headers.first('content-security-policy') ?? '';
      final nonce = RegExp('nonce="([^"]+)"').firstMatch(page.body)?.group(1);
      expect(nonce, isNotNull);
      expect(
        policy,
        "default-src 'self'; script-src 'self' 'nonce-$nonce'; "
        "style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
        "connect-src 'self'; form-action 'self' https://pay.example.com; "
        "frame-ancestors 'none'; base-uri 'none'",
      );
      // Each page gets a new nonce.
      final again = await client.get('/');
      expect(again.body, isNot(contains('nonce="$nonce"')));

      (await client.get('/api/status'))
        ..assertOk()
        ..assertHeaderMissing('content-security-policy');
    });
  });
}
