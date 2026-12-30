import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Of two routes whose paths differ only in the names of their parameters
/// the first that was registered answers, whatever else is registered.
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
