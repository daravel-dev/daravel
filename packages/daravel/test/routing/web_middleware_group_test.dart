import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Records its [tag] in [calls] each time it runs.
final class Counted implements Middleware {
  const Counted(this.tag, this.calls);
  final String tag;
  final List<String> calls;
  @override
  Future<Response> handle(Request request, Next next) {
    calls.add(tag);
    return next(request);
  }
}

/// [Counted] of another class: the members of the web group in these tests
/// are [Counted], and an instance of a member's class names the group.
final class Other implements Middleware {
  const Other(this.tag, this.calls);
  final String tag;
  final List<String> calls;
  @override
  Future<Response> handle(Request request, Next next) {
    calls.add(tag);
    return next(request);
  }
}

/// Registers the `web` group when it boots, as a package's provider may.
final class WebGroupProvider extends ServiceProvider {
  WebGroupProvider();
  @override
  void boot(Container container) =>
      container.make<Application>().middleware.group('web', const ['other']);
}

/// Adds [handler] to the application's logger once it is booted.
final class SpyProvider extends ServiceProvider {
  SpyProvider(this.handler);
  final MemoryHandler handler;
  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// Counts its `terminate` calls in [calls].
final class Terminated implements TerminableMiddleware {
  const Terminated(this.calls);
  final List<String> calls;
  @override
  Future<Response> handle(Request request, Next next) => next(request);
  @override
  void terminate(Request request, Response response) => calls.add('end');
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  final calls = <String>[];

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_web_group');
    calls.clear();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// Boots an application with [routing] and, unless [webGroup] is false,
  /// a `web` group of `a` and `b`; `other` and `p:<n>` are aliases too.
  Future<void> boot(
    ApplicationBuilder Function(ApplicationBuilder builder) routing, {
    bool webGroup = true,
    LogLevel logLevel = LogLevel.critical,
  }) async {
    final builder = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .withLogLevel(logLevel)
        .withMiddleware((middleware) {
          middleware
            ..alias('a', Counted('a', calls))
            ..alias('b', Counted('b', calls))
            ..alias('other', Other('other', calls))
            // A new instance per resolution, like `throttle`.
            ..aliasFactory('p', (params) => Other('p:${params.join()}', calls));
          if (webGroup) {
            middleware.group('web', const <Object>['a', 'b']);
          }
        });
    app = routing(builder).create();
    await app.boot();
    client = TestClient(app);
  }

  Future<List<String>> run(String uri) async {
    calls.clear();
    (await client.get(uri)).assertOk();
    return List.of(calls);
  }

  RouteEntry route(String path) =>
      app.router.routes.singleWhere((route) => route.path == path);

  /// The tags of what [path] runs.
  List<String> tags(String path) => [
    for (final middleware in route(path).resolvedMiddleware)
      switch (middleware) {
        Counted(:final tag) || Other(:final tag) => tag,
        Terminated() => 'terminated',
        _ => '$middleware',
      },
  ];

  group('withRouting(web:)', () {
    test('mounts the web routes in the web group when one is '
        'registered', () async {
      await boot((b) => b.withRouting(web: (r) => r.get('/w', (_) => 'w')));
      expect(await run('/w'), ['a', 'b']);
      expect(route('/w').activeMiddlewareEntries, ['web']);
    });

    test('leaves api, health and then routes out of it', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          web: (r) => r.get('/w', (_) => 'w'),
          then: [(r) => r.get('/then', (_) => 't')],
        ),
      );
      expect(await run('/api/x'), isEmpty);
      expect(await run('/then'), isEmpty);
      expect(await run('/up'), isEmpty);
      expect(await run('/w'), ['a', 'b']);
    });

    test('a web group a provider registers at boot counts', () async {
      await boot(
        (b) => b
            .withProviders([WebGroupProvider()])
            .withRouting(web: (r) => r.get('/w', (_) => 'w')),
        webGroup: false,
      );
      expect(await run('/w'), ['other']);
    });

    test('without a web group, mounts them as before', () async {
      await boot(
        (b) => b.withRouting(web: (r) => r.get('/w', (_) => 'w')),
        webGroup: false,
      );
      expect(await run('/w'), isEmpty);
      expect(route('/w').activeMiddlewareEntries, isEmpty);
    });

    test('webMiddleware: const [] mounts them with none', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w'),
          webMiddleware: const [],
        ),
      );
      expect(await run('/w'), isEmpty);
    });

    test('webMiddleware names what they run instead', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w'),
          webMiddleware: const ['other'],
        ),
      );
      expect(await run('/w'), ['other']);
    });

    test('an unregistered entry in webMiddleware is refused at boot', () {
      expect(
        boot(
          (b) => b.withRouting(
            web: (r) => r.get('/w', (_) => 'w'),
            webMiddleware: const ['nope'],
          ),
        ),
        throwsA(isA<StateError>()),
      );
      // Nothing booted: give tearDown an application to shut down.
      app = Application.configure(basePath: base.path).create();
    });

    test('routes the application already wraps in web run each of its '
        'middleware once', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/wrapped', (_) => 'w');
            r.post('/posted', (_) => 'p');
          }, middleware: const ['web']),
          webMiddleware: const ['web'],
        ),
      );
      expect(await run('/wrapped'), ['a', 'b']);
      calls.clear();
      (await client.post('/posted')).assertOk();
      expect(calls, ['a', 'b']);
      expect(route('/wrapped').activeMiddlewareEntries, ['web']);
      expect(route('/wrapped').runningMiddlewareEntries, ['a', 'b']);
    });

    test('a member listed again runs once, where the group puts it', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) {
            r.get('/members', (_) => 'm').middleware(const ['a', 'b']);
            r.get('/second', (_) => 's').middleware(const ['b', 'other']);
          },
          webMiddleware: const ['web'],
        ),
      );
      expect(await run('/members'), ['a', 'b']);
      expect(await run('/second'), ['a', 'b', 'other']);
      expect(route('/second').activeMiddlewareEntries, ['web', 'other']);
    });
  });

  group('web routes that name the web group themselves', () {
    final spy = MemoryHandler();
    setUp(spy.records.clear);

    Future<void> bootSpied(
      void Function(Router router) web, {
      void Function(Router router)? api,
      List<Object>? webMiddleware,
      ApplicationBuilder Function(ApplicationBuilder b)? more,
      List<void Function(Router router)> then = const [],
      bool webGroup = true,
    }) => boot(
      (b) => (more?.call(b) ?? b)
          .withProviders([SpyProvider(spy)])
          .withRouting(
            api: api,
            web: web,
            webMiddleware: webMiddleware,
            then: then,
          ),
      logLevel: LogLevel.debug,
      webGroup: webGroup,
    );

    /// Boots again, with a new spy log.
    Future<void> again() async {
      await app.shutdown();
      spy.records.clear();
    }

    bool noticed() => spy.hasLogged(LogLevel.notice, "'web' middleware group");

    /// A route changed by a factory while the web routes are decided.
    Matcher changedWhileDeciding(String path) => throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(contains(path), contains('must not change routes')),
      ),
    );

    test('are not mounted in it, as on 1.28, and boot says so', () async {
      await bootSpied((r) {
        r.group((r) {
          r.get('/own', (_) => 'o');
        }, middleware: const ['other', 'web']);
        r.get('/bare', (_) => 'b');
      });
      expect(await run('/own'), ['other', 'a', 'b']);
      expect(await run('/bare'), isEmpty);
      expect(route('/bare').activeMiddlewareEntries, isEmpty);
      expect(route('/own').activeMiddlewareEntries, ['other', 'web']);
      expect(noticed(), isTrue);
      expect(
        spy.matching(LogLevel.notice).single.message,
        contains("GET /own names 'web'"),
      );
    });

    test('a factory answers once, for the decision and the route', () async {
      var asked = 0;
      await bootSpied(
        (r) {
          r.get('/flip', (_) => 'f').middleware(const ['flip']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory(
            'flip',
            (_) => asked++ == 0
                ? m.expand('a').single.middleware
                : Other('later', calls),
          ),
        ),
      );
      expect(asked, 1);
      expect(noticed(), isTrue);
      expect(await run('/flip'), ['a']);
      expect(await run('/bare'), isEmpty);
    });

    test('a factory that would answer otherwise later: the route keeps '
        'what the decision saw', () async {
      var asked = 0;
      await bootSpied(
        (r) => r.get('/flip', (_) => 'f').middleware(const ['flip']),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory(
            'flip',
            (_) => asked++ == 0
                ? Other('other', calls)
                : m.expand('a').single.middleware,
          ),
        ),
      );
      expect(asked, 1);
      expect(noticed(), isFalse);
      expect(await run('/flip'), ['a', 'b', 'other']);
    });

    test('an api route whose factory changes an alias before a web route '
        'is decided changes what the route is decided on', () async {
      await bootSpied(
        api: (r) => r.get('/swap', (_) => 's').middleware(const ['swap']),
        (r) => r.get('/flip', (_) => 'f').middleware(const ['flip']),
        more: (b) => b.withMiddleware(
          (m) => m
            ..alias('flip', Other('other', calls))
            ..aliasFactory('swap', (_) {
              m.alias('flip', m.expand('a').single.middleware);
              return Other('swap', calls);
            }),
        ),
      );
      // The api route compiles first: /flip names a member of the group
      // by then, as it runs.
      expect(noticed(), isTrue);
      expect(await run('/flip'), ['a']);
    });

    test('an api factory that adds middleware to a web route while the web '
        'routes are decided is refused', () async {
      late RouteEntry bare;
      await expectLater(
        bootSpied(
          api: (r) => r.get('/late', (_) => 'l').middleware(const ['late']),
          // /bare is decided before /named ends the decision.
          (r) {
            bare = r.get('/bare', (_) => 'b').middleware(const ['other']);
            r.get('/named', (_) => 'n').middleware(const ['web']);
          },
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('late', (_) {
              bare.middleware([Counted('late', calls)]).withoutMiddleware(
                const ['other'],
              );
              return Other('api', calls);
            }),
          ),
        ),
        changedWhileDeciding('/bare'),
      );
    });

    test('an alias a route leaves out is asked once, for the decision and '
        'the route', () async {
      var asked = 0;
      await bootSpied(
        (r) => r
            .get('/x', (_) => 'x')
            .middleware(const ['a'])
            .withoutMiddleware(const ['flipx']),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory(
            'flipx',
            (_) => asked++ == 0
                ? Other('x', calls)
                : m.expand('b').single.middleware,
          ),
        ),
      );
      expect(asked, 1);
      expect(noticed(), isTrue);
      expect(await run('/x'), ['a']);
    });

    test('a factory that adds middleware to its route while the web '
        'routes are decided is refused', () async {
      late RouteEntry grown;
      await expectLater(
        bootSpied(
          (r) => grown = r
              .get('/s', (_) => 's')
              .middleware(const ['other'])
              .withoutMiddleware(const ['grow']),
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('grow', (_) {
              grown.middleware([Counted('late', calls)]);
              return Terminated(calls);
            }),
          ),
        ),
        changedWhileDeciding('/s'),
      );
    });

    test('a factory that leaves middleware out of its route while the web '
        'routes are decided is refused', () async {
      late RouteEntry own;
      await expectLater(
        bootSpied(
          (r) => own = r.get('/o', (_) => 'o').middleware(const ['leave']),
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('leave', (_) {
              own.withoutMiddleware(const ['a']);
              return Other('leave', calls);
            }),
          ),
        ),
        changedWhileDeciding('/o'),
      );
    });

    test('a factory of a later web route that changes an earlier one is '
        'refused', () async {
      late RouteEntry first;
      await expectLater(
        bootSpied(
          (r) {
            first = r.get('/first', (_) => 'f');
            r.get('/second', (_) => 's').middleware(const ['reach']);
          },
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('reach', (_) {
              first.middleware(const ['b']);
              return Other('reach', calls);
            }),
          ),
        ),
        changedWhileDeciding('/first'),
      );
    });

    test('a factory of a web route that registers a fallback while the '
        'routes are decided is refused', () async {
      late Router router;
      await expectLater(
        bootSpied(
          (r) {
            router = r;
            r.get('/first', (_) => 'f').middleware(const ['fall']);
          },
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('fall', (_) {
              router.fallback((_) => 'other');
              return Other('fall', calls);
            }),
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('must not change routes'),
          ),
        ),
      );
    });

    test('an api factory that adds its own alias to its route while the '
        'web routes are decided is refused', () async {
      late RouteEntry looped;
      var added = false;
      await expectLater(
        bootSpied(
          api: (r) =>
              looped = r.get('/loop', (_) => 'l').middleware(const ['loop']),
          (r) => r.get('/w', (_) => 'w'),
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('loop', (_) {
              if (!added) {
                added = true;
                looped.middleware(const ['loop']);
              }
              return Other('loop', calls);
            }),
          ),
        ),
        changedWhileDeciding('/api/loop'),
      );
    });

    test('a factory that leaves more out of its route as the routes '
        'compile, with nothing decided, fails as before', () async {
      late RouteEntry looped;
      var added = false;
      await expectLater(
        bootSpied(
          api: (r) => looped = r
              .get('/loop', (_) => 'l')
              .middleware(const ['a'])
              .withoutMiddleware(const ['loop']),
          (r) => r.get('/w', (_) => 'w'),
          webMiddleware: const ['web'],
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('loop', (_) {
              if (!added) {
                added = true;
                looped.withoutMiddleware(const ['b']);
              }
              return Other('loop', calls);
            }),
          ),
        ),
        throwsA(isA<ConcurrentModificationError>()),
      );
    });

    test('what a route leaves out is asked before the group it is mounted '
        'in, as the compile asks it', () async {
      var asked = 0;
      await bootSpied(
        (r) => r.get('/f', (_) => 'f').withoutMiddleware(const ['flip']),
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory(
              'flip',
              (_) => asked++ == 0 ? Other('x', calls) : Counted('flip', calls),
            )
            ..group('web', const <Object>['flip']),
        ),
      );
      expect(await run('/f'), ['flip']);
    });

    test('a web group a factory fills while the routes are decided runs for '
        'each route as it was decided, as the routes compile', () async {
      await bootSpied(
        (r) {
          r.get('/b', (_) => 'b').middleware(const ['fill']);
          r.get('/a', (_) => 'a');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..group('web', const <Object>[])
            ..aliasFactory('fill', (_) {
              m.group('web', const <Object>['a']);
              return Other('fill', calls);
            }),
        ),
      );
      expect(await run('/b'), ['fill']);
      expect(await run('/a'), ['a']);
    });

    test('a member of the web group is built once for a route mounted in '
        'it', () async {
      var built = 0;
      await bootSpied(
        (r) => r.get('/x', (_) => 'x'),
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory('once', (_) {
              built++;
              return Counted('once', calls);
            })
            ..group('web', const <Object>['a', 'once']),
        ),
      );
      expect(built, 1);
      expect(noticed(), isFalse);
      expect(await run('/x'), ['a', 'once']);
    });

    test('middleware factories run in the order the routes compile: the '
        'api routes before the web ones', () async {
      var made = 0;
      await bootSpied(
        api: (r) => r.get('/x', (_) => 'x').middleware(const ['count']),
        (r) => r.get('/w', (_) => 'w').middleware(const ['count']),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory('count', (_) => Other('n${++made}', calls)),
        ),
      );
      expect(tags('/api/x'), ['n1']);
      expect(tags('/w'), ['a', 'b', 'n2']);
    });

    test('an api factory that changes a web route while the web routes are '
        'decided is refused', () async {
      late RouteEntry named;
      await expectLater(
        bootSpied(
          api: (r) => r.get('/x', (_) => 'x').middleware(const ['change']),
          (r) {
            named = r.get('/named', (_) => 'n').middleware(const ['a']);
            r.get('/bare', (_) => 'b');
          },
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('change', (_) {
              named.withoutMiddleware(const ['a']);
              return Other('change', calls);
            }),
          ),
        ),
        changedWhileDeciding('/named'),
      );
    });

    test('a factory may register routes on another router while the web '
        'routes are decided', () async {
      await bootSpied(
        (r) => r.get('/w', (_) => 'w').middleware(const ['inner']),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory('inner', (_) {
            Router()
              ..get('/inner', (_) => 'i').middleware(const ['a'])
              ..fallback((_) => 'f');
            return Other('inner', calls);
          }),
        ),
      );
      expect(await run('/w'), ['a', 'b', 'inner']);
    });

    test('a web route resolved before the routes compile is still mounted '
        'in the group', () async {
      late RouteEntry early;
      await bootSpied(
        (r) => early = r.get('/w', (_) => 'w'),
        then: [(_) => early.resolveMiddleware(MiddlewareRegistry())],
      );
      expect(await run('/w'), ['a', 'b']);
    });

    test('a factory that resolves another route while the web routes are '
        'decided is refused', () async {
      late RouteEntry web;
      await expectLater(
        bootSpied(
          api: (r) => r.get('/x', (_) => 'x').middleware(const ['peek']),
          (r) => web = r.get('/w', (_) => 'w'),
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('peek', (_) {
              web.resolveMiddleware(m);
              return Other('peek', calls);
            }),
          ),
        ),
        changedWhileDeciding('/w'),
      );
    });

    test(
      'a decision inside a factory keeps the outer routes guarded',
      () async {
        late RouteEntry first;
        await expectLater(
          bootSpied(
            (r) {
              first = r.get('/first', (_) => 'f');
              r.get('/second', (_) => 's').middleware(const ['nest']);
            },
            more: (b) => b.withMiddleware(
              (m) => m.aliasFactory('nest', (_) {
                RouteEntry.whileDeciding(Router(), const <RouteEntry>[], () {
                  first.middleware(const ['b']);
                });
                return Other('nest', calls);
              }),
            ),
          ),
          changedWhileDeciding('/first'),
        );
      },
    );

    test('a factory that compiles the router while it compiles is '
        'refused', () async {
      late Router router;
      await expectLater(
        bootSpied(
          (r) {
            router = r;
            r.get('/w', (_) => 'w').middleware(const ['again']);
          },
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('again', (_) {
              router.compile(m);
              return Other('again', calls);
            }),
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('while it compiles'),
          ),
        ),
      );
    });

    test('a compile after a failed decision decides with the registry it is '
        'given', () async {
      await expectLater(
        bootSpied(
          api: (r) => r.get('/x', (_) => 'x').middleware(const ['missing']),
          (r) => r.get('/w', (_) => 'w').middleware(const ['missing']),
        ),
        throwsA(anything),
      );
      final fixed = MiddlewareRegistry()
        ..alias('a', Counted('a', calls))
        ..alias('b', Counted('b', calls))
        ..alias('missing', Other('fixed', calls))
        ..group('web', const <Object>['a', 'b']);
      app.router.compile(fixed);
      expect(tags('/api/x'), ['fixed']);
      expect(tags('/w'), ['a', 'b', 'fixed']);
    });

    test('a group that reached the empty web group as the route was decided '
        'counts, though a factory changes it then', () async {
      await bootSpied(
        (r) {
          r.get('/x', (_) => 'x').middleware(const ['browser']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..group('web', const <Object>[])
            ..aliasFactory('swap', (_) {
              m
                ..group('browser', const <Object>[])
                ..group('web', const <Object>['a']);
              return Other('swap', calls);
            })
            ..group('browser', const <Object>['web', 'swap']),
        ),
      );
      expect(noticed(), isTrue);
      expect(await run('/bare'), isEmpty);
    });

    test('an api factory that moves a web route to a domain while the web '
        'routes are decided is refused', () async {
      late RouteEntry web;
      await expectLater(
        bootSpied(
          api: (r) => r.get('/x', (_) => 'x').middleware(const ['move']),
          (r) => web = r.get('/w', (_) => 'w'),
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('move', (_) {
              web.domain('example.com');
              return Other('move', calls);
            }),
          ),
        ),
        changedWhileDeciding('/w'),
      );
    });

    test('an api route runs in the priority there was at its turn, as it '
        'compiled before', () async {
      await bootSpied(
        api: (r) {
          r.get('/one', (_) => '1').middleware(const ['a', 'other']);
          r.get('/two', (_) => '2').middleware(const ['prio']);
        },
        (r) => r.get('/w', (_) => 'w'),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory('prio', (_) {
            m.priority(const [Other, Counted]);
            return Other('prio', calls);
          }),
        ),
      );
      expect(tags('/api/one'), ['a', 'other']);
    });

    test('once a web route names the group, the routes after it do not '
        'build the group to decide on', () async {
      var made = 0;
      await bootSpied(
        (r) {
          r.get('/named', (_) => 'n').middleware(const ['a']);
          r.get('/bare', (_) => 'b');
          r.get('/last', (_) => 'l').middleware(const ['web']);
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory('gen', (_) => Other('g${++made}', calls))
            ..group('web', const <Object>['a', 'gen']),
        ),
      );
      expect(noticed(), isTrue);
      expect(tags('/last'), ['a', 'g2']);
    });

    test('a web route runs in the priority there was at its turn, as it '
        'compiled before', () async {
      await bootSpied(
        (r) => r.get('/w', (_) => 'w').middleware(<Object>[
          'other',
          Terminated(calls),
        ]),
        then: [
          (r) => r.get('/t', (_) => 't').middleware(const ['prio']),
        ],
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory('prio', (_) {
            m.priority(const [Terminated, Other]);
            return Other('prio', calls);
          }),
        ),
      );
      expect(tags('/w'), ['a', 'b', 'other', 'terminated']);
    });

    test('a web route runs in the priority its own factories set, as it '
        'compiled before', () async {
      await bootSpied(
        (r) => r.get('/w', (_) => 'w').middleware(const ['setp']),
        more: (b) => b.withMiddleware(
          (m) => m.aliasFactory('setp', (_) {
            m.priority(const [Other, Counted]);
            return Other('setp', calls);
          }),
        ),
      );
      expect(tags('/w'), ['setp', 'a', 'b']);
    });

    test('a web route without methods does not build the group to decide '
        'on', () async {
      var made = 0;
      await bootSpied(
        (r) {
          r.match(const [], '/none', (_) => 'n').middleware(const ['web']);
          r.get('/named', (_) => 'n').middleware(const ['web']);
          r.get('/last', (_) => 'l').middleware(const ['web']);
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory('gen', (_) => Other('g${++made}', calls))
            ..group('web', const <Object>['a', 'gen']),
        ),
      );
      expect(noticed(), isTrue);
      // As the routes compiled before: /none builds g3 after /named.
      expect(tags('/named'), ['a', 'g2']);
      expect(tags('/last'), ['a', 'g4']);
    });

    test('a factory of a web route without methods may not change another '
        'route when the routes are mounted', () async {
      late RouteEntry last;
      await expectLater(
        bootSpied(
          (r) {
            r.get('/real', (_) => 'r');
            r.match(const [], '/none', (_) => 'n').middleware(const ['add']);
          },
          then: [(r) => last = r.get('/last', (_) => 'l')],
          more: (b) => b.withMiddleware(
            (m) => m.aliasFactory('add', (_) {
              last.middleware(const ['other']);
              return Other('add', calls);
            }),
          ),
        ),
        changedWhileDeciding('/last'),
      );
    });

    test('a decision that fails is made again by the next compile', () async {
      await expectLater(
        bootSpied(
          (r) {
            r.get('/flip', (_) => 'f').middleware(const ['flip']);
            r.get('/missing', (_) => 'm').middleware(const ['missing']);
          },
          more: (b) =>
              b.withMiddleware((m) => m.alias('flip', Other('old', calls))),
        ),
        throwsA(anything),
      );
      app.middleware
        ..alias('missing', Other('fixed', calls))
        ..alias('flip', Other('new', calls));
      app.router.compile(app.middleware);
      // No route names the group: every web route is mounted in it.
      expect(tags('/flip'), ['a', 'b', 'new']);
      expect(route('/flip').activeMiddlewareEntries, ['web', 'flip']);
    });

    test('a second compile expands the routes again', () async {
      await bootSpied(
        (r) => r.get('/flip', (_) => 'f').middleware(const ['flip']),
        more: (b) =>
            b.withMiddleware((m) => m.alias('flip', Other('old', calls))),
      );
      app.middleware.alias('flip', Other('new', calls));
      app.router.compile(app.middleware);
      expect(
        [
          for (final middleware in route(
            '/flip',
          ).resolvedMiddleware.whereType<Other>())
            middleware.tag,
        ],
        ['new'],
      );
    });

    test('a compile that fails leaves no decision for the next', () async {
      await expectLater(
        bootSpied(
          api: (r) => r.get('/x', (_) => 'x').middleware(const ['missing']),
          (r) {
            r.get('/flip', (_) => 'f').middleware(const ['flip']);
            r.get('/named', (_) => 'n').middleware(const ['web']);
          },
          more: (b) =>
              b.withMiddleware((m) => m.alias('flip', Other('old', calls))),
        ),
        throwsA(anything),
      );
      app.middleware
        ..alias('missing', Other('fixed', calls))
        ..alias('flip', Other('new', calls));
      app.router.compile(app.middleware);
      expect(
        [
          for (final middleware in route('/flip').resolvedMiddleware)
            (middleware as Other).tag,
        ],
        ['new'],
      );
    });

    test('one of its middleware, by alias, counts', () async {
      await bootSpied((r) {
        r.get('/member', (_) => 'm').middleware(const ['b']);
        r.get('/bare', (_) => 'b');
      });
      expect(await run('/member'), ['b']);
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('an alias written with other parameters does not count; written '
        'the same, it does', () async {
      ApplicationBuilder withP(ApplicationBuilder b) =>
          b.withMiddleware((m) => m.group('web', const ['a', 'p:1']));
      await bootSpied((r) {
        r.get('/p', (_) => 'p').middleware(const ['p:2']);
        r.get('/bare', (_) => 'b');
      }, more: withP);
      expect(await run('/bare'), ['a', 'p:1']);
      expect(noticed(), isFalse);
      await again();
      await bootSpied((r) {
        r.get('/p', (_) => 'p').middleware(const ['p:1']);
        r.get('/bare', (_) => 'b');
      }, more: withP);
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('a member of a group inside the group counts', () async {
      await bootSpied(
        (r) {
          r.get('/inner', (_) => 'i').middleware(const ['other']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..group('inner', const ['other'])
            ..group('web', const ['a', 'inner']),
        ),
      );
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('the instance the group runs counts, another one of its class '
        'does not', () async {
      final member = Counted('member', calls);
      ApplicationBuilder withMember(ApplicationBuilder b) =>
          b.withMiddleware((m) => m.group('web', [member]));
      await bootSpied((r) {
        r.get('/other', (_) => 'o').middleware([Counted('x', calls)]);
        r.get('/bare', (_) => 'b');
      }, more: withMember);
      expect(await run('/bare'), ['member']);
      expect(noticed(), isFalse);
      await again();
      await bootSpied((r) {
        r.get('/same', (_) => 's').middleware([member]);
        r.get('/bare', (_) => 'b');
      }, more: withMember);
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('a closure counts only when it is the member itself', () async {
      FunctionalMiddleware closure(String tag) =>
          FunctionalMiddleware((request, next) {
            calls.add(tag);
            return next(request);
          });
      final member = closure('member');
      await bootSpied((r) {
        r.get('/other', (_) => 'o').middleware([closure('x')]);
        r.get('/bare', (_) => 'b');
      }, more: (b) => b.withMiddleware((m) => m.group('web', [member])));
      expect(await run('/bare'), ['member']);
      expect(noticed(), isFalse);
      await app.shutdown();
      await bootSpied((r) {
        r.get('/same', (_) => 's').middleware([member]);
        r.get('/bare', (_) => 'b');
      }, more: (b) => b.withMiddleware((m) => m.group('web', [member])));
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('leaving one out with withoutMiddleware does not count', () async {
      await bootSpied((r) {
        r.get('/hook', (_) => 'h').withoutMiddleware(const ['b']);
        r.get('/bare', (_) => 'b');
      });
      // Left out by class, as in Laravel: a and b are one class.
      expect(await run('/hook'), isEmpty);
      expect(await run('/bare'), ['a', 'b']);
      expect(noticed(), isFalse);
    });

    test('the fallback route is decided with the others', () async {
      await bootSpied((r) {
        r.get('/bare', (_) => 'b');
        r.fallback((_) => 'f');
      });
      expect(await run('/nothing-here'), ['a', 'b']);
      await app.shutdown();
      await bootSpied((r) {
        r.get('/bare', (_) => 'b');
        r.fallback((_) => 'f').middleware(const ['web']);
      });
      expect(await run('/nothing-here'), ['a', 'b']);
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('with webMiddleware given, nothing is decided and nothing '
        'said', () async {
      await bootSpied((r) {
        r.group((r) {
          r.get('/own', (_) => 'o');
        }, middleware: const ['web']);
        r.get('/bare', (_) => 'b');
      }, webMiddleware: const ['web']);
      expect(await run('/bare'), ['a', 'b']);
      expect(noticed(), isFalse);
    });

    test('a group of the application that contains web counts', () async {
      await bootSpied(
        (r) {
          r.get('/browser', (_) => 'b').middleware(const ['browser']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) =>
            b.withMiddleware((m) => m.group('browser', const ['web', 'other'])),
      );
      expect(await run('/browser'), ['a', 'b', 'other']);
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('a closure behind an alias in the group counts when a route names '
        'that closure, not another one', () async {
      FunctionalMiddleware closure(String tag) =>
          FunctionalMiddleware((request, next) {
            calls.add(tag);
            return next(request);
          });
      final audit = closure('audit');
      ApplicationBuilder withAudit(ApplicationBuilder b) => b.withMiddleware(
        (m) => m
          ..alias('audit', audit)
          ..group('web', const ['a', 'audit']),
      );
      await bootSpied((r) {
        r.get('/same', (_) => 's').middleware([audit]);
        r.get('/bare', (_) => 'b');
      }, more: withAudit);
      expect(await run('/bare'), isEmpty);
      await app.shutdown();
      spy.records.clear();
      await bootSpied((r) {
        r.get('/other', (_) => 'o').middleware([closure('x')]);
        r.get('/bare', (_) => 'b');
      }, more: withAudit);
      expect(await run('/bare'), ['a', 'audit']);
      expect(noticed(), isFalse);
    });

    test('a name that is both a group and an alias reads as the group, as '
        'the router reads it', () async {
      await bootSpied(
        (r) {
          r.get('/other', (_) => 'o').middleware(const ['other']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory('dual', (_) => Counted('dual', calls))
            ..group('dual', const ['other'])
            ..group('web', const ['dual:x', 'dual']),
        ),
      );
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('an alias with parameters whose name is also a group is the '
        'alias', () async {
      await bootSpied(
        (r) {
          r.get('/other', (_) => 'o').middleware(const ['other']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..aliasFactory('dual', (_) => Counted('dual', calls))
            ..group('dual', const ['other'])
            ..group('web', const ['a', 'dual:x']),
        ),
      );
      expect(await run('/bare'), ['a', 'dual']);
      expect(noticed(), isFalse);
    });

    test('a factory that fails once is not hidden', () async {
      var first = true;
      expect(
        bootSpied(
          (r) => r.get('/bare', (_) => 'b'),
          more: (b) => b.withMiddleware(
            (m) => m
              ..aliasFactory('boom', (_) {
                if (first) {
                  first = false;
                  throw StateError('boom');
                }
                return Counted('boom', calls);
              })
              ..group('web', const ['a', 'boom']),
          ),
        ),
        throwsA(isA<StateError>()),
      );
      // Nothing booted: give tearDown an application to shut down.
      app = Application.configure(basePath: base.path).create();
    });

    test('a then: callback that makes a web route name it counts', () async {
      await bootSpied(
        (r) {
          r.get('/late', (_) => 'l');
          r.get('/bare', (_) => 'b');
        },
        then: [
          (r) => r.routes
              .singleWhere((route) => route.path == '/late')
              .middleware(const ['a']),
        ],
      );
      expect(await run('/bare'), isEmpty);
      expect(noticed(), isTrue);
    });

    test('a web fallback that then: replaces does not count', () async {
      await bootSpied((r) {
        r.get('/bare', (_) => 'b');
        r.fallback((_) => 'web').middleware(const ['web']);
      }, then: [(r) => r.fallback((_) => 'then')]);
      expect(await run('/bare'), ['a', 'b']);
      expect(await run('/nothing-here'), isEmpty);
      expect(noticed(), isFalse);
    });

    test('the notice names the alias without its parameters, a group by '
        'its whole name', () async {
      await bootSpied(
        (r) {
          r.get('/own', (_) => 'o').middleware(const ['p:secret']);
        },
        more: (b) =>
            b.withMiddleware((m) => m.group('web', const ['a', 'p:secret'])),
      );
      final message = spy.matching(LogLevel.notice).single.message;
      expect(message, contains("GET /own names 'p'"));
      expect(message, isNot(contains('secret')));
      expect(message, contains("webMiddleware: const ['web']"));
      await again();
      await bootSpied(
        (r) {
          r.get('/own', (_) => 'o').middleware(const ['browser:private']);
        },
        more: (b) => b.withMiddleware(
          (m) => m.group('browser:private', const ['web', 'other']),
        ),
      );
      expect(
        spy.matching(LogLevel.notice).single.message,
        contains("GET /own names 'browser:private'"),
      );
    });

    test('a route without methods, which never runs, does not count', () async {
      await bootSpied((r) {
        r.match(const [], '/none', (_) => 'n').middleware(const ['web']);
        r.get('/bare', (_) => 'b');
      });
      expect(await run('/bare'), ['a', 'b']);
      expect(noticed(), isFalse);
    });

    test('an alias that hands out another instance of a member class does '
        'not count', () async {
      await bootSpied(
        (r) {
          r.get('/mine', (_) => 'm').middleware(const ['mine']);
          r.get('/bare', (_) => 'b');
        },
        more: (b) =>
            b.withMiddleware((m) => m.alias('mine', Counted('mine', calls))),
      );
      expect(await run('/bare'), ['a', 'b']);
      expect(noticed(), isFalse);
    });

    for (final (name, left) in <(String, List<Object>)>[
      ('as written', const ['a']),
      ('by class', const [Counted]),
      ('through a group', const ['web']),
    ]) {
      test(
        'a member the route names and leaves out does not count ($name)',
        () async {
          await bootSpied((r) {
            r
                .get('/out', (_) => 'o')
                .middleware(const ['a'])
                .withoutMiddleware(left);
            r.get('/bare', (_) => 'b');
          });
          expect(await run('/bare'), ['a', 'b']);
          expect(noticed(), isFalse);
        },
      );
    }

    test(
      'a route that names the group and leaves it out does not count',
      () async {
        await bootSpied((r) {
          r.get('/out', (_) => 'o').middleware(const ['web']).withoutMiddleware(
            const ['web'],
          );
          r.get('/bare', (_) => 'b');
        });
        expect(await run('/bare'), ['a', 'b']);
        expect(noticed(), isFalse);
      },
    );

    for (final left in ['p:1', 'p']) {
      test('an alias with parameters that the route leaves out ($left) does '
          'not count', () async {
        await bootSpied(
          (r) {
            r
                .get('/out', (_) => 'o')
                .middleware(const ['p:1'])
                .withoutMiddleware([left]);
            r.get('/bare', (_) => 'b');
          },
          more: (b) =>
              b.withMiddleware((m) => m.group('web', const ['a', 'p:1'])),
        );
        expect(await run('/bare'), ['a', 'p:1']);
        expect(noticed(), isFalse);
      });
    }

    for (final (name, left) in <(String, List<Object>)>[
      ('by the alias class', const [Other]),
      ('with its parameters written apart', const ['p: 1']),
      ('every member of a group it names', const ['a', 'b']),
    ]) {
      test(
        'what the route compiler leaves out does not count ($name)',
        () async {
          await bootSpied(
            (r) {
              r
                  .get('/out', (_) => 'o')
                  .middleware(
                    name.startsWith('every') ? const ['web'] : const ['p:1'],
                  )
                  .withoutMiddleware(left);
              r.get('/bare', (_) => 'b');
            },
            more: name.startsWith('every')
                ? null
                : (b) => b.withMiddleware(
                    (m) => m.group('web', const ['a', 'p:1']),
                  ),
          );
          expect(
            await run('/bare'),
            name.startsWith('every') ? ['a', 'b'] : ['a', 'p:1'],
          );
          expect(noticed(), isFalse);
        },
      );
    }

    test('a closure the route leaves out by its type does not count', () async {
      final audit = FunctionalMiddleware((request, next) {
        calls.add('audit');
        return next(request);
      });
      await bootSpied(
        (r) {
          r.get('/out', (_) => 'o').middleware([audit]).withoutMiddleware(
            const [FunctionalMiddleware],
          );
          r.get('/bare', (_) => 'b');
        },
        more: (b) => b.withMiddleware(
          (m) => m
            ..alias('audit', audit)
            ..group('web', const ['a', 'audit']),
        ),
      );
      expect(await run('/bare'), ['a', 'audit']);
      expect(noticed(), isFalse);
    });

    test(
      'what the route leaves out with other parameters still counts',
      () async {
        await bootSpied(
          (r) {
            r
                .get('/kept', (_) => 'k')
                .middleware(const ['p:1'])
                .withoutMiddleware(const ['p:2']);
            r.get('/bare', (_) => 'b');
          },
          more: (b) =>
              b.withMiddleware((m) => m.group('web', const ['a', 'p:1'])),
        );
        expect(await run('/bare'), isEmpty);
        expect(noticed(), isTrue);
      },
    );

    test('nor when then: leaves it out', () async {
      await bootSpied(
        (r) {
          r.get('/out', (_) => 'o').middleware(const ['a']);
          r.get('/bare', (_) => 'b');
        },
        then: [
          (r) => r.routes
              .singleWhere((route) => route.path == '/out')
              .withoutMiddleware(const ['a']),
        ],
      );
      expect(await run('/bare'), ['a', 'b']);
      expect(noticed(), isFalse);
    });

    test('a web group registered first in then: is decided on', () async {
      await bootSpied(
        (r) => r.get('/bare', (_) => 'b'),
        webGroup: false,
        then: [
          (r) => app.container.make<MiddlewareRegistry>().group('web', const [
            'a',
            'b',
          ]),
        ],
      );
      expect(await run('/bare'), ['a', 'b']);
    });

    test(
      'an empty web group named by a route counts, also through a group',
      () async {
        ApplicationBuilder empty(ApplicationBuilder b) => b.withMiddleware(
          (m) => m
            ..group('web', const [])
            ..group('browser', const ['web', 'other']),
        );
        for (final named in ['web', 'browser']) {
          await bootSpied((r) {
            r.get('/own', (_) => 'o').middleware([named]);
            r.get('/bare', (_) => 'b');
          }, more: empty);
          expect(noticed(), isTrue, reason: named);
          expect(route('/bare').activeMiddlewareEntries, isEmpty);
          await again();
        }
        // tearDown shuts down the last one.
        await bootSpied((r) => r.get('/bare', (_) => 'b'), more: empty);
      },
    );

    test('a route that names nothing of it changes nothing', () async {
      await bootSpied((r) {
        r.get('/bare', (_) => 'b').middleware(const ['other']);
      });
      expect(await run('/bare'), ['a', 'b', 'other']);
      expect(noticed(), isFalse);
    });
  });

  group('a route runs each middleware once', () {
    test('the web group comes first: a middleware the routes put before '
        'web now runs after it', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'web']),
          webMiddleware: const ['web'],
        ),
      );
      expect(await run('/before'), ['a', 'b', 'other']);
      expect(route('/before').activeMiddlewareEntries, ['web', 'other']);
    });

    test('webMiddleware puts it before the group again', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'web']),
          webMiddleware: const ['other', 'web'],
        ),
      );
      expect(await run('/before'), ['other', 'a', 'b']);
    });

    test('a terminable middleware named twice is terminated once', () async {
      final terminable = Terminated(calls);
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/t', (_) => 't').middleware([terminable]);
          }, middleware: [terminable]),
          webMiddleware: const [],
        ),
      );
      final request = Request.fake(method: 'GET', path: '/t');
      final response = await app.handle(request);
      calls.clear();
      // What the server calls once the response is sent.
      await app.kernel.terminate(request, response);
      expect(calls, ['end']);
    });

    test('an alias listed twice', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w').middleware(const ['other']),
          webMiddleware: const ['other'],
        ),
      );
      expect(await run('/w'), ['other']);
    });

    test('an alias with the same parameters once, with others '
        'again', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/same', (_) => 's').middleware(const ['p:1']);
            r.get('/spaced', (_) => 's').middleware(const ['p: 1']);
            r.get('/other', (_) => 'o').middleware(const ['p:2']);
          }, middleware: const ['p:1']),
          webMiddleware: const [],
        ),
      );
      expect(await run('/same'), ['p:1']);
      expect(await run('/spaced'), ['p:1']);
      expect(await run('/other'), ['p:1', 'p:2']);
    });

    test('an instance listed twice, and the alias that hands it out', () async {
      final shared = Counted('shared', calls);
      await boot(
        (b) => b
            .withMiddleware((m) => m.alias('shared', shared))
            .withRouting(
              web: (r) => r.group((r) {
                r.get('/twice', (_) => 't').middleware([shared]);
                r.get('/alias', (_) => 'a').middleware(const ['shared']);
              }, middleware: [shared]),
              webMiddleware: const [],
            ),
      );
      expect(await run('/twice'), ['shared']);
      expect(await run('/alias'), ['shared']);
    });

    test('throttle:2,1 named twice counts a request once', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/t', (_) => 't').middleware(const ['throttle:2,1']);
          }, middleware: const ['throttle:2,1']),
          webMiddleware: const [],
        ),
      );
      (await client.get('/t')).assertOk();
      (await client.get('/t')).assertOk();
      expect((await client.get('/t')).status, 429);
    });

    test('two closures stay two', () async {
      FunctionalMiddleware closure(String tag) =>
          FunctionalMiddleware((request, next) {
            calls.add(tag);
            return next(request);
          });
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w').middleware([
            closure('one'),
            closure('two'),
          ]),
          webMiddleware: const [],
        ),
      );
      expect(await run('/w'), ['one', 'two']);
    });
  });
}
