import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// A constraint that allows a slash lets its parameter take several
/// segments, as in Laravel: `where('any', '.*')` is the catch-all of a
/// single page application.
void main() {
  Router routes(void Function(Router router) register) {
    final router = Router();
    register(router);
    return router..compile(MiddlewareRegistry());
  }

  Map<String, String>? params(Router router, String path) =>
      router.lookup('GET', path)?.params;

  RouteEntry constrain(RouteEntry route, Map<String, String> constraints) {
    constraints.forEach(route.where);
    return route;
  }

  test('where(.*) takes the rest of the path', () {
    final router = routes(
      (r) => r.get('/app/{any}', (_) => null).where('any', '.*').name('app'),
    );
    expect(params(router, '/app/a'), {'any': 'a'});
    expect(params(router, '/app/a/b/c'), {'any': 'a/b/c'});
    expect(params(router, '/app/a%20b/%C3%A9'), {'any': 'a b/é'});
    expect(params(router, '/app'), isNull);
    expect(params(router, '/other/a/b'), isNull);
  });

  test('every way to give the constraint', () {
    void check(String how, void Function(Router router) register) {
      expect(params(routes(register), '/x/a/b'), {'p': 'a/b'}, reason: how);
    }

    check('text', (r) => r.get('/x/{p}', (_) => null).where('p', '.+'));
    check('class', (r) => r.get('/x/{p}', (_) => null).where('p', '[a-z/]+'));
    check('negated', (r) => r.get('/x/{p}', (_) => null).where('p', '[^.]+'));
    check(
      'not a space',
      (r) => r.get('/x/{p}', (_) => null).where('p', r'\S+'),
    );
    check(
      'RegExp',
      (r) => r.get('/x/{p}', (_) => null).where('p', RegExp('.*')),
    );
    check(
      'whereIn',
      (r) => r.get('/x/{p}', (_) => null).whereIn('p', ['c', 'a/b']),
    );
    check(
      'pattern',
      (r) => r
        ..pattern('p', '.*')
        ..get('/x/{p}', (_) => null),
    );
    check(
      'group',
      (r) => r.group(
        prefix: 'x',
        where: {'p': '.*'},
        (r) => r.get('/{p}', (_) => null),
      ),
    );
  });

  test('a constraint without a slash keeps one segment', () {
    for (final pattern in ['[^/]+', '[a-z]+', r'\d+', r'\w+', r'[\w.-]+']) {
      final router = routes(
        (r) => r.get('/x/{p}', (_) => null).where('p', pattern),
      );
      expect(params(router, '/x/a/b'), isNull, reason: pattern);
      expect(params(router, '/x/1/2'), isNull, reason: pattern);
    }
    // A RegExp that is not anchored is asked for the whole text.
    final loose = routes(
      (r) => r.get('/x/{p}', (_) => null).where('p', RegExp('^v.')),
    );
    expect(params(loose, '/x/v1'), {'p': 'v1'});
    expect(params(loose, '/x/v1/b'), isNull);
  });

  test('the constraint holds for the text with its slashes', () {
    final router = routes(
      (r) => r.get('/x/{p}', (_) => null).whereIn('p', ['a/b', 'c']),
    );
    expect(params(router, '/x/a/c'), isNull);
    expect(params(router, '/x/a/b/c'), isNull);
    expect(params(router, '/x/c'), {'p': 'c'});
  });

  test('text and parameters may follow it', () {
    final router = routes(
      (r) => r
        ..get('/f/{path}/edit', (_) => null).where('path', '.*')
        ..get(
          '/g/{path}/{id}',
          (_) => null,
        ).where('path', '.*').whereNumber('id')
        ..get(
          '/h/{lang}/{path}',
          (_) => null,
        ).where('lang', '..').where('path', '.*'),
    );
    expect(params(router, '/f/a/b/edit'), {'path': 'a/b'});
    expect(params(router, '/f/a/edit/edit'), {'path': 'a/edit'});
    expect(params(router, '/f/a/b/show'), isNull);
    expect(params(router, '/g/a/b/7'), {'path': 'a/b', 'id': '7'});
    expect(params(router, '/g/a/b/c'), isNull);
    expect(params(router, '/h/en/a/b'), {'lang': 'en', 'path': 'a/b'});
    expect(params(router, '/h/eng/a/b'), isNull);
  });

  test('/{any} answers / where the constraint takes an empty text', () {
    final all = routes((r) => r.get('/{any}', (_) => null).where('any', '.*'));
    expect(params(all, '/'), isEmpty);
    expect(params(all, '/a/b'), {'any': 'a/b'});
    final some = routes((r) => r.get('/{any}', (_) => null).where('any', '.+'));
    expect(params(some, '/'), isNull);
    final optional = routes(
      (r) => r.get('/app/{any?}', (_) => null).where('any', '.*'),
    );
    expect(params(optional, '/app'), isEmpty);
    expect(params(optional, '/app/a/b'), {'any': 'a/b'});
    final two = routes(
      (r) => r
        ..get('/{any}', (_) => null).where('any', '(a/b)?')
        ..get('/x/y', (_) => null),
    );
    expect(params(two, '/'), isEmpty);
    expect(params(two, '/x'), isNull);
  });

  test('a route with its own path goes before it', () {
    final router = routes(
      (r) => r
        ..get('/{any}', (_) => null).where('any', '.*').name('spa')
        ..get('/', (_) => null).name('home')
        ..get('/api/users', (_) => null).name('users')
        ..get('/api/{thing}/one', (_) => null).name('one'),
    );
    String? name(String path) => router.lookup('GET', path)?.value.routeName;
    expect(name('/'), 'home');
    expect(name('/api/users'), 'users');
    expect(name('/api/x/one'), 'one');
    expect(name('/api/x/two'), 'spa');
    expect(router.allowedMethods('/api/x/two'), ['GET', 'HEAD']);
  });

  test('a host, and why a route does not answer', () {
    final router = routes(
      (r) => r
          .get('/x/{p}', (_) => null)
          .where('p', '.*')
          .domain('{team}.example.test'),
    );
    expect(router.lookup('GET', '/x/a/b', host: 'one.example.test')!.params, {
      'team': 'one',
      'p': 'a/b',
    });
    expect(router.lookup('GET', '/x/a/b', host: 'example.org'), isNull);
    expect(router.candidates('POST', '/x/a/b', host: 'one.example.test'), [
      isA<RouteCandidate>().having((c) => c.parameters['p'], 'p', 'a/b'),
    ]);
  });

  test('url keeps the slashes, and the route takes what it built', () {
    final router = routes(
      (r) => r
        ..pattern('named', '.*')
        ..get('/x/{p}', (_) => null).where('p', '.*').name('x')
        ..get('/n/{named}', (_) => null).name('n')
        ..get('/one/{p}', (_) => null).name('one')
        ..get('/in/{p}', (_) => null).whereIn('p', ['a/b']).name('in'),
    );
    expect(router.url('x', params: {'p': 'a/b c/é'}), '/x/a/b%20c/%C3%A9');
    expect(router.url('n', params: {'named': 'a/b'}), '/n/a/b');
    expect(router.url('in', params: {'p': 'a/b'}), '/in/a/b');
    // A parameter of one segment has no other way to hold a slash.
    expect(router.url('one', params: {'p': 'a/b'}), '/one/a%2Fb');
    expect(params(router, '/x/a/b%20c/%C3%A9'), {'p': 'a/b c/é'});
  });

  test('url escapes the slashes of a value that would change on its way', () {
    final router = routes(
      (r) => r.get('/x/{p}', (_) => null).where('p', '.*').name('x'),
    );
    for (final value in [
      'ab//cd==', // Base64, of which a link has any.
      '/9j/4AAQ==',
      'abc/',
      'https://example.com/x',
      '/',
      'a/../b',
      './a',
    ]) {
      final url = router.url('x', params: {'p': value});
      expect(url, '/x/${Uri.encodeComponent(value)}');
      expect(params(router, url), {'p': value});
    }
    // No escape keeps a client from resolving these.
    for (final value in ['.', '..']) {
      expect(
        () => router.url('x', params: {'p': value}),
        throwsA(isA<ArgumentError>()),
      );
    }
  });

  test('a link comes back to its route with the values it was given', () {
    const base64 = '[A-Za-z0-9+/=]+';
    final router = routes(
      (r) => r
        ..get(
          '/v/{payload}/{mac}',
          (_) => null,
        ).where('payload', base64).where('mac', base64).name('token')
        ..get('/f/{path}/{version?}', (_) => null).where('path', '.*').name('f')
        ..get('/e/{path}', (_) => null).where('path', '.*').name('e')
        ..get('/e/{id}/edit', (_) => null)
        ..get('/r/{path}', (_) => null).where('path', '.*').name('r')
        ..get('/r/{rest*}', (_) => null)
        ..get('/s/{path}', (_) => null).where('path', '.*').name('s')
        ..get('/s/{path*}', (_) => null)
        ..get(
          '/t/{p}',
          (_) => null,
        ).where('p', RegExp('^(docs|blog)/')).name('t')
        ..get('/w/{p}/{rest*}', (_) => null).where('p', '.*').name('w')
        ..post('/p/{p}', (_) => null).where('p', '.*').name('p')
        ..get('/p/{rest*}', (_) => null)
        ..match(
          ['GET', 'POST'],
          '/m/{p}',
          (_) => null,
        ).where('p', '.*').name('m')
        ..post('/m/{rest*}', (_) => null)
        ..get(
          '/h/{p}',
          (_) => null,
        ).where('p', '.*').domain('{team}.example.test').name('h'),
    );
    for (final (name, given, path) in [
      ('token', {'payload': 'ab/cd', 'mac': 'xy=='}, '/v/ab/cd/xy%3D%3D'),
      ('token', {'payload': 'ab', 'mac': 'cd/xy'}, '/v/ab/cd%2Fxy'),
      ('token', {'payload': 'a/b', 'mac': 'c/d'}, '/v/a%2Fb/c%2Fd'),
      // The optional parameter would get the last segment.
      ('f', {'path': 'docs/a.txt'}, '/f/docs%2Fa.txt'),
      ('f', {'path': 'docs/a.txt', 'version': '2'}, '/f/docs/a.txt/2'),
      ('e', {'path': 'a/b'}, '/e/a/b'),
      ('e', {'path': 'a/edit'}, '/e/a%2Fedit'),
      ('r', {'path': 'a/b'}, '/r/a%2Fb'),
      ('s', {'path': 'a/b'}, '/s/a%2Fb'),
      ('t', {'p': 'docs/b'}, '/t/docs%2Fb'),
      ('w', {'p': 'a/b', 'rest': 'c/d'}, '/w/a%2Fb/c/d'),
      ('p', {'p': 'a/b'}, '/p/a/b'),
      ('m', {'p': 'a/b'}, '/m/a%2Fb'),
      ('h', {'team': 'one', 'p': 'a/b'}, '/h/a/b'),
    ]) {
      final link = Uri.parse(router.url(name, params: given));
      expect(link.path, path, reason: '$name $given');
      final match = router.lookup(
        name == 'p' ? 'POST' : 'GET',
        path,
        host: name == 'h' ? link.host : null,
      )!;
      expect(match.value.routeName, name, reason: '$name $given');
      expect(match.params, given, reason: '$name $given');
    }
  });

  test('the link of a route without a domain comes back on every host', () {
    final router = routes(
      (r) => r
        ..get('/wiki/{page}', (_) => null).where('page', '.*').name('wiki')
        ..get('/wiki/{page}/edit', (_) => null).domain('app.test')
        ..get(
          '/wiki/api/{rest*}',
          (_) => null,
        ).domain('{team}.app.test').where('team', '[a-z]+'),
    );
    for (final (page, path) in [
      ('a/b', '/wiki/a/b'),
      ('a/edit', '/wiki/a%2Fedit'),
      ('api/b', '/wiki/api%2Fb'),
    ]) {
      expect(router.url('wiki', params: {'page': page}), path);
      for (final host in [null, 'app.test', 'one.app.test', 'example.org']) {
        final match = router.lookup('GET', path, host: host)!;
        expect(match.value.routeName, 'wiki', reason: '$path $host');
        expect(match.params['page'], page, reason: '$path $host');
      }
    }
  });

  test('HEAD goes where GET does', () {
    final router = routes(
      (r) => r
        ..any('/{any}', (_) => null).where('any', '.*').name('any')
        ..match(
          ['get', 'post'],
          '/account/contact',
          (_) => null,
        ).name('contact')
        ..match(['GET'], '/about', (_) => null).name('about')
        ..ws('/live', (_, _) {}).name('live')
        ..post('/order', (_) => null).name('order'),
    );
    for (final (path, name) in [
      ('/account/contact', 'contact'),
      ('/about', 'about'),
      ('/live', 'live'),
      ('/order', 'any'),
      ('/a/b', 'any'),
    ]) {
      for (final method in ['GET', 'HEAD']) {
        final match = router.lookup(method, path)!;
        expect(match.value.routeName, name, reason: '$method $path');
      }
    }
  });

  test('a route for HEAD without GET is reached as before', () {
    for (final (kind, isFirst) in [
      for (final kind in ['get', 'match', 'any'])
        for (final isFirst in [true, false]) (kind, isFirst),
    ]) {
      final router = routes((r) {
        void files() => switch (kind) {
          'get' => r.get('/files/{path}', (_) => null),
          'match' => r.match(['GET'], '/files/{path}', (_) => null),
          _ => r.any('/files/{path}', (_) => null),
        }.where('path', '.*').name('files');
        if (isFirst) {
          files();
        }
        r
          ..match(
            ['HEAD', 'PATCH'],
            '/files/{file}',
            (_) => null,
          ).where('file', '.*').name('upload')
          ..match(
            ['HEAD'],
            '/{any}',
            (_) => null,
          ).where('any', '.*').name('other');
        if (!isFirst) {
          files();
        }
      });
      String? name(String method, String path) =>
          router.lookup(method, path)?.value.routeName;
      final reason = '$kind, first: $isFirst';
      for (final path in ['/files/1', '/files/a/b']) {
        expect(name('GET', path), 'files', reason: reason);
        // Of two that name a method the first goes first.
        expect(
          name('HEAD', path),
          kind != 'match' && isFirst ? 'files' : 'upload',
          reason: reason,
        );
        expect(
          name('PATCH', path),
          kind == 'any' && isFirst ? 'files' : 'upload',
          reason: reason,
        );
      }
      expect(name('HEAD', '/else'), 'other', reason: reason);
      expect(name('GET', '/else'), isNull, reason: reason);
      if (kind != 'any') {
        expect(
          router.url('files', params: {'path': 'a/b'}),
          '/files/a/b',
          reason: reason,
        );
      }
    }
  });

  test('a route for HEAD without GET changes nothing for the others', () {
    // Each may name its wildcard as it likes.
    final wildcards = routes(
      (r) => r
        ..match(['GET'], '/files/{path*}', (_) => null).name('get')
        ..match(['HEAD'], '/files/{rest*}', (_) => null).name('head')
        ..ws('/live/{path*}', (_, _) {}).name('live')
        ..match(['HEAD', 'POST'], '/live/{rest*}', (_) => null).name('other'),
    );
    for (final (method, path, name, params) in [
      ('GET', '/files/a/b', 'get', {'path': 'a/b'}),
      ('HEAD', '/files/a/b', 'head', {'rest': 'a/b'}),
      ('GET', '/live/a/b', 'live', {'path': 'a/b'}),
      ('HEAD', '/live/a/b', 'other', {'rest': 'a/b'}),
    ]) {
      final match = wildcards.lookup(method, path)!;
      expect(match.value.routeName, name, reason: '$method $path');
      expect(match.params, params, reason: '$method $path');
    }
    // Nor does it change who goes first among them.
    final tenants = routes(
      (r) => r
        ..get('/{tenant}/settings', (_) => null).name('settings')
        ..match(['HEAD'], '/{bucket}/{key}', (_) => null).name('bucket'),
    );
    expect(tenants.lookup('HEAD', '/a/settings')!.value.routeName, 'settings');
    expect(tenants.lookup('HEAD', '/a/b')!.value.routeName, 'bucket');
    final two = routes(
      (r) => r
        ..get('/{a}/{x}', (_) => null).name('first')
        ..get('/{b}/{y}', (_) => null).name('second')
        ..match(['HEAD'], '/{b}/special', (_) => null).name('special'),
    );
    for (final method in ['GET', 'HEAD']) {
      expect(two.lookup(method, '/1/2')!.value.routeName, 'first');
    }
  });

  test('a route for HEAD whose parameter takes a slash comes after those that '
      'have the path without it, for GET too', () {
    final router = routes(
      (r) => r
        ..match(
          ['HEAD'],
          '/files/{name}',
          (_) => null,
        ).where('name', '[a-z/]+').name('head')
        ..match(['GET'], '/files/{dir}/{file}', (_) => null).name('two')
        ..match(
          ['GET'],
          '/files/{all}',
          (_) => null,
        ).where('all', '.*').name('all'),
    );
    String? name(String path) => router.lookup('HEAD', path)?.value.routeName;
    expect(name('/files/a'), 'head');
    expect(name('/files/a/b'), 'two');
    // No route has it without a slash in a value: HEAD's own goes first.
    expect(name('/files/a/b/c'), 'head');
    expect(name('/files/a/b/1'), 'all');
    // And its links come back to it.
    for (final (value, link) in [
      ('a/b', '/files/a%2Fb'),
      ('a/b/c', '/files/a/b/c'),
    ]) {
      expect(router.url('head', params: {'name': value}), link);
      expect(name(link), 'head');
      expect(router.lookup('HEAD', link)!.params, {'name': value});
    }
  });

  test('on the host of a domain its route goes first, for HEAD too', () {
    final router = routes(
      (r) => r
        ..match(['HEAD'], '/x', (_) => null).name('head')
        ..match(['GET'], '/x', (_) => null).name('team').domain('{t}.app.test')
        ..match(
          ['HEAD'],
          '/x',
          (_) => null,
        ).name('team.head').domain('{t}.app.test')
        ..get('/x', (_) => null).name('admin').domain('admin.app.test'),
    );
    for (final (host, get, head) in [
      ('admin.app.test', 'admin', 'admin'),
      ('one.app.test', 'team', 'team.head'),
      ('example.org', null, 'head'),
    ]) {
      expect(router.lookup('GET', '/x', host: host)?.value.routeName, get);
      expect(router.lookup('HEAD', '/x', host: host)?.value.routeName, head);
    }
  });

  test('before the compile no route answers, and url escapes the slashes', () {
    final router = Router()
      ..get('/x/{p}', (_) => null).where('p', '.*').name('x');
    expect(router.url('x', params: {'p': 'a/b'}), '/x/a%2Fb');
  });

  test('any value of any such route comes back', () {
    final random = Random(1350);
    const letters = ['a', '7', '.', '/', '//', ' ', '=', 'é', '%', '-'];
    var slashes = 0;
    for (var round = 0; round < 3000; round++) {
      final names = ['a', 'b', 'c'].sublist(0, 1 + random.nextInt(3));
      final several = {
        for (final name in names)
          if (random.nextBool())
            name: ['.*', '.+', r'[^\\]+'][random.nextInt(3)],
      };
      final optional = random.nextBool();
      final path = StringBuffer();
      for (final name in names) {
        path.write(random.nextInt(3) == 0 ? '/fix' : '');
        path.write(optional && name == names.last ? '/{$name?}' : '/{$name}');
      }
      final router = routes(
        (r) => constrain(r.get('$path', (_) => null), several).name('it'),
      );
      final given = <String, String>{};
      for (final name in names) {
        if (optional && name == names.last && random.nextBool()) {
          break;
        }
        given[name] = [
          'x',
          for (var i = random.nextInt(6); i > 0; i--)
            letters[random.nextInt(letters.length)],
          if (random.nextBool()) 'y',
        ].join();
      }
      final reason = '$path $several $given';
      final String url;
      try {
        url = router.url('it', params: given);
      } on ArgumentError {
        fail(reason);
      }
      expect(params(router, url), given, reason: '$reason: $url');
      slashes += '/'.allMatches(url).length > names.length + 2 ? 1 : 0;
    }
    expect(slashes, greaterThan(50)); // Not all of them escaped.
  });

  test('the first of several such parameters takes the segments, as the '
      'expression of Laravel does', () {
    final router = routes(
      (r) => r
        ..get(
          '/compare/{base}/{head}',
          (_) => null,
        ).where('base', '.+').where('head', '.+'),
    );
    expect(params(router, '/compare/x/y'), {'base': 'x', 'head': 'y'});
    expect(params(router, '/compare/x/y/z'), {'base': 'x/y', 'head': 'z'});
    expect(params(router, '/compare/x//y/z'), {'base': 'x//y', 'head': 'z'});

    // The judge is one expression for the whole path, which is what Laravel
    // makes of a route. It may divide a path in ways a segment tree does not
    // look for, with slashes in more than one of the parameters.
    final random = Random(1350);
    const constraints = ['.+', '.*', '[a-z/]+', '[0-9/]+', '[^/]+', '[a-z]+'];
    var compared = 0;
    for (var round = 0; round < 4000; round++) {
      final names = ['a', 'b', 'c'].sublist(0, 2 + random.nextInt(2));
      final wheres = {
        for (final name in names)
          name: constraints[random.nextInt(constraints.length)],
      };
      final one = routes(
        (r) => constrain(
          r.get([for (final name in names) '/{$name}'].join(), (_) => null),
          wheres,
        ),
      );
      final path = [
        for (var i = names.length + random.nextInt(4); i > 0; i--)
          '/${['x', 'yz', '7', '10'][random.nextInt(4)]}',
      ].join();
      final whole = RegExp(
        '^${[for (final name in names) '/(?<$name>${wheres[name]})'].join()}\$',
      ).firstMatch(path);
      final expected = whole == null
          ? null
          : {for (final name in names) name: whole.namedGroup(name)!};
      final divided = expected?.values.where((v) => v.contains('/')).length;
      if (divided != null && divided > 1) {
        continue;
      }
      expect(params(one, path), expected, reason: '$wheres $path');
      compared++;
    }
    expect(compared, greaterThan(2000));
  });

  test('a path that another route answers stays with that route', () {
    final router = routes(
      (r) => r
        ..get('/{any}', (_) => null).where('any', '.*').name('any')
        ..get('/docs/{page}', (_) => null).where('page', '.*').name('docs')
        ..get('/docs/api/{rest*}', (_) => null).name('api')
        ..get(
          '/{path*}',
          (_) => null,
        ).where('path', r'(?!blog/).*[a-z]').name('rest')
        ..get('/blog/{post}', (_) => null).where('post', '.*').name('blog'),
    );
    String? name(String path) => router.lookup('GET', path)?.value.routeName;
    expect(name('/a'), 'any');
    expect(name('/a/b'), 'rest');
    expect(router.lookup('GET', '/a/b')!.params, {'path': 'a/b'});
    expect(name('/docs/a'), 'docs');
    // Also one nearer to the root than the parameter.
    expect(name('/docs/a/b'), 'rest');
    expect(name('/docs/api/b/c'), 'api');
    // What no route has goes to the most specific path.
    expect(name('/blog/a/b'), 'blog');
    expect(name('/docs/a/1'), 'docs');
    expect(name('/a/1'), 'any');
    expect(name('/'), 'any');
  });

  test('it answers what the constraint of {path*} refuses', () {
    final router = routes(
      (r) => r
        ..get('/{any}', (_) => null).where('any', '.*').name('any')
        ..get('/{path*}', (_) => null).where('path', '[a-z/]+').name('rest'),
    );
    expect(router.lookup('GET', '/a/b')!.value.routeName, 'rest');
    final other = router.lookup('GET', '/a/1')!;
    expect(other.value.routeName, 'any');
    expect(other.params, {'any': 'a/1'});
  });

  test('it has the empty segments of the path, as in Laravel', () {
    // A link that Laravel wrote: `route('leave', ['token' => 'ab//cd=='])`.
    final router = routes(
      (r) => r
        ..get('/x/{p}', (_) => null).where('p', '.*')
        ..get('/f/{path}/edit', (_) => null).where('path', '.*')
        ..get(
          '/g/{path}/{a}/{b}',
          (_) => null,
        ).where('path', '.*').where('a', r'\w+').where('b', r'\w+')
        ..get('/w/{path*}', (_) => null)
        ..get('/h/{path}/{last}', (_) => null).where('path', '.*!')
        ..get('/h/{path}', (_) => null).where('path', '.*'),
    );
    expect(params(router, '/x/ab//cd=='), {'p': 'ab//cd=='});
    expect(params(router, '/x//9j/4AAQ=='), {'p': '/9j/4AAQ=='});
    expect(params(router, '/x/https://example.com/x'), {
      'p': 'https://example.com/x',
    });
    expect(params(router, '/x/a%20b//%C3%A9'), {'p': 'a b//é'});
    expect(params(router, '/x//a'), {'p': '/a'});
    expect(params(router, '/f//edit'), isNull);
    // Slashes at the end of a path make no difference.
    expect(params(router, '/x/a//b//'), {'p': 'a//b'});
    expect(params(router, '/f/a//b/edit'), {'path': 'a//b'});
    expect(params(router, '/f/a/b//edit'), {'path': 'a/b/'});
    expect(params(router, '/g/a//b/1/2'), {'path': 'a//b', 'a': '1', 'b': '2'});
    expect(params(router, '/g/a//b/1//2'), isNull);
    expect(params(router, '/w/a//b'), {'path': 'a/b'});
    expect(params(router, '/h/a//b!/c'), {'path': 'a//b!', 'last': 'c'});
    expect(params(router, '/h/a//b/c'), {'path': 'a//b/c'});
    expect(params(router, 'x/a//b'), {'p': 'a//b'});
  });

  test('each place gets the text of the path from there on', () {
    final router = routes(
      (r) => r
        ..get('/x/{p}', (_) => null).where('p', '[0-9/]+')
        ..get('/{any}', (_) => null).where('any', '.*'),
    );
    expect(params(router, '/x/1//2'), {'p': '1//2'});
    expect(params(router, '/x/a//b'), {'any': 'x/a//b'});
    expect(params(router, 'x/a//b'), {'any': 'x/a//b'});
  });

  test('a run of slashes in the path costs what its length does', () {
    final router = routes((r) => r.get('/x/{p}', (_) => null).where('p', '.*'));
    return expectLinear(256 * 1024, (size) {
      final value = 'a${'/' * size}b';
      return () => expect(params(router, '/x/$value'), {'p': value});
    });
  });

  test('a wildcard that is passed over leaves the parameters alone', () {
    final router = routes(
      (r) => r
        ..post('/{path}/{path*}', (_) => null)
        ..get('/{path}/{rest}', (_) => null).where('rest', '.*')
        ..get('/{path}/{path*}', (_) => null).where('path', '[a-z/]+'),
    );
    expect(params(router, '/x1/a/2'), {'path': 'x1', 'rest': 'a/2'});
    final below = routes(
      (r) => r
        ..get('/{path}/x/{path*}', (_) => null).where('path', '[a-z/]+')
        ..get('/{path}/{rest*}', (_) => null),
    );
    expect(params(below, '/7/x/9'), {'path': '7', 'rest': 'x/9'});
  });

  test('the text before what follows is joined once, not for each route', () {
    // No text begins as the constraint asks, so little but the joining is
    // left; the time of one route stands for the path itself.
    final path = '/a' * 4000;
    void Function() find(int count) {
      final router = routes((r) {
        for (var i = 0; i < count; i++) {
          r.get('/{any}/{last}', (_) => null).where('any', '[0-9/]+');
        }
      });
      return () => params(router, path);
    }

    int best(void Function() work) {
      var least = 1 << 40;
      for (var i = 0; i < 9; i++) {
        final watch = Stopwatch()..start();
        work();
        least = min(least, watch.elapsedMicroseconds);
      }
      return least;
    }

    expect(best(find(1000)), lessThan(best(find(1)) * 100 + 1000));
  });
}
