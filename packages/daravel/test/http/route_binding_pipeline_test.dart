import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _SupplyParameter implements RunsBeforeBindings {
  @override
  Future<Response> handle(Request request, Next next) {
    request.bindRoute(request.route!, {'item': 'provided'});
    return next(request);
  }
}

void main() {
  late Router router;
  late HttpKernel kernel;
  late List<String> resolved;

  setUp(() {
    resolved = [];
    router = Router()
      ..bind('item', (value, request) {
        resolved.add(value);
        return 'bound-$value';
      });
    kernel = HttpKernel(
      router: router,
      middleware: MiddlewareRegistry(),
      exceptions: ExceptionHandler(),
    );
  });

  Future<String> get(String path) async {
    final response = await kernel.handle(Request.fake(path: path));
    expect(response.status, 200);
    return response.bodyText();
  }

  test('one optional route can alternate between empty and bound', () async {
    router.get(
      '/items/{item?}',
      (request) => request.routeParams.isEmpty
          ? 'empty'
          : request.binding<String>('item'),
    );
    router.compile(kernel.middleware);

    expect(await get('/items'), 'empty');
    expect(await get('/items/7'), 'bound-7');
    expect(await get('/items'), 'empty');
    expect(resolved, ['7']);
  });

  test('non-null defaults bind and captured values take precedence', () async {
    final route = router.get(
      '/items/{item?}',
      (request) => request.binding<String>('item'),
    );
    final before = route.defaultValues;
    route.defaults({'item': 42, 'other': null});
    router.compile(kernel.middleware);

    expect(before, isEmpty);
    expect(() => before['item'] = 'changed', throwsUnsupportedError);
    expect(await get('/items'), 'bound-42');
    expect(await get('/items/9'), 'bound-9');
    expect(resolved, ['42', '9']);
  });

  test('middleware before bindings can supply a missing parameter', () async {
    router
        .get('/items', (request) => request.binding<String>('item'))
        .middleware([_SupplyParameter()]);
    router.compile(kernel.middleware);

    expect(await get('/items'), 'bound-provided');
    expect(resolved, ['provided']);
  });

  test('empty and populated parameters are immutable snapshots', () {
    final route = router.get('/', (_) => null);
    final request = Request.fake();
    final params = <String, String>{};
    request.bindRoute(route, params);
    params['item'] = 'before';
    expect(request.routeParams, isEmpty);
    expect(
      () => request.routeParams['item'] = 'changed',
      throwsUnsupportedError,
    );
    request.bindRoute(route, params);
    params['item'] = 'after';
    expect(request.routeParams, {'item': 'before'});
    expect(() => request.routeParams.clear(), throwsUnsupportedError);
  });
}
