import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('public predicates cannot change another candidate or the match', () {
    final tree = RadixTree<String>()
      ..insert('/a/{x}', 'first')
      ..insert('/a/{y}', 'second');
    final seen = <Map<String, String>>[];
    final match = tree.lookup(
      '/a/1',
      accept: (value, params) {
        seen.add(params);
        params['extra'] = value;
        return value == 'second';
      },
    )!;
    expect(match.params, {'y': '1'});
    expect(seen.first, {'x': '1', 'extra': 'first'});
    expect(seen.last, {'y': '1', 'extra': 'second'});
  });

  test('static beats param beats wildcard', () {
    final tree = RadixTree<String>()
      ..insert('/users/new', 'static')
      ..insert('/users/{id}', 'param')
      ..insert('/users/{path*}', 'wild');

    expect(tree.lookup('/users/new')!.value, 'static');

    final param = tree.lookup('/users/42')!;
    expect(param.value, 'param');
    expect(param.params, <String, String>{'id': '42'});

    final wild = tree.lookup('/users/42/posts/7')!;
    expect(wild.value, 'wild');
    expect(wild.params, <String, String>{'path': '42/posts/7'});
  });

  test('backtracks from a static dead end to a parameter branch', () {
    final tree = RadixTree<String>()
      ..insert('/users/new/edit', 'static')
      ..insert('/users/{id}/posts', 'param');

    final match = tree.lookup('/users/new/posts')!;
    expect(match.value, 'param');
    expect(match.params['id'], 'new');
    expect(tree.lookup('/users/new'), isNull);
  });

  test('supports colon syntax and slashes at the end', () {
    final tree = RadixTree<String>()..insert('posts/:slug/', 'post');
    expect(tree.lookup('/posts/hello-world/')!.params['slug'], 'hello-world');
    expect(tree.lookup('/posts/hello//')!.params['slug'], 'hello');
    expect(tree.lookup('//posts/hello'), isNull);
    expect(tree.lookup('/posts//hello'), isNull);
    expect(tree.lookup('/posts'), isNull);
    expect(tree.lookup('/posts/a/b'), isNull);
  });

  test('matches the root path', () {
    final tree = RadixTree<String>()..insert('/', 'root');
    expect(tree.lookup('/')!.value, 'root');
    expect(tree.lookup('')!.value, 'root');
    expect(tree.lookup('/x'), isNull);
  });

  test('decodes percent-encoded parameters', () {
    final tree = RadixTree<String>()..insert('/files/{name}', 'file');
    expect(tree.lookup('/files/a%20b')!.params['name'], 'a b');
  });

  test('wildcard needs at least one segment and takes the rest', () {
    final tree = RadixTree<String>()..insert('/assets/*path', 'assets');
    expect(tree.lookup('/assets'), isNull);
    expect(tree.lookup('/assets/css/app.css')!.params['path'], 'css/app.css');
  });

  test('allows different parameter names at one position and rejects misplaced wildcards', () {
    final tree = RadixTree<int>()..insert('/a/{x}', 1);
    tree.insert('/a/{y}', 2);
    expect(tree.lookup('/a/1', accept: (v, _) => v == 2)!.params, {'y': '1'});
    expect(() => tree.insert('/a/{rest*}/b', 3), throwsArgumentError);
  });

  test('a wildcard that has nothing for a path answers it last', () {
    final tree = RadixTree<String>()
      ..yields = (value, params) => value == 'files' && params['path'] != 'a/b';
    tree
      ..insert('/{path*}', 'files')
      ..insert('/x/{path*}', 'files')
      ..insert('/{any}', 'page')
      ..insertSpanning('/{any}', 'page', {'any': RegExp(r'^[a-z/]+$')})
      ..insert('/a/{one}', 'one')
      ..insertSpanning('/a/{one}', 'one', {'one': RegExp(r'^[a-e/]+$')});
    for (final (path, value, params) in [
      ('/a/b', 'one', {'one': 'b'}),
      ('/b/c', 'page', {'any': 'b/c'}),
      ('/b/1', 'files', {'path': 'b/1'}),
      // Below the wildcard's place, the most specific path first.
      ('/a/b/c', 'one', {'one': 'b/c'}),
      ('/a/b/z', 'page', {'any': 'a/b/z'}),
      ('/a/b/1', 'files', {'path': 'a/b/1'}),
      // Not above it: a file that is missing is missing.
      ('/x/1/2', 'files', {'path': '1/2'}),
      ('/x/a/b', 'files', {'path': 'a/b'}),
      ('/x/a', 'files', {'path': 'a'}),
    ]) {
      final match = tree.lookup(path)!;
      expect(match.value, value, reason: path);
      expect(match.params, params, reason: path);
    }
  });

  test('first accepted registration wins for the same path', () {
    final tree = RadixTree<int>()
      ..insert('/a', 1)
      ..insert('/a', 2);
    expect(tree.lookup('/a')!.value, 1);
    expect(tree.lookup('/a', accept: (v, _) => v == 2)!.value, 2);
  });

  // Joined once per route that asks, a path of 60,000 characters held the
  // isolate for seconds with 1,000 such routes. The same string, not an
  // equal one, shows it without a clock.
  test('the rest of a path is built once for all the routes that ask', () {
    final tree = RadixTree<int>()
      ..insert('/tree/{a}/{rest*}', 1)
      ..insert('/tree/{b}/{rest*}', 2)
      ..insert('/tree/{c}/{d}/{other*}', 3)
      ..insert('/tree/{e}/{f}/{other*}', 4);
    for (final (path, rest, other) in [
      ('/tree/x/one/two/three', 'one/two/three', 'two/three'),
      ('/tree/x/a%20b//%2F/c%', 'a b///c%', '//c%'),
      ('/tree/%78/one/%C3%A9', 'one/\u00e9', '\u00e9'),
    ]) {
      final seen = <int, Map<String, String>>{};
      expect(
        tree.lookup(
          path,
          accept: (value, params) {
            seen[value] = params;
            return false;
          },
        ),
        isNull,
      );
      expect(seen.keys, unorderedEquals([1, 2, 3, 4]), reason: path);
      expect(seen[1], {'a': 'x', 'rest': rest});
      expect(seen[3], {
        'c': 'x',
        'd': rest.substring(0, rest.indexOf('/')),
        'other': other,
      });
      expect(identical(seen[1]!['rest'], seen[2]!['rest']), isTrue);
      expect(identical(seen[3]!['other'], seen[4]!['other']), isTrue);
      expect(identical(seen[1]!['a'], seen[2]!['b']), isTrue);
    }
  });
}
