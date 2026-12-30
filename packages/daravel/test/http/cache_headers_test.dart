import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A middleware between the two that copies the response, as CORS does.
final class _Stamp implements Middleware {
  const _Stamp();

  @override
  Future<Response> handle(Request request, Next next) async =>
      (await next(request)).withHeader('x-stamp', '1');
}

/// Cache-Control values are Laravel 12's (`SetCacheHeaders`),
/// captured by running the middleware; ETag values differ on purpose
/// (Laravel hashes with xxh128, Daravel with MD5).
void main() {
  late Application app;
  late TestClient client;
  final big = {
    'items': List.generate(200, (i) => {'id': i, 'name': 'item $i'}),
  };

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (router) {
            for (final (path, options) in [
              ('/a', 'public;max_age=3600;etag'),
              ('/b', 'private;max_age=60'),
              ('/c', 'public;s_maxage=120;max_age=60;must_revalidate'),
              ('/d', 'no_cache;no_store'),
              ('/e', 'public;immutable;max_age=31536000'),
              ('/f', 'etag'),
            ]) {
              router.get(path, (_) => Response.json('hello world')).middleware([
                'cache.headers:$options',
              ]);
            }
            router.post('/a', (_) => Response.json('x')).middleware(const [
              'cache.headers:public;max_age=60;etag',
            ]);
            router
                .get('/missing', (_) => Response.json('nope', status: 404))
                .middleware(const ['cache.headers:public;max_age=60;etag']);
            router.get('/empty', (_) => Response.noContent()).middleware(const [
              'cache.headers:public;max_age=60;etag',
            ]);
            router
                .get(
                  '/localized',
                  (_) => Response.json(
                    'hello world',
                    headers: const {'content-language': 'en'},
                  ),
                )
                .middleware(const ['cache.headers:public;max_age=3600;etag']);
            router.get('/dated', (_) => Response.text('hello')).middleware(
              const ['cache.headers:public;last_modified=1792836000'],
            );
            for (final (has, gets) in [
              ('private', 'public'),
              ('public', 'private'),
            ]) {
              router
                  .get(
                    '/was-$has',
                    (_) => Response.text(
                      'hello',
                      headers: {'cache-control': '$has, max-age=5'},
                    ),
                  )
                  .middleware(['cache.headers:$gets;max_age=60']);
            }
            router.get('/big', (_) => big);
            router.get('/small', (_) => {'ok': true});
            router.get(
              '/png',
              (_) => Response.bytes(
                List.filled(4096, 1),
                contentType: 'image/png',
              ),
            );
            router.get('/big-etag', (_) => big).middleware(const [
              'cache.headers:public;max_age=60;etag',
            ]);
            const etag = ['cache.headers:public;max_age=60;etag'];
            router
                .get(
                  '/big-varied',
                  (_) =>
                      Response.json(big)
                          .withHeaderList('vary', const ['Origin', 'Cookie']),
                )
                .middleware(etag);
            router
                .get(
                  '/big-weak',
                  (_) => Response.json(big, headers: const {'etag': 'W/"v1"'}),
                )
                .middleware(etag);
            router
                .get(
                  '/big-encoded',
                  (_) => Response.json(
                    big,
                    headers: const {'content-encoding': 'br'},
                  ),
                )
                .middleware(etag);
            router
                .get(
                  '/big-png',
                  (_) => Response.bytes(
                    List.filled(4096, 1),
                    contentType: 'image/png',
                  ),
                )
                .middleware(etag);
            router
                .get(
                  '/big-stream',
                  (_) => Response(
                    headers: Headers({
                      'content-type': 'text/plain',
                      'etag': '"s"',
                    }),
                    body: StreamBody(Stream.value(List.filled(4096, 65))),
                  ),
                )
                .middleware(etag);
            router.get('/big-dated', (_) => big).middleware(const [
              'cache.headers:public;last_modified=1792836000',
            ]);
            // Compressed inside: the hash is of the bytes sent.
            router.get('/big-inside', (_) => big).middleware(const [
              'cache.headers:public;max_age=60;etag',
              CompressResponseMiddleware(),
            ]);
          },
        )
        .withMiddleware((middleware) {
          middleware.use(const [CompressResponseMiddleware(), _Stamp()]);
        })
        .create();
    await app.boot();
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  test('Cache-Control as Laravel writes it', () async {
    final expected = {
      '/api/a': 'max-age=3600, public',
      '/api/b': 'max-age=60, private',
      '/api/c': 'max-age=60, must-revalidate, public, s-maxage=120',
      '/api/d': 'no-cache, no-store, private',
      '/api/e': 'immutable, max-age=31536000, public',
      '/api/f': 'no-cache, private',
    };
    for (final MapEntry(key: path, value: cacheControl) in expected.entries) {
      final response = await client.get(path);
      response
        ..assertOk()
        ..assertHeader('cache-control', cacheControl);
    }
    (await client.get('/api/a')).assertHeader('etag');
    (await client.get('/api/b')).assertHeaderMissing('etag');
    expect(
      (await client.get('/api/f')).headers['etag'],
      matches(RegExp(r'^"[0-9a-f]{32}"$')),
    );
  });

  test(
    'public takes the place of private, and private that of public',
    () async {
      for (final (path, value) in const [
        ('/api/was-private', 'max-age=60, public'),
        ('/api/was-public', 'max-age=60, private'),
      ]) {
        (await client.get(path)).assertHeader('cache-control', value);
      }
    },
  );

  test('a comma inside a quoted text divides no directive', () async {
    for (final (lines, value) in const [
      (['private="X-A, Set-Cookie"'], 'private="X-A, Set-Cookie"'),
      (
        ['no-cache="Set-Cookie, X-A", max-age=60'],
        'max-age=60, no-cache="Set-Cookie, X-A", private',
      ),
      (
        ['example="a,no-store,b"', 'no-store'],
        'example="a,no-store,b", no-store, private',
      ),
      // An escaped quote does not end it.
      (
        [r'x="a\",no-store,b", max-age=1'],
        r'max-age=1, x="a\",no-store,b", private',
      ),
      // Of one that comes twice the stricter holds: without names it is of
      // the whole answer.
      (['private', 'private="X-User"'], 'private'),
      (['no-cache="X-A"', 'no-cache'], 'no-cache, private'),
      (['private="X-A"', 'private="X-B"'], 'private'),
      (['private="X-A"', 'private="X-A"'], 'private="X-A"'),
      // One that is not closed takes the rest of its line, and nothing of
      // the others, here or for who reads the answer.
      (['a="b, max-age=5', 'no-store'], 'a="b, max-age=5", no-store, private'),
      ([r'a="b\', 'no-store'], r'a="b\\", no-store, private'),
    ]) {
      final headers = Headers();
      for (final line in lines) {
        headers.add('cache-control', line);
      }
      final response = await const CacheHeadersMiddleware({}).handle(
        Request.fake(path: '/x'),
        (_) async =>
            Response(status: 200, headers: headers, body: BytesBody([1])),
      );
      expect(response.headers.all('cache-control'), [value], reason: '$lines');
    }
  });

  test('only successful GET responses with a body are touched', () async {
    (await client.post(
      '/api/a',
      json: const {},
    )).assertHeaderMissing('cache-control');
    (await client.get('/api/missing')).assertHeaderMissing('cache-control');
    (await client.get('/api/empty')).assertHeaderMissing('cache-control');
  });

  test('If-None-Match answers 304 (exact, weak, list, *)', () async {
    final first = await client.get('/api/localized');
    final etag = first.headers['etag']!;
    for (final ifNoneMatch in [etag, 'W/$etag', '"other", $etag', '*']) {
      final response = await client.get(
        '/api/localized',
        headers: {'if-none-match': ifNoneMatch},
      );
      response
        ..assertStatus(304)
        ..assertHeader('etag', etag)
        ..assertHeader('cache-control', 'max-age=3600, public')
        ..assertHeaderMissing('content-type')
        ..assertHeaderMissing('content-language');
      expect(response.body, isEmpty, reason: ifNoneMatch);
    }
    (await client.get('/api/localized', headers: {'if-none-match': '"other"'}))
      ..assertOk()
      ..assertHeader('content-language', 'en');
  });

  test('If-Modified-Since with last_modified answers 304', () async {
    final fresh = await client.get('/api/dated');
    fresh
      ..assertOk()
      ..assertHeader('cache-control', 'public')
      ..assertHeader(
        'last-modified',
        HttpDate.format(
          DateTime.fromMillisecondsSinceEpoch(1792836000000, isUtc: true),
        ),
      );
    (await client.get(
        '/api/dated',
        headers: {'if-modified-since': 'Sat, 24 Oct 2026 10:00:00 GMT'},
      ))
      ..assertStatus(304)
      ..assertHeader('cache-control', 'public')
      ..assertHeaderMissing('last-modified');
    (await client.get(
      '/api/dated',
      headers: {'if-modified-since': 'Thu, 01 Jan 2026 00:00:00 GMT'},
    )).assertOk();
  });

  group('gzip', () {
    test(
      'compresses large compressible bodies for clients that accept it',
      () async {
        final response = await client.get(
          '/api/big',
          headers: {'accept-encoding': 'br, gzip;q=0.8'},
        );
        response
          ..assertOk()
          ..assertHeader('content-encoding', 'gzip')
          ..assertHeader('vary', 'Accept-Encoding');
        final plain = utf8.encode(jsonEncode(big));
        expect(response.bodyBytes.length, lessThan(plain.length ~/ 4));
        expect(jsonDecode(utf8.decode(gzip.decode(response.bodyBytes))), big);
      },
    );

    test('leaves small, binary and unrequested bodies alone', () async {
      for (final (path, headers) in [
        ('/api/big', <String, String>{}),
        ('/api/big', {'accept-encoding': 'gzip;q=0'}),
        ('/api/small', {'accept-encoding': 'gzip'}),
        ('/api/png', {'accept-encoding': 'gzip'}),
      ]) {
        (await client.get(
          path,
          headers: headers,
        )).assertHeaderMissing('content-encoding');
      }
    });

    test('a strong ETag becomes weak, and still revalidates', () async {
      final gzipped = await client.get(
        '/api/big-etag',
        headers: {'accept-encoding': 'gzip'},
      );
      final etag = gzipped.headers['etag']!;
      expect(etag, startsWith('W/"'));
      (await client.get(
        '/api/big-etag',
        headers: {'accept-encoding': 'gzip', 'if-none-match': etag},
      )).assertStatus(304);
    });

    // RFC 9110 §15.4.5: the ETag, Vary and Cache-Control a 200 to the same
    // request would carry. With a strong tag in the 304 a cache must not
    // refresh the entry it holds under the weak one (RFC 9111 §4.3.4).
    test('a 304 has the ETag, Vary and Cache-Control of the 200', () async {
      Map<String, String?> validators(TestResponse response) => {
        for (final name in const ['etag', 'vary', 'cache-control', 'x-stamp'])
          name: response.headers[name],
      };
      for (final (path, varies) in const [
        ('/api/big-etag', 'Accept-Encoding'),
        ('/api/big-varied', 'Origin, Cookie, Accept-Encoding'),
        ('/api/big-weak', 'Accept-Encoding'),
        ('/api/big-inside', 'Accept-Encoding'),
        // Never compressed, so the 304 must not say so either.
        ('/api/a', null),
        ('/api/big-encoded', null),
        ('/api/big-png', null),
        ('/api/big-stream', null),
      ]) {
        for (final encoding in const ['gzip', 'gzip;q=0', null]) {
          final headers = {'accept-encoding': ?encoding};
          final full = await client.get(path, headers: headers);
          full.assertOk();
          if (encoding == 'gzip') {
            expect(full.headers['vary'], varies, reason: path);
          }
          final etag = full.headers['etag']!;
          final strong = etag.replaceFirst('W/', '');
          for (final ifNoneMatch in {etag, strong, 'W/$strong', '*'}) {
            final reason = '$path, $encoding, $ifNoneMatch';
            final conditional = await client.get(
              path,
              headers: {...headers, 'if-none-match': ifNoneMatch},
            );
            expect(conditional.status, 304, reason: reason);
            expect(conditional.bodyBytes, isEmpty, reason: reason);
            expect(validators(conditional), validators(full), reason: reason);
            conditional
              ..assertHeaderMissing('content-encoding')
              ..assertHeaderMissing('content-type');
          }
        }
      }
    });

    test('a 304 to If-Modified-Since varies as the 200 does', () async {
      (await client.get(
          '/api/big-dated',
          headers: {
            'accept-encoding': 'gzip',
            'if-modified-since': 'Sat, 24 Oct 2026 10:00:00 GMT',
          },
        ))
        ..assertStatus(304)
        ..assertHeader('vary', 'Accept-Encoding')
        ..assertHeaderMissing('etag');
    });
  });

  test('options parse as Laravel parses them', () {
    expect(CacheHeadersMiddleware.parseOptions('public;max_age=3600;etag;'), {
      'public': null,
      'max_age': '3600',
      'etag': null,
    });
  });
}
