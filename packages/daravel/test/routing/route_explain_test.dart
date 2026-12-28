import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Stamp implements Middleware {
  const Stamp(this.tag);
  final String tag;
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

final class First implements Middleware {
  const First();
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

final class Login implements RunsBeforeBindings {
  const Login();
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

/// Supplies the key of a route without parameters, before the bindings.
final class SuppliesItem implements RunsBeforeBindings {
  const SuppliesItem();
  @override
  Future<Response> handle(Request request, Next next) {
    request.bindRoute(request.route!, const {'item': '7'});
    return next(request);
  }
}

final class Global implements Middleware {
  const Global();
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

/// Records itself in [trace] each time it runs.
final class Traced implements Middleware {
  Traced(this.trace);
  final List<Object> trace;
  @override
  Future<Response> handle(Request request, Next next) {
    trace.add(this);
    return next(request);
  }
}

/// [Traced] that runs before the bindings.
final class TracedLogin extends Traced implements RunsBeforeBindings {
  TracedLogin(super.trace);
}

/// [Traced] first by priority.
final class TracedFirst extends Traced {
  TracedFirst(super.trace);
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    timestamps: false,
    morphClass: 'App\\Models\\Author',
  );
  @override
  ModelDefinition<Author> get modelDefinition => definition;
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    timestamps: false,
    softDeletes: true,
    morphClass: 'App\\Models\\Post',
  );
  @override
  ModelDefinition<Post> get modelDefinition => definition;
}

/// A router and kernel outside any application: no container, so a
/// binding that queried the database would throw.
({Router router, HttpKernel kernel}) build(void Function(Router r) routes) {
  final registry = MiddlewareRegistry()
    ..use(const [Global()])
    ..alias('stamp', const Stamp('a'))
    ..aliasFactory('tag', (params) => Stamp(params.join(',')))
    ..alias('first', const First())
    ..alias('login', const Login())
    ..group('stack', const <Object>['stamp', 'tag:x'])
    ..priority(const [First]);
  final router = Router();
  routes(router);
  router.compile(registry);
  final kernel = HttpKernel(
    router: router,
    middleware: registry,
    exceptions: ExceptionHandler(),
  );
  return (router: router, kernel: kernel);
}

void main() {
  group('a match', () {
    test('the route, its parameters and their constraints', () {
      final (:router, :kernel) = build((r) {
        r.pattern('post', r'\d+');
        // The route's own where wins over a router-wide pattern.
        r.pattern('author', r'\d+');
        r
            .get('/authors/{author}/posts/{post}', (_) => 'x')
            .name('posts.show')
            .action('PostController@show')
            .whereAlpha('author');
      });
      final explained = kernel.explain('GET', '/authors/ann/posts/42');
      expect(explained.outcome, RouteOutcome.matched);
      expect(explained.isMatch, isTrue);
      expect(explained.status, isNull);
      expect(explained.route, same(router.routes.single));
      expect(explained.parameters, {'author': 'ann', 'post': '42'});
      final [author, post] = explained.parameterDetails;
      expect(author.name, 'author');
      expect(author.value, 'ann');
      expect(author.source, RouteParameterSource.path);
      expect(author.constraint, RoutePatterns.alpha.pattern);
      expect(author.constraintFromPattern, isFalse);
      expect(post.constraint, r'^(?:\d+)$');
      expect(post.constraintFromPattern, isTrue);
      expect(explained.candidates, isEmpty);
    });

    test('a match lists no candidates, even rejected ones before it', () {
      final (router: _, :kernel) = build((r) {
        r.get('/posts/{id}', (_) => 'x').whereNumber('id');
        r.get('/posts/{slug}', (_) => 'x').name('slug');
      });
      final explained = kernel.explain('GET', '/posts/hello');
      expect(explained.route!.routeName, 'slug');
      expect(explained.candidates, isEmpty);
    });

    test('a default value of an optional parameter is bound too', () {
      final (router: _, :kernel) = build((r) {
        r.get('/items/{page?}', (_) => 'x').defaults({'page': 1});
      });
      final explained = kernel.explain('GET', '/items');
      expect(explained.parameters, {'page': '1'});
      expect(
        explained.parameterDetails.single.source,
        RouteParameterSource.defaultValue,
      );
      expect(
        kernel.explain('GET', '/items/3').parameterDetails.single.source,
        RouteParameterSource.path,
      );
    });

    test('defaults bypass both local and global constraints', () {
      final (router: _, :kernel) = build((r) {
        r.pattern('page', r'\d+');
        r.get('/items/{page?}', (_) => 'x').whereNumber('page').defaults({
          'page': 'latest',
        });
        r.get('/other/{page?}', (_) => 'x').defaults({'page': 'latest'});
      });
      for (final path in ['/items', '/other']) {
        final detail = kernel.explain('GET', path).parameterDetails.single;
        expect(detail.value, 'latest');
        expect(detail.source, RouteParameterSource.defaultValue);
        expect(detail.constraint, isNull);
        expect(detail.constraintFromPattern, isFalse);
        expect(detail.toJson()['constraintFrom'], isNull);
        expect(kernel.explain('GET', '$path/latest').isMatch, isFalse);
        expect(
          kernel.explain('GET', '$path/3').parameterDetails.single.constraint,
          isNotNull,
        );
      }
    });

    test('a path capture overrides the host only when present', () {
      final (router: _, :kernel) = build((r) {
        r.get('/teams/{tenant?}', (_) => 'x').domain('{tenant}.example.test');
      });
      RouteParameterExplanation tenant(String path) => kernel
          .explain('GET', path, host: 'acme.example.test')
          .parameterDetails
          .single;
      expect(tenant('/teams/other').value, 'other');
      expect(tenant('/teams/other').source, RouteParameterSource.path);
      expect(tenant('/teams/acme').source, RouteParameterSource.path);
      expect(tenant('/teams').source, RouteParameterSource.host);
    });

    test('nor does one of a way that the lookup refused', () {
      final (router: _, :kernel) = build((r) {
        r
            .get('/{dir}/{tenant?}', (_) => 'x')
            .domain('{tenant}.example.test')
            .where('dir', '[a-z/]+')
            .where('tenant', 'acme|other');
      });
      for (final (path, tenant, source) in [
        ('/a', 'acme', RouteParameterSource.host),
        ('/a/b', 'acme', RouteParameterSource.host),
        ('/a/other', 'other', RouteParameterSource.path),
        ('/a/acme', 'acme', RouteParameterSource.path),
      ]) {
        final detail = kernel
            .explain('GET', path, host: 'acme.example.test')
            .parameterDetails
            .firstWhere((detail) => detail.name == 'tenant');
        expect(detail.value, tenant, reason: path);
        expect(detail.source, source, reason: path);
      }
    });

    test('a domain route: the host parameters come first', () {
      final (router: _, :kernel) = build((r) {
        r.get('/who/{id}', (_) => 'x').domain('{org}.example.test');
      });
      final explained = kernel.explain(
        'GET',
        '/who/7',
        host: 'acme.example.test',
      );
      expect(explained.outcome, RouteOutcome.matched);
      expect(explained.parameters.keys, ['org', 'id']);
      expect(
        explained.parameterDetails.first.source,
        RouteParameterSource.host,
      );
      expect(
        explained.toJson()['route'],
        containsPair('domain', '{org}.example.test'),
      );
    });

    test('HEAD is answered by a GET route', () {
      final (router: _, :kernel) = build((r) {
        r.match(const ['GET'], '/only-get', (_) => 'x');
      });
      expect(kernel.explain('HEAD', '/only-get').outcome, RouteOutcome.matched);
    });

    test('the route the kernel dispatches is the one explained', () async {
      RouteEntry? dispatched;
      Object? capture(Request request) {
        dispatched = request.route;
        return 'x';
      }

      final (:router, :kernel) = build((r) {
        r.get('/posts/{id}', capture).whereNumber('id');
        r.get('/posts/{slug}', capture);
        r.get('/posts/create', capture);
        r.get('/files/{path*}', capture);
        r.get('/who', capture).domain('admin.example.test');
        r.get('/who', capture).domain('{org}.example.test');
        r.get('/who', capture);
      });
      for (final (path, host) in [
        ('/posts/12', null),
        ('/posts/hello', null),
        ('/posts/create', null),
        ('/files/a/b/c', null),
        ('/who', 'admin.example.test'),
        ('/who', 'acme.example.test'),
        ('/who', 'other.test'),
      ]) {
        dispatched = null;
        await kernel.handle(Request.fake(path: path, headers: {'host': ?host}));
        final explained = kernel.explain(
          'GET',
          path,
          host: host ?? 'localhost',
        );
        expect(dispatched, isNotNull, reason: '$path $host');
        expect(explained.route, same(dispatched), reason: '$path $host');
      }
      expect(router.routes, hasLength(7));
    });
  });

  group('the middleware', () {
    test('a second kernel runs the cached layer on a plain route', () async {
      final trace = <String>[];
      final (:router, :kernel) = build((r) {
        r.bindModel('post', Post.definition);
        r.get('/plain', (_) {
          trace.add('handler');
          return 'ok';
        });
      });
      final second = HttpKernel(
        router: router,
        middleware: kernel.middleware,
        exceptions: ExceptionHandler(),
      );

      Future<void> dispatch(HttpKernel k) async {
        trace.clear();
        final response = k.handle(Request.fake(path: '/plain'));
        trace.add('returned');
        await response;
      }

      // Only the owner skips its own layer. The cached layer in the
      // second kernel awaits resolveBindings before calling the handler.
      await dispatch(kernel);
      expect(trace, ['handler', 'returned']);
      await dispatch(second);
      expect(trace, ['returned', 'handler']);
    });

    test('an explanation leaves dispatch as it was', () async {
      final trace = <String>[];
      final (:router, :kernel) = build((r) {
        r.bindModel('post', Post.definition);
        r.get('/plain', (_) {
          trace.add('handler');
          return 'ok';
        });
      });
      final second = HttpKernel(
        router: router,
        middleware: kernel.middleware,
        exceptions: ExceptionHandler(),
      );
      // Before any dispatch: the explanation must not claim the route's
      // cached bindings layer for the second kernel.
      second.explain('GET', '/plain');
      final response = kernel.handle(Request.fake(path: '/plain'));
      trace.add('returned');
      await response;
      expect(trace, ['handler', 'returned']);
    });

    test('two kernels recognize the same cached bindings layer', () {
      final (:router, :kernel) = build((r) {
        r.bindModel('post', Post.definition);
        r.get('/posts/{post}', (_) => 'ok');
        r.get('/plain', (_) => 'ok');
      });
      final second = HttpKernel(
        router: router,
        middleware: kernel.middleware,
        exceptions: ExceptionHandler(),
      );
      for (final k in [kernel, second]) {
        final layer = k.explain('GET', '/posts/1').middleware.last;
        expect(layer.origin, MiddlewareOrigin.bindings);
        expect(layer.label, 'SubstituteBindings');
        expect(
          k.explain('GET', '/plain').middleware.single.origin,
          MiddlewareOrigin.global,
        );
      }
    });

    test('repeated explanations reuse compiled middleware', () {
      var calls = 0;
      final registry = MiddlewareRegistry()
        ..aliasFactory('count', (args) {
          calls++;
          return Stamp(args.single);
        });
      final router = Router();
      router.get('/a', (_) => 'ok').middleware(['count:one']);
      router.compile(registry);
      expect(calls, 1);
      final kernel = HttpKernel(
        router: router,
        middleware: registry,
        exceptions: ExceptionHandler(),
      );
      final first = kernel.explain('GET', '/a').middleware.single;
      final second = kernel.explain('GET', '/a').middleware.single;
      expect(second.middleware, same(first.middleware));
      expect(calls, 1);
    });

    test('global, group and route, in the order they run', () {
      final (router: _, :kernel) = build((r) {
        r.group((g) {
          g
              .get('/stack', (_) => 'x')
              .middleware(['tag:own', 'first'])
              .withoutMiddleware(['tag:x']);
        }, middleware: ['stack', 'login']);
      });
      final explained = kernel.explain('GET', '/stack');
      final running = [
        for (final m in explained.middleware)
          if (m.status == MiddlewareStatus.runs) (m.label, m.origin, m.group),
      ];
      expect(running, [
        ('Global', MiddlewareOrigin.global, null),
        // Priority puts First before the others, as the kernel runs them.
        ('first', MiddlewareOrigin.route, null),
        ('stamp', MiddlewareOrigin.group, 'stack'),
        ('login', MiddlewareOrigin.group, null),
        ('tag:own', MiddlewareOrigin.route, null),
      ]);
      final left = [
        for (final m in explained.middleware)
          if (m.status != MiddlewareStatus.runs)
            (m.label, m.origin, m.group, m.status),
      ];
      expect(left, [
        ('tag:x', MiddlewareOrigin.group, 'stack', MiddlewareStatus.excluded),
      ]);
    });

    test('a middleware named twice runs once: the second is a duplicate', () {
      final (router: _, :kernel) = build((r) {
        r.group((g) {
          g.get('/twice', (_) => 'x').middleware(['stamp']);
        }, middleware: ['stamp']);
      });
      final explained = kernel.explain('GET', '/twice');
      expect(
        [for (final m in explained.middleware) (m.label, m.origin, m.status)],
        [
          ('Global', MiddlewareOrigin.global, MiddlewareStatus.runs),
          ('stamp', MiddlewareOrigin.group, MiddlewareStatus.runs),
          ('stamp', MiddlewareOrigin.route, MiddlewareStatus.duplicate),
        ],
      );
    });

    test('the bindings run after the last RunsBeforeBindings', () {
      final (router: _, :kernel) = build((r) {
        r.bind('item', (value, request) => value);
        r.get('/items/{item}', (_) => 'x').middleware(['stamp', 'login']);
      });
      final explained = kernel.explain('GET', '/items/3');
      expect(
        [
          for (final m in explained.middleware)
            if (m.status == MiddlewareStatus.runs) (m.label, m.origin),
        ],
        [
          ('Global', MiddlewareOrigin.global),
          ('stamp', MiddlewareOrigin.route),
          ('login', MiddlewareOrigin.route),
          ('SubstituteBindings', MiddlewareOrigin.bindings),
        ],
      );
    });

    test('no bindings layer when nothing is bound', () {
      final (router: _, :kernel) = build((r) {
        r.bind('item', (value, request) => value);
        r.get('/plain', (_) => 'x');
      });
      expect(
        [for (final m in kernel.explain('GET', '/plain').middleware) m.label],
        ['Global'],
      );
    });

    test('a route without parameters lists the bindings behind a '
        'RunsBeforeBindings, which may supply them', () async {
      final bound = <Object?>[];
      final (router: _, :kernel) = build((r) {
        r.bind('item', (value, request) => 'bound $value');
        r
            .get('/mine', (request) {
              bound.add(request.binding<String>('item'));
              return 'x';
            })
            .middleware(['stamp', const SuppliesItem(), 'first']);
        r.get('/plain', (_) => 'x').middleware(['stamp']);
      });
      List<(String, MiddlewareOrigin)> running(String path) => [
        for (final m in kernel.explain('GET', path).middleware)
          if (m.status == MiddlewareStatus.runs) (m.label, m.origin),
      ];
      expect(kernel.explain('GET', '/mine').parameters, isEmpty);
      expect(running('/mine'), [
        ('Global', MiddlewareOrigin.global),
        ('first', MiddlewareOrigin.route),
        ('stamp', MiddlewareOrigin.route),
        ('SuppliesItem', MiddlewareOrigin.route),
        ('SubstituteBindings', MiddlewareOrigin.bindings),
      ]);
      // Without one the bindings would run first, with nothing to bind.
      expect(running('/plain'), [
        ('Global', MiddlewareOrigin.global),
        ('stamp', MiddlewareOrigin.route),
      ]);
      // As the kernel runs it: the key the middleware supplied is bound.
      final response = await kernel.handle(Request.fake(path: '/mine'));
      expect(response.status, 200);
      expect(bound, ['bound 7']);
    });

    test('a miss runs the global middleware only', () {
      final (router: _, :kernel) = build((r) {
        r.get('/a', (_) => 'x').middleware(['stamp']);
      });
      expect(
        [for (final m in kernel.explain('GET', '/b').middleware) m.label],
        ['Global'],
      );
    });

    test('the routes of withRouting(web:) run the web group', () async {
      final app = Application.configure(basePath: '.')
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withMiddleware(
            (middleware) => middleware
              ..alias('csrf', const Stamp('csrf'))
              ..alias('session', const First())
              ..group('web', const <Object>['session', 'csrf']),
          )
          .withRouting(
            web: (router) =>
                router.get('/hook', (_) => 'x').withoutMiddleware(['csrf']),
          )
          .create();
      await app.bootForInspection();
      addTearDown(app.shutdown);
      final explained = app.kernel.explain('POST', '/hook');
      expect(explained.outcome, RouteOutcome.methodNotAllowed);
      final hook = app.kernel.explain('GET', '/hook');
      final fromWeb = [
        for (final m in hook.middleware)
          if (m.group == 'web') m,
      ];
      expect(
        [for (final m in fromWeb) (m.label, m.origin, m.status)],
        [
          ('session', MiddlewareOrigin.group, MiddlewareStatus.runs),
          ('csrf', MiddlewareOrigin.group, MiddlewareStatus.excluded),
        ],
      );
    });
  });

  group('the bindings', () {
    test('model, column, scope and trash, without a query', () {
      final (:router, :kernel) = build((r) {
        r
          ..bindModel('author', Author.definition)
          ..bindModel('post', Post.definition)
          ..bind('tag', (value, request) => value, orFail: false);
        r
            .get('/authors/{author}/posts/{post:slug}/{tag}', (_) => 'x')
            .withTrashed();
      });
      final explained = kernel.explain('GET', '/authors/7/posts/hello/red');
      final [author, post, tag] = explained.bindings;
      expect(author.parameter, 'author');
      expect(author.value, '7');
      expect(author.model, same(Author.definition));
      expect(author.column, 'id');
      expect(author.scoped, isFalse);
      expect(author.withTrashed, isFalse);
      expect(author.refused, isFalse);
      expect(post.model, same(Post.definition));
      expect(post.column, 'slug');
      // A column after a bound model scopes it to its parent.
      expect(post.scoped, isTrue);
      expect(post.withTrashed, isTrue);
      expect(tag.model, isNull);
      expect(tag.orFail, isFalse);
      expect(router.hasBindings, isTrue);
    });

    test('typed keys use the application parser only up to refusal', () {
      final parsed = <String>[];
      final typed = ModelDefinition<Author>(
        table: 'authors',
        factory: Author.new,
        idType: IdType<int>(
          parse: (value) {
            parsed.add(value);
            if (value == '0') {
              throw const FormatException('Expected a positive ID');
            }
            return int.parse(value);
          },
          fromRow: (value) => value! as int,
        ),
      );
      final (router: _, :kernel) = build((r) {
        r.bindModel('first', typed);
        r.bindModel('second', typed);
        r.get('/pair/{first}/{second}', (_) => 'ok');
      });
      expect(
        kernel.explain('GET', '/pair/0/2').bindings.single.refused,
        isTrue,
      );
      expect(parsed, ['0']);
      expect(kernel.explain('GET', '/pair/1/2').bindings.last.refused, isFalse);
      expect(parsed, ['0', '1', '2']);
    });

    test('explanation performs no binding queries in a transaction', () async {
      final app = Application.configure(basePath: '.')
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            web: (router) {
              router.bindModel('author', Author.definition);
              router.bindModel('post', Post.definition);
              router.get('/authors/{author}/posts/{post:slug}', (_) => 'ok');
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(
        () => DB.transaction(() async {
          final sql = <String>[];
          final stop = DB.listen((event) => sql.add(event.sql));
          try {
            expect(DB.inTransaction, isTrue);
            final explained = app.kernel.explain('GET', '/authors/1/posts/a');
            expect(explained.bindings.last.scoped, isTrue);
            expect(sql, isEmpty);
            expect(DB.inTransaction, isTrue);
            await DB.select('SELECT 1');
            expect(sql, isNotEmpty);
          } finally {
            stop();
          }
        }),
      );
    });

    test('refusal stops at the parent with or without missing()', () async {
      final trace = <Object>[];
      final before = TracedLogin(trace);
      final after = Traced(trace);
      final app = Application.configure(basePath: '.')
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            web: (router) {
              router.bindModel('author', Author.definition);
              router.bindModel('post', Post.definition);
              for (final path in ['plain', 'handled']) {
                final route = router
                    .get(
                      '/$path/{author}/posts/{post:slug}',
                      (_) => 'unexpected',
                    )
                    .middleware([before, after]);
                if (path == 'handled') {
                  route.missing((_) => 'gone');
                }
              }
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      for (final (prefix, status) in [('plain', 404), ('handled', 200)]) {
        trace.clear();
        final path = '/$prefix/invalid/posts/title';
        final explained = app.kernel.explain('GET', path);
        expect(explained.bindings.single.parameter, 'author');
        expect(explained.bindings.single.refused, isTrue);
        expect(explained.bindings.single.missingHandler, prefix == 'handled');
        expect(
          explained.middleware.firstWhere((m) => m.middleware == before).status,
          MiddlewareStatus.runs,
        );
        final last = explained.middleware.last;
        expect(last.middleware, same(after));
        expect(last.toJson()['status'], 'unreachable');
        expect(trace, isEmpty);
        final response = await app.run(
          () => app.kernel.handle(Request.fake(path: path)),
        );
        expect(response.status, status);
        expect(trace, [before]);
      }
    });

    test('a word for an integer key is refused before any query', () {
      final (router: _, :kernel) = build((r) {
        r.bindModel('author', Author.definition);
        r.get('/authors/{author}', (_) => 'x');
      });
      final author = kernel.explain('GET', '/authors/ann').bindings.single;
      expect(author.refused, isTrue);
      expect(
        kernel.explain('GET', '/authors/12').bindings.single.refused,
        isFalse,
      );
    });

    test('scope can depend on a resolver but never on an unbound value', () {
      final (router: _, :kernel) = build((r) {
        r
          ..bindModel('author', Author.definition)
          ..bindModel('post', Post.definition)
          ..bind('tag', (value, request) => Author());
        r.get('/r/{tag}/{post:slug}', (_) => 'x');
        r.get('/u/{tag}/{post:slug}', (_) => 'x').withoutScopedBindings();
        r.get('/f/{author}/{free}/{post:slug}', (_) => 'x');
      });
      final afterResolver = kernel.explain('GET', '/r/red/hello').bindings;
      expect(afterResolver.first.orFail, isTrue);
      expect(afterResolver.last.scoped, isNull);
      expect(afterResolver.last.toJson(), containsPair('scoped', null));
      expect(
        kernel.explain('GET', '/u/red/hello').bindings.last.scoped,
        isFalse,
      );
      final afterFree = kernel.explain('GET', '/f/1/x/hello').bindings;
      expect([for (final b in afterFree) b.parameter], ['author', 'post']);
      expect(afterFree.last.scoped, isFalse);
    });

    test('a missing() handler answers instead of the 404', () {
      final (router: _, :kernel) = build((r) {
        r.bindModel('author', Author.definition);
        r.get('/m/{author}', (_) => 'x').missing((_) => 'gone');
        r.get('/n/{author}', (_) => 'x');
      });
      final handled = kernel.explain('GET', '/m/ann').bindings.single;
      expect(handled.refused, isTrue);
      expect(handled.missingHandler, isTrue);
      expect(
        kernel.explain('GET', '/n/ann').bindings.single.missingHandler,
        isFalse,
      );
    });

    test('scopeBindings and withoutScopedBindings', () {
      final (router: _, :kernel) = build((r) {
        r
          ..bindModel('author', Author.definition)
          ..bindModel('post', Post.definition);
        r.get('/s/{author}/{post}', (_) => 'x').scopeBindings();
        r.get('/u/{author}/{post:slug}', (_) => 'x').withoutScopedBindings();
        r.get('/n/{author}/{post}', (_) => 'x');
      });
      expect(kernel.explain('GET', '/s/1/2').bindings.last.scoped, isTrue);
      expect(kernel.explain('GET', '/u/1/x').bindings.last.scoped, isFalse);
      expect(kernel.explain('GET', '/n/1/2').bindings.last.scoped, isFalse);
    });
  });

  group('a miss', () {
    test('candidates checks all methods, including HEAD via GET', () {
      final (:router, kernel: _) = build((r) {
        r.get('/a', (_) => 'ok');
        r.match(['PUT', 'PATCH'], '/b', (_) => 'ok');
        r.match(['GET'], '/c', (_) => 'ok');
      });
      for (final (path, methods) in [
        ('/a', ['GET', 'HEAD']),
        ('/b', ['put', 'PATCH']),
        ('/c', ['HEAD']),
      ]) {
        for (final method in methods) {
          expect(router.lookup(method, path), isNotNull);
          expect(router.candidates(method, path), isEmpty);
        }
        expect(
          router.candidates('DELETE', path).single.rejection,
          RouteRejection.method,
        );
      }
    });

    test('405: the allowed methods and the routes that answer them', () {
      final (:router, :kernel) = build((r) {
        r.get('/posts', (_) => 'x').name('posts.index');
        r.post('/posts', (_) => 'x').name('posts.store');
      });
      final explained = kernel.explain('DELETE', '/posts');
      expect(explained.outcome, RouteOutcome.methodNotAllowed);
      expect(explained.isMatch, isFalse);
      expect(explained.status, 405);
      expect(explained.allowedMethods, ['GET', 'HEAD', 'POST']);
      expect(
        [
          for (final c in explained.candidates)
            (c.route.routeName, c.rejection),
        ],
        [
          ('posts.index', RouteRejection.method),
          ('posts.store', RouteRejection.method),
        ],
      );
      expect(router.routes, hasLength(2));
    });

    test('404: the constraint that failed, on which parameter and value', () {
      final (router: _, :kernel) = build((r) {
        r.get('/posts/{id}', (_) => 'x').whereNumber('id');
      });
      final explained = kernel.explain('GET', '/posts/abc');
      expect(explained.outcome, RouteOutcome.notFound);
      expect(explained.status, 404);
      final candidate = explained.candidates.single;
      expect(candidate.rejection, RouteRejection.constraint);
      expect(candidate.parameter, 'id');
      expect(candidate.value, 'abc');
      expect(candidate.pattern, RoutePatterns.number.pattern);
    });

    test('404: a router-wide pattern fails too', () {
      final (router: _, :kernel) = build((r) {
        r.pattern('id', r'\d+');
        r.get('/posts/{id}', (_) => 'x');
      });
      final candidate = kernel.explain('GET', '/posts/abc').candidates.single;
      expect(candidate.rejection, RouteRejection.constraint);
      expect(candidate.parameter, 'id');
    });

    test('404: a constraint on a host parameter', () {
      final (router: _, :kernel) = build((r) {
        r
            .get('/who', (_) => 'x')
            .domain('{org}.example.test')
            .whereAlpha('org');
      });
      final candidate = kernel
          .explain('GET', '/who', host: '42.example.test')
          .candidates
          .single;
      expect(candidate.rejection, RouteRejection.constraint);
      expect(candidate.parameter, 'org');
      expect(candidate.value, '42');
    });

    test('404: the domain does not match the host', () {
      final (router: _, :kernel) = build((r) {
        r.get('/admin', (_) => 'x').domain('admin.example.test');
      });
      final explained = kernel.explain('GET', '/admin', host: 'example.test');
      expect(explained.outcome, RouteOutcome.notFound);
      final candidate = explained.candidates.single;
      expect(candidate.rejection, RouteRejection.domain);
      expect(candidate.route.domainPattern!.source, 'admin.example.test');
    });

    test('another method that fails its constraint is listed as such', () {
      final (router: _, :kernel) = build((r) {
        r.get('/posts/{id}', (_) => 'x').whereNumber('id');
      });
      final explained = kernel.explain('POST', '/posts/abc');
      expect(explained.outcome, RouteOutcome.notFound);
      expect(explained.candidates.single.rejection, RouteRejection.constraint);
    });

    test('a route with GET and HEAD is listed once', () {
      final (router: _, :kernel) = build((r) {
        r.get('/a', (_) => 'x');
      });
      expect(kernel.explain('POST', '/a').candidates, hasLength(1));
    });

    test('the candidates come in registration order', () {
      final (router: _, :kernel) = build((r) {
        r.post('/x', (_) => 'x').name('first');
        // A domain route compiles first, so its tree comes first.
        r.get('/x', (_) => 'x').name('second').domain('a.example.test');
      });
      expect(
        [
          for (final c in kernel.explain('DELETE', '/x').candidates)
            c.route.routeName,
        ],
        ['first', 'second'],
      );
    });

    test('a route reached in several ways: the one in which only the method '
        'is wrong counts', () {
      final (:router, :kernel) = build((r) {
        r
            .post('/{dir}/{file}/{rev?}', (_) => 'x')
            .where('dir', '[a-z/]+')
            .where('file', '[a-z/]+');
      });
      expect(router.lookup('POST', '/a/b/1'), isNotNull);
      final candidate = router.candidates('GET', '/a/b/1').single;
      expect(candidate.rejection, RouteRejection.method);
      expect(candidate.parameters, {'dir': 'a', 'file': 'b', 'rev': '1'});
      expect(
        kernel.explain('GET', '/a/b/1').outcome,
        RouteOutcome.methodNotAllowed,
      );
      // Here it is the last way in which nothing else is wrong.
      final (router: last, kernel: _) = build((r) {
        r
            .post('/{dir}/{file}/{rev?}', (_) => 'x')
            .where('dir', '[a-z/]+')
            .whereNumber('file');
      });
      expect(last.lookup('POST', '/a/b/1'), isNotNull);
      final other = last.candidates('GET', '/a/b/1').single;
      expect(other.rejection, RouteRejection.method);
      expect(other.parameters, {'dir': 'a/b', 'file': '1'});
      // With the values that the lookup of its own method gives.
      final (router: both, kernel: _) = build((r) {
        r
            .post('/{dir}/{file}', (_) => 'x')
            .where('dir', '.*')
            .where('file', '.*');
      });
      expect(
        both.candidates('GET', '/a/b/c').single.parameters,
        both.lookup('POST', '/a/b/c')!.params,
      );
      final (router: optional, kernel: _) = build((r) {
        r.post('/{dir}/{file?}', (_) => 'x').where('dir', '.*');
      });
      expect(
        optional.candidates('GET', '/a/b').single.parameters,
        optional.lookup('POST', '/a/b')!.params,
      );
      // In none of them: the constraint, as before.
      expect(
        router.candidates('GET', '/a/1/2').single.rejection,
        RouteRejection.constraint,
      );
    });

    test('Router.candidates: GET answers HEAD', () {
      final (:router, kernel: _) = build((r) {
        r.match(const ['GET'], '/a', (_) => 'x');
        r.post('/a', (_) => 'x');
      });
      expect(
        [for (final c in router.candidates('HEAD', '/a')) c.route.methods],
        [
          ['POST'],
        ],
      );
    });

    test('nothing of that shape: no candidates', () {
      final (router: _, :kernel) = build((r) {
        r.get('/a', (_) => 'x');
      });
      final explained = kernel.explain('GET', '/b/c');
      expect(explained.outcome, RouteOutcome.notFound);
      expect(explained.candidates, isEmpty);
      expect(explained.fallbackRegistered, isFalse);
    });

    test('the fallback answers a GET miss, never another method', () {
      final (router: _, :kernel) = build((r) {
        r.post('/form', (_) => 'x');
        r.fallback((_) => 'fallback').middleware(['stamp']);
      });
      final get = kernel.explain('GET', '/form');
      expect(get.outcome, RouteOutcome.fallback);
      expect(get.isMatch, isFalse);
      expect(get.route!.isFallback, isTrue);
      expect(get.fallbackRegistered, isTrue);
      // Why nothing else answered.
      expect(get.candidates.single.rejection, RouteRejection.method);
      expect([for (final m in get.middleware) m.label], ['Global', 'stamp']);
      final put = kernel.explain('PUT', '/form');
      expect(put.outcome, RouteOutcome.methodNotAllowed);
      expect(put.fallbackRegistered, isTrue);
      expect(put.route, isNull);
    });

    test('OPTIONS without a route: the kernel answers with Allow', () {
      final (router: _, :kernel) = build((r) {
        r.get('/a', (_) => 'x');
      });
      final explained = kernel.explain('OPTIONS', '/a');
      expect(explained.outcome, RouteOutcome.automaticOptions);
      expect(explained.status, 200);
      expect(explained.allowedMethods, ['GET', 'HEAD']);
    });

    test('withUpstream: every miss goes to the upstream', () {
      final (router: _, :kernel) = build((r) {
        r.get('/a', (_) => 'x');
      });
      kernel.unmatched = (request) async => Response.text('upstream');
      final explained = kernel.explain('POST', '/a');
      expect(explained.outcome, RouteOutcome.upstream);
      expect(explained.status, isNull);
      expect(explained.allowedMethods, ['GET', 'HEAD']);
      expect(kernel.explain('GET', '/a').outcome, RouteOutcome.matched);
    });
  });

  group('the explanation agrees with a real request', () {
    late List<Object> trace;
    late Router router;
    late HttpKernel kernel;

    setUp(() {
      trace = [];
      final registry = MiddlewareRegistry()
        ..use([Traced(trace), TracedFirst(trace)])
        ..alias('a', Traced(trace))
        ..alias('b', Traced(trace))
        ..alias('c', Traced(trace))
        ..alias('first', TracedFirst(trace))
        ..alias('login', TracedLogin(trace))
        ..group('pair', const <Object>['a', 'b'])
        ..priority(const [TracedFirst, TracedLogin]);
      router = Router()
        ..bind('item', (value, request) {
          trace.add('bindings');
          return value;
        });
      router.group((r) {
        r
            .get('/traced/{item}', (_) => 'ok')
            .middleware(['c', 'login', 'first', 'a'])
            .withoutMiddleware(['b']);
        r.get('/plain', (_) => 'ok').middleware(['c']);
        r.post('/form', (_) => 'ok');
      }, middleware: ['pair', 'login']);
      router.compile(registry);
      kernel = HttpKernel(
        router: router,
        middleware: registry,
        exceptions: ExceptionHandler(),
      );
    });

    /// What [explained] says runs, as the trace records it: the bindings
    /// layer calls the resolver (which traces) only with a parameter.
    List<Object> runs(RouteExplanation explained) => [
      for (final m in explained.middleware)
        if (m.status == MiddlewareStatus.runs)
          if (m.origin != MiddlewareOrigin.bindings)
            m.middleware
          else if (explained.parameters.isNotEmpty)
            'bindings',
    ];

    test('the middleware run in the order explained', () async {
      for (final path in ['/traced/7', '/plain']) {
        trace.clear();
        final response = await kernel.handle(Request.fake(path: path));
        expect(response.status, 200, reason: path);
        final explained = kernel.explain('GET', path);
        expect(trace, isNotEmpty);
        expect(runs(explained), orderedEquals(trace), reason: path);
      }
      // Global, priority, groups, withoutMiddleware and duplicates all
      // played a part.
      final explained = kernel.explain('GET', '/traced/7');
      expect(
        {for (final m in explained.middleware) m.status},
        unorderedEquals([
          MiddlewareStatus.runs,
          MiddlewareStatus.excluded,
          MiddlewareStatus.duplicate,
        ]),
      );
      expect({
        for (final m in explained.middleware) m.origin,
      }, unorderedEquals(MiddlewareOrigin.values));
    });

    test('a miss runs the global middleware only, as explained', () async {
      trace.clear();
      await kernel.handle(Request.fake(path: '/nothing'));
      expect(runs(kernel.explain('GET', '/nothing')), orderedEquals(trace));
    });

    test('404, 405 and OPTIONS: the status and Allow of the kernel', () async {
      for (final (method, path) in [
        ('GET', '/nothing'),
        ('DELETE', '/plain'),
        ('GET', '/form'),
        ('OPTIONS', '/plain'),
        ('POST', '/traced/1'),
      ]) {
        final response = await kernel.handle(
          Request.fake(method: method, path: path),
        );
        final explained = kernel.explain(method, path);
        expect(explained.status, response.status, reason: '$method $path');
        expect(
          response.headers['allow'],
          response.status == 404 ? isNull : explained.allowedMethods.join(', '),
          reason: '$method $path',
        );
      }
    });

    test('the fallback answers what is explained as fallback', () async {
      final fallback = Router()..post('/form', (_) => 'form');
      fallback.fallback((_) => 'fallback');
      fallback.compile(kernel.middleware);
      final withFallback = HttpKernel(
        router: fallback,
        middleware: kernel.middleware,
        exceptions: ExceptionHandler(),
      );
      for (final (method, path) in [
        ('GET', '/form'),
        ('HEAD', '/nothing'),
        ('PUT', '/form'),
        ('POST', '/form'),
      ]) {
        final response = await withFallback.handle(
          Request.fake(method: method, path: path),
        );
        final explained = withFallback.explain(method, path);
        final answered = response.status == 200 && method != 'POST';
        expect(
          explained.outcome == RouteOutcome.fallback,
          answered,
          reason: '$method $path',
        );
        if (method == 'GET') {
          expect(await response.bodyText(), 'fallback');
        }
      }
    });

    test('the upstream answers what is explained as upstream', () async {
      kernel.unmatched = (request) async => Response.text('upstream');
      for (final (method, path) in [
        ('GET', '/nothing'),
        ('DELETE', '/plain'),
        ('GET', '/plain'),
      ]) {
        final response = await kernel.handle(
          Request.fake(method: method, path: path),
        );
        expect(
          kernel.explain(method, path).outcome == RouteOutcome.upstream,
          await response.bodyText() == 'upstream',
          reason: '$method $path',
        );
      }
    });

    test('a rejected candidate is one the lookup rejects', () {
      final r = Router()..pattern('id', r'\d+');
      r.get('/p/{id}', (_) => 'x');
      r.get('/p/{slug}', (_) => 'x').whereAlpha('slug');
      r
          .get('/h/{x}', (_) => 'x')
          .domain('{org}.example.test')
          .whereAlpha('org');
      r.compile(MiddlewareRegistry());
      for (final (path, host) in [
        ('/p/a-1', null),
        ('/h/1', '42.example.test'),
        ('/h/1', 'other.test'),
      ]) {
        expect(r.lookup('GET', path, host: host), isNull);
        final candidates = r.candidates('GET', path, host: host);
        expect(candidates, isNotEmpty);
        for (final c in candidates) {
          final domain = c.route.domainPattern;
          final fromHost = host == null ? null : domain?.match(host);
          expect(
            c.rejection == RouteRejection.domain
                ? domain != null && fromHost == null
                : !c.route.matchesConstraints(c.parameters, r.patterns),
            isTrue,
            reason: '$path $host ${c.route}',
          );
        }
      }
    });
  });

  test('toJson', () {
    final (router: _, :kernel) = build((r) {
      r.bindModel('post', Post.definition);
      r
          .get('/posts/{post}', (_) => 'x')
          .name('posts.show')
          .whereNumber('post')
          .middleware(['stamp']);
    });
    final json = jsonDecode(
      jsonEncode(kernel.explain('GET', '/posts/5').toJson()),
    ) as Map<String, Object?>;
    expect(json['request'], {
      'method': 'GET',
      'path': '/posts/5',
      'host': null,
    });
    expect(json['outcome'], 'matched');
    expect(json['status'], isNull);
    expect(json['route'], {
      'name': 'posts.show',
      'methods': ['GET', 'HEAD'],
      'uri': '/posts/{post}',
      'action': 'Closure',
      'domain': null,
      'fallback': false,
    });
    expect(json['parameters'], [
      {
        'name': 'post',
        'value': '5',
        'source': 'path',
        'constraint': RoutePatterns.number.pattern,
        'constraintFrom': 'route',
      },
    ]);
    expect(json['bindings'], [
      {
        'parameter': 'post',
        'value': '5',
        'model': 'App\\Models\\Post',
        'table': 'posts',
        'column': 'id',
        'scoped': false,
        'withTrashed': false,
        'refused': false,
        'missingHandler': false,
        'orFail': true,
      },
    ]);
    expect(json['middleware'], [
      {
        'middleware': 'Global',
        'origin': 'global',
        'group': null,
        'status': 'runs',
      },
      // No RunsBeforeBindings: the bindings run first.
      {
        'middleware': 'SubstituteBindings',
        'origin': 'bindings',
        'group': null,
        'status': 'runs',
      },
      {
        'middleware': 'stamp',
        'origin': 'route',
        'group': null,
        'status': 'runs',
      },
    ]);
    expect(json['allowedMethods'], ['GET', 'HEAD']);
    expect(json['candidates'], isEmpty);
    expect(json['fallback'], {'registered': false, 'answers': false});

    final miss = jsonDecode(
      jsonEncode(kernel.explain('GET', '/posts/x').toJson()),
    ) as Map<String, Object?>;
    expect(miss['outcome'], 'notFound');
    expect(miss['status'], 404);
    expect(miss['route'], isNull);
    expect(miss['candidates'], [
      {
        'name': 'posts.show',
        'methods': ['GET', 'HEAD'],
        'uri': '/posts/{post}',
        'domain': null,
        'rejection': 'constraint',
        'parameter': 'post',
        'value': 'x',
        'pattern': RoutePatterns.number.pattern,
      },
    ]);
  });
}
