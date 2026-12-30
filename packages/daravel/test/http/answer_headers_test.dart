import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  Future<Response> through(
    Middleware layer,
    Response answer, {
    Map<String, String> headers = const {},
  }) => layer.handle(
    Request.fake(path: '/report', headers: headers),
    (_) async => answer,
  );

  group('cache.headers', () {
    Response lines(List<String> values) {
      final response = Response(body: BytesBody('customer report'.codeUnits));
      for (final value in values) {
        response.headers.add('cache-control', value);
      }
      return response;
    }

    test('keeps the directives of every Cache-Control line', () async {
      final response = await through(
        CacheHeadersMiddleware.fromParams(['etag']),
        lines(['max-age=60', 'no-store']),
      );

      expect(response.headers.all('cache-control'), [
        'max-age=60, no-store, private',
      ]);
    });
  });
}
