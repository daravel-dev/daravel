import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A path without parameters is found by its text, without the search
/// through the tree: the answer is the one the search gives.
void main() {
  test('the text finds what the search finds, whatever was inserted', () {
    const seed = 133;
    final random = Random(seed);
    const parts = ['a', 'b', 'A', 'a%20b', 'é', '{x}', '{y}', '{x?}', '{r*}'];
    const asked = ['a', 'b', 'A', 'a%20b', 'a b', 'é', '%61', '{x}', '', 'c'];
    var literal = 0, onlySearched = 0;
    for (var round = 0; round < 3000; round++) {
      final tree = RadixTree<int>();
      final paths = <String>[];
      for (var i = 0; i < 1 + random.nextInt(6); i++) {
        final path =
            '/${[for (var n = random.nextInt(4); n > 0; n--) parts[random.nextInt(parts.length)]].join('/')}';
        try {
          tree.insert(path, i);
          paths.add(path);
        } on ArgumentError {
          // A wildcard that is not last, or two names for one.
        }
      }
      // Some routes refuse, as one for another domain does.
      final refusing = {
        for (var i = 0; i < 6; i++)
          if (random.nextInt(4) == 0) i,
      };
      bool accept(int value, Map<String, String> _) =>
          !refusing.contains(value);
      for (var i = 0; i < 20; i++) {
        final path = switch (random.nextInt(8)) {
          0 => '',
          1 => '//',
          2 when paths.isNotEmpty => '${paths[random.nextInt(paths.length)]}/',
          3 || 4 when paths.isNotEmpty => paths[random.nextInt(paths.length)],
          _ =>
            '/${[for (var n = random.nextInt(4); n > 0; n--) asked[random.nextInt(asked.length)]].join('/')}',
        };
        final found = tree.lookupLiteral(path, accept);
        final searched = tree.lookupTrusted(path, accept: accept);
        if (found == null) {
          if (searched != null) onlySearched++;
          continue;
        }
        literal++;
        final reason = 'seed $seed, round $round: $path in $paths';
        expect(found.value, searched?.value, reason: reason);
        expect(found.params, searched?.params, reason: reason);
      }
    }
    // Neither side of the comparison stood empty.
    expect(literal, greaterThan(1000));
    expect(onlySearched, greaterThan(1000));
  });

  test('a lookup never adds to what is kept', () {
    final tree = RadixTree<int>()
      ..insert('/a', 1)
      ..insert('/{x}', 2);
    bool all(int value, Map<String, String> params) => true;
    for (final path in ['/a/', '/a//', '/b', 'a', '/%61']) {
      expect(tree.lookupTrusted(path, accept: all), isNotNull);
      expect(tree.lookupLiteral(path, all), isNull, reason: path);
    }
    expect(tree.lookupLiteral('/a', all)!.value, 1);
  });

  group('the router', () {
    Router routes(void Function(Router router) add) {
      final router = Router();
      add(router);
      return router..compile(MiddlewareRegistry());
    }

    String? name(Router r, String method, String path, {String? host}) =>
        r.lookup(method, path, host: host)?.value.routeName;

    test('a static path goes before a parameter that was registered first, '
        'and the first of two alike wins', () {
      final r = routes((router) {
        router
          ..get('/users/{id}', (_) => null).name('parameter')
          ..get('/users/me', (_) => null).name('static')
          ..get('/users/me', (_) => null).name('again');
      });
      expect(name(r, 'GET', '/users/me'), 'static');
      expect(name(r, 'GET', '/users/you'), 'parameter');
      expect(r.lookup('GET', '/users/me')!.params, isEmpty);
    });

    test('a request finds the route that its method, path and host find', () {
      void plain(Router router) => router
        ..get('/a', (_) => null).name('a')
        ..get('/{x}', (_) => null).where('x', '[0-9]+').name('number')
        ..post('/a', (_) => null).name('post');
      void domains(Router router) {
        plain(router);
        router.group((router) {
          router
            ..get('/a', (_) => null).name('admin')
            ..fallback((_) => null).name('fallback');
        }, domain: 'admin.test');
      }

      final found = <String?>{};
      for (final add in [plain, domains]) {
        final r = routes(add);
        for (final method in ['GET', 'HEAD', 'POST', 'PUT']) {
          for (final path in ['/a', '/7', '/b', '/']) {
            for (final host in ['admin.test', 'ADMIN.test:80', 'other.test']) {
              final request = Request.fake(
                method: method,
                path: path,
                headers: {'host': host},
              );
              final match = r.lookupFor(request);
              final expected = r.lookup(method, path, host: request.host);
              final reason = '$method $host$path';
              expect(match?.value, same(expected?.value), reason: reason);
              expect(match?.params, expected?.params, reason: reason);
              found.add(match?.value.routeName);
            }
          }
        }
      }
      expect(found, {null, 'a', 'number', 'post', 'admin', 'fallback'});
    });

    test('a static path that does not answer the method leaves it to the '
        'parameter, and 405 lists both', () {
      final r = routes((router) {
        router
          ..post('/users/{id}', (_) => null).name('post')
          ..get('/users/me', (_) => null).name('get');
      });
      expect(name(r, 'POST', '/users/me'), 'post');
      expect(name(r, 'HEAD', '/users/me'), 'get');
      expect(name(r, 'get', '/users/me'), 'get');
      expect(name(r, 'DELETE', '/users/me'), isNull);
      expect(r.allowedMethods('/users/me'), ['GET', 'HEAD', 'POST']);
      expect(r.allowedMethods('/users/me/'), ['GET', 'HEAD', 'POST']);
    });

    test('slashes, escapes and case are read as before', () {
      final r = routes((router) {
        router
          ..get('/', (_) => null).name('root')
          ..get('/a/b/', (_) => null).name('ab')
          ..get('/a%20b', (_) => null).name('escaped')
          ..get('/posts/{id?}', (_) => null).name('optional');
      });
      for (final (path, expected) in [
        ('/', 'root'),
        ('', 'root'),
        ('//', 'root'),
        ('/a/b', 'ab'),
        ('/a/b/', 'ab'),
        ('/a/b//', 'ab'),
        ('a/b', 'ab'),
        ('/A/b', null),
        ('/%61/b', null),
        ('/a%20b', 'escaped'),
        ('/a b', null),
        ('/posts', 'optional'),
        ('/posts/', 'optional'),
        ('/posts/1', 'optional'),
      ]) {
        expect(name(r, 'GET', path), expected, reason: '"$path"');
      }
    });

    test('an empty segment is none that a route has, but at the end, as in '
        'Laravel', () {
      final r = routes((router) {
        router
          ..get('/', (_) => null).name('root')
          ..get('/a/b', (_) => null).name('ab')
          ..get('/a/{id}/c', (_) => null).name('parameter')
          ..get('/files/{path*}', (_) => null).name('files')
          ..get(
            '/docs/{page}/edit',
            (_) => null,
          ).where('page', '.*').name('page');
      });
      for (final (path, expected) in [
        ('/a/b', 'ab'),
        ('/a/b///', 'ab'),
        ('///', 'root'),
        ('//a/b', null),
        ('/a//b', null),
        ('///a///b///', null),
        ('/a/1//c', null),
        ('/a//1/c', null),
        ('//files/x', null),
        // What takes the rest of a path takes it as it did.
        ('/files//x', 'files'),
        ('/files/x//y/', 'files'),
        ('/docs/x//y/edit', 'page'),
        ('//docs/x/y/edit', null),
        ('/docs/x/y//edit', 'page'),
        ('/docs//edit', null),
      ]) {
        expect(name(r, 'GET', path), expected, reason: path);
        expect(
          r.allowedMethods(path),
          expected == null ? isEmpty : ['GET', 'HEAD'],
          reason: path,
        );
      }
      expect(r.lookup('GET', '/files/x//y/')!.params, {'path': 'x/y'});
    });

    test('a static path a client has to escape is found and spelled so', () {
      final r = routes((router) {
        router
          ..get('/{page}', (_) => null).name('page')
          ..get('/über uns', (_) => null).name('about')
          ..get('/a%20b', (_) => null).name('escaped')
          ..get('/a b', (_) => null).name('again')
          ..post('/é/{id}/x|y', (_) => null).name('nested');
      });
      expect(name(r, 'GET', Uri.parse('/über uns').path), 'about');
      expect(name(r, 'GET', '/%C3%BCber%20uns/'), 'about');
      expect(name(r, 'GET', '/a%20b'), 'escaped');
      expect(name(r, 'GET', '/%C3%BCber'), 'page');
      final nested = r.lookup('POST', '/%C3%A9/7/x%7Cy');
      expect(nested?.value.routeName, 'nested');
      expect(nested?.params, {'id': '7'});
      expect(r.allowedMethods('/%C3%A9/7/x%7Cy'), ['POST']);
      // Laravel's URL of each, which can stand in a `Location` as it is.
      expect(r.url('about'), '/%C3%BCber%20uns');
      expect(r.url('escaped'), '/a%20b');
      expect(r.url('nested', params: {'id': 7}), '/%C3%A9/7/x%7Cy');
    });

    test('a domain decides between routes of one path', () {
      final r = routes((router) {
        router
          ..get('/', (_) => null).name('any')
          ..get('/', (_) => null).domain('{t}.example.test').name('tenant')
          ..get('/', (_) => null).domain('admin.example.test').name('admin')
          ..get('/only', (_) => null).domain('admin.example.test').name('only')
          ..get('/{page}', (_) => null).name('page');
      });
      expect(name(r, 'GET', '/', host: 'admin.example.test'), 'admin');
      expect(name(r, 'GET', '/', host: 'ADMIN.example.test:80'), 'admin');
      expect(name(r, 'GET', '/', host: 'x.example.test'), 'tenant');
      expect(r.lookup('GET', '/', host: 'x.example.test')!.params, {'t': 'x'});
      expect(name(r, 'GET', '/', host: 'other.test'), 'any');
      expect(name(r, 'GET', '/'), 'any');
      // The static route is another host's: the parameter takes it.
      expect(name(r, 'GET', '/only', host: 'other.test'), 'page');
      expect(name(r, 'GET', '/only', host: 'admin.example.test'), 'only');
    });

    test('compiled twice it finds the same', () {
      final router = Router()
        ..get('/a', (_) => null).name('a')
        ..get('/{x}', (_) => null).name('x');
      for (var i = 0; i < 2; i++) {
        router.compile(MiddlewareRegistry());
        expect(name(router, 'GET', '/a'), 'a');
        expect(name(router, 'GET', '/b'), 'x');
      }
    });
  });
}
