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

final class Global implements Middleware {
  const Global();
  @override
  Future<Response> handle(Request request, Next next) => next(request);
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
        expect(explained.route, same(dispatched), reason: '$path $host');
      }
      expect(router.routes, hasLength(7));
    });
  });

  group('the middleware', () {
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

    test('after a resolver or an unbound parameter: not scoped', () {
      final (router: _, :kernel) = build((r) {
        r
          ..bindModel('author', Author.definition)
          ..bindModel('post', Post.definition)
          ..bind('tag', (value, request) => value);
        r.get('/r/{tag}/{post:slug}', (_) => 'x');
        r.get('/f/{author}/{free}/{post:slug}', (_) => 'x');
      });
      final afterResolver = kernel.explain('GET', '/r/red/hello').bindings;
      expect(afterResolver.first.orFail, isTrue);
      expect(afterResolver.last.scoped, isFalse);
      final afterFree = kernel.explain('GET', '/f/1/x/hello').bindings;
      expect([for (final b in afterFree) b.parameter], ['author', 'post']);
      expect(afterFree.last.scoped, isFalse);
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
