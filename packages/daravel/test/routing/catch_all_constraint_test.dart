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

  test('{path*} at the same place goes before it', () {
    final router = routes(
      (r) => r
        ..get('/{any}', (_) => null).where('any', '.*').name('any')
        ..get('/docs/{page}', (_) => null).where('page', '.*').name('docs')
        ..get('/{path*}', (_) => null).name('rest'),
    );
    String? name(String path) => router.lookup('GET', path)?.value.routeName;
    expect(name('/a'), 'any');
    expect(name('/a/b'), 'rest');
    expect(router.lookup('GET', '/a/b')!.params, {'path': 'a/b'});
    expect(name('/docs/a/b'), 'docs');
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
