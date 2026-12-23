import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the method override makes a `POST` wait for.
void main() {
  final routes = Router()
    ..post('/both', (_) => null)
    ..put('/both', (_) => null)
    ..post('/only', (_) => null)
    ..compile(MiddlewareRegistry());
  const alone = MethodOverrideMiddleware();
  final routed = MethodOverrideMiddleware(router: () => routes);

  Request post(
    String path, {
    Map<String, String>? form,
    Map<String, String>? headers,
  }) => Request.fake(
    method: 'POST',
    path: path,
    form: form,
    json: form == null ? {'_method': 'DELETE'} : null,
    headers: headers,
  );

  test('nothing, without a form to read', () {
    for (final (request, method) in [
      (post('/both'), 'POST'),
      (post('/both?_method=put'), 'PUT'),
      (post('/both?_method=GET'), 'POST'),
      (post('/both', headers: {'x-http-method-override': 'patch'}), 'PATCH'),
      // The header first, then the query.
      (
        post('/both?_method=PUT', headers: {'x-http-method-override': 'GET'}),
        'POST',
      ),
      // No route that the form could reach.
      (post('/only', form: {'_method': 'PUT'}), 'POST'),
    ]) {
      expect(routed.before(request), isNull);
      expect(request.method, method, reason: '${request.uri}');
      expect(request.originalMethod, 'POST');
    }
  });

  test('the body of a form that can reach a route', () async {
    for (final step in [alone, routed]) {
      final request = post('/both', form: {'_method': 'PUT'});
      final waiting = step.before(request);
      expect(waiting, isA<Future<Response?>>());
      expect(await waiting, isNull);
      expect(request.method, 'PUT');
    }
  });

  test('a query over its limit is refused at once', () {
    final request = post('/both?a=1&b=2&c=3')..maxInputVars = 2;
    expect(
      () => routed.before(request),
      throwsA(isA<BadRequestHttpException>()),
    );
  });
}
