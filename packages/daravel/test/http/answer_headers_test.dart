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

  group('compression', () {
    const accepting = {'accept-encoding': 'gzip'};
    final slice = List<int>.filled(2048, 97);

    test('leaves a part of a file as it is: its range counts the bytes of the '
        'file', () async {
      final response = await through(
        const CompressResponseMiddleware(),
        Response(
          status: 206,
          headers: Headers({
            'content-type': 'text/plain',
            'content-range': 'bytes 0-2047/4096',
          }),
          body: BytesBody(slice),
        ),
        headers: accepting,
      );

      expect(response.status, 206);
      expect(response.headers.has('content-encoding'), isFalse);
      expect((response.body as BytesBody).bytes, slice);
    });
  });
}
