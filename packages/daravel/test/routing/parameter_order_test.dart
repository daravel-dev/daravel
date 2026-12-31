import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The names of the parameters have no part in which route answers: of two
/// routes whose paths differ only in them the first that was registered does,
/// whatever else is registered.
void main() {
  String? answering(void Function(Router r) routes, String path) {
    final router = Router();
    routes(router);
    router.compile(MiddlewareRegistry());
    return router.lookup('GET', path)?.value.routeName;
  }

  void get(Router r, String path, String name, {String? number}) {
    final route = r.get(path, (_) => null).name(name);
    if (number != null) {
      route.whereNumber(number);
    }
  }

  void items(Router r) {
    get(r, '/items/{slug}', 'slug');
    get(r, '/items/{id}', 'id', number: 'id');
  }

  test('without another route', () {
    expect(answering(items, '/items/42'), 'slug');
  });

  test('with an earlier route that has the name of the second', () {
    void routes(Router r) {
      get(r, '/items/{id}/edit', 'edit');
      items(r);
    }

    expect(answering(routes, '/items/42'), 'slug');
    expect(answering(routes, '/items/42/edit'), 'edit');
  });

  test('deeper in the path', () {
    void routes(Router r) {
      get(r, '/shops/{shop}/items', 'items');
      get(r, '/shops/{slug}/{page}', 'page');
      get(r, '/shops/{shop}/{item}', 'item', number: 'item');
      get(r, '/shops/{shop}/items/{item}', 'one');
    }

    expect(answering(routes, '/shops/a/7'), 'page');
    expect(answering(routes, '/shops/a/items'), 'items');
    expect(answering(routes, '/shops/a/items/7'), 'one');
  });

  group('fixed text goes before a parameter', () {
    void routes(Router r) {
      get(r, '/items/{id}/{action}', 'action');
      get(r, '/items/{slug}/history', 'history');
      get(r, '/items/{id}/edit', 'edit');
    }

    test('of a route whose parameter has the same name', () {
      expect(answering(routes, '/items/42/edit'), 'edit');
    });

    test('of a route whose parameter has another name', () {
      expect(answering(routes, '/items/42/history'), 'history');
      expect(answering(routes, '/items/42/other'), 'action');
    });

    test('behind one that takes several segments', () {
      void routes(Router r) {
        r.get('/{any}', (_) => null)
          ..name('any')
          ..where('any', '.*');
        r.get('/{page}/{action}', (_) => null)
          ..name('action')
          ..where('page', '.+');
        r.get('/{place}/edit', (_) => null)
          ..name('edit')
          ..where('place', '.+');
      }

      expect(answering(routes, '/docs/edit'), 'edit');
      expect(answering(routes, '/docs/start/edit'), 'edit');
      expect(answering(routes, '/docs/start/show'), 'action');
      expect(answering(routes, '/docs'), 'any');
    });
  });

  test('of two that take the rest of the path, whatever they are called', () {
    void routes(Router r) {
      r.get('/files/{number*}', (_) => null)
        ..name('number')
        ..where('number', '[0-9/]+');
      get(r, '/files/{path*}', 'path');
    }

    expect(answering(routes, '/files/1/2'), 'number');
    expect(answering(routes, '/files/a/b'), 'path');
  });

  // It took 10,000 branches, one per change of the name, and seconds here.
  test('many routes with names in turn are found as fast as with one', () {
    Duration misses(List<String> names) {
      final tree = RadixTree<int>();
      for (var i = 0; i < 10000; i++) {
        tree.insert('/items/{${names[i % names.length]}}/p$i', i);
      }
      expect(tree.lookup('/items/42/p9999')!.params, {names.last: '42'});
      final watch = Stopwatch()..start();
      for (var i = 0; i < 500; i++) {
        if (tree.lookup('/items/42/missing') != null) {
          fail('no route has it');
        }
      }
      return watch.elapsed;
    }

    final one = misses(['id']);
    expect(misses(['id', 'slug']), lessThan(one * 10 + _room));
  });

  test('with a parameter that takes several segments', () {
    void routes(Router r) {
      get(r, '/files/{id}/edit', 'edit');
      get(r, '/files/{name}', 'name');
      r.get('/files/{id}/{rest}', (_) => null)
        ..name('rest')
        ..where('rest', '.+');
    }

    expect(answering(routes, '/files/a/b/c'), 'rest');
    expect(answering(routes, '/files/a/b'), 'rest');
    expect(answering(routes, '/files/a'), 'name');
  });
}

/// For a machine that stands still meanwhile.
const Duration _room = Duration(milliseconds: 500);
