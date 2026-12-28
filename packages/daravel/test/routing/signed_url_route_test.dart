import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Through a real socket: which path a request has is decided there, and a
/// client library would tidy it up first.
void main() {
  const key = 'base64:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=';

  /// The signature of [text] with [key], as every version computes it.
  String signatureOf(String text) =>
      Hmac(sha256, utf8.encode(key)).convert(utf8.encode(text)).toString();

  late Application app;
  late ServerEngine engine;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': key,
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) {
            router
                .get('/export', (q) => 'export of ${q.routeParams['org']}')
                .domain('{org}.sign.test')
                .name('export')
                .middleware(['signed']);
            router
                .get('/files/{path*}', (q) => 'file ${q.routeParams['path']}')
                .name('files')
                .middleware(['signed']);
            router
                .get(
                  '/leave/{token}',
                  (q) => 'token ${q.routeParams['token']}.',
                )
                .where('token', '[A-Za-z0-9+/=]+')
                .name('leave')
                .middleware(['signed']);
            router
                .get('/{path*}', (q) => 'page ${q.routeParams['path']}')
                .name('page')
                .middleware(['signed']);
          },
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await engine.start();
  });

  tearDown(() async {
    await engine.stop();
    await app.shutdown();
  });

  /// The status and the body of `GET` [target], as written, on [host].
  Future<(int, String)> get(String target, {required String host}) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    socket.add(
      latin1.encode(
        'GET $target HTTP/1.1\r\nHost: $host\r\nConnection: close\r\n\r\n',
      ),
    );
    await socket.flush();
    final reply = await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 10));
    socket.destroy();
    return (
      int.parse(reply.split(' ')[1]),
      reply.substring(reply.indexOf('\r\n\r\n') + 4),
    );
  }

  Matcher answers(int status, String body) => isA<(int, String)>()
      .having((reply) => reply.$1, 'status', status)
      .having((reply) => reply.$2, 'body', contains(body));

  Router router() => app.container.make<Router>();

  /// The path and query of [url].
  String target(String url) {
    final uri = Uri.parse(url);
    return '${uri.path}?${uri.query}';
  }

  group('a signed URL holds for the route it was made for', () {
    test('the URL of a route with a domain, on its host only', () async {
      final signed = router().signedUrl('export', params: {'org': 'one'});
      expect(
        await get(target(signed), host: 'one.sign.test'),
        answers(200, 'export of one'),
      );
      expect((await get(target(signed), host: 'two.sign.test')).$1, 403);
      expect((await get(target(signed), host: 'plain.test')).$1, 403);
      // The host as the first part of a path is another URL, of a route
      // that answers on every host.
      expect(
        (await get('//one.sign.test${target(signed)}', host: 'plain.test')).$1,
        403,
      );
    });

    test('the URL of a route without one, on every host', () async {
      final signed = router().signedUrl(
        'files',
        params: {'path': 'a/b.pdf'},
        absolute: false,
      );
      for (final host in ['plain.test', 'one.sign.test']) {
        expect(await get(signed, host: host), answers(200, 'file a/b.pdf'));
        expect((await get('/$signed', host: host)).$1, 403);
      }
    });

    test('the URL of a wildcard whose value begins with a slash', () async {
      final signed = router().signedUrl(
        'page',
        params: {'path': '/one.sign.test/export'},
        absolute: false,
      );
      expect(signed, startsWith('/one.sign.test/export?signature='));
      expect(
        await get(signed, host: 'plain.test'),
        answers(200, 'page one.sign.test/export'),
      );
      final query = signed.substring(signed.indexOf('?'));
      expect((await get('/export$query', host: 'one.sign.test')).$1, 403);
    });

    test('a token of base64 arrives as it was given', () async {
      for (final token in ['a/b+c=', 'ab//cd==', '/9j/4AAQ==', 'abc/']) {
        final signed = router().signedUrl(
          'leave',
          params: {'token': token},
          absolute: false,
        );
        expect(
          await get(signed, host: 'plain.test'),
          answers(200, 'token $token.'),
        );
      }
    });

    test('a path that begins with two slashes is not signed', () async {
      const text = '//one.sign.test/export';
      final signature = signatureOf(text);
      expect(() => router().signer!.sign(text), throwsArgumentError);
      expect(
        (await get('$text?signature=$signature', host: 'plain.test')).$1,
        403,
      );
    });
  });

  test('a URL an earlier version signed still verifies', () async {
    expect(
      (await get(
        '/export?signature=${signatureOf('//one.sign.test/export')}',
        host: 'one.sign.test',
      )).$1,
      200,
    );
    expect(
      (await get(
        '/files/a.pdf?signature=${signatureOf('/files/a.pdf')}',
        host: 'plain.test',
      )).$1,
      200,
    );
    // And the other way round, for a deploy with both side by side.
    expect(
      router().signedUrl('export', params: {'org': 'one'}),
      'http://one.sign.test/export'
      '?signature=${signatureOf('//one.sign.test/export')}',
    );
  });

  test('a host to sign holds no slash, and its path begins with one', () {
    final signer = router().signer!;
    expect(() => signer.sign('/x', host: 'a.test/b'), throwsArgumentError);
    expect(() => signer.sign('x', host: 'a.test'), throwsArgumentError);
    // On a route with a domain the host ends at the first slash, so a path
    // with two of them is one text too.
    final signed = signer.sign('//b.test/x', host: 'a.test');
    expect(signer.verify(Uri.parse('http://h$signed'), host: 'a.test'), isTrue);
    expect(
      signer.verify(Uri.parse('http://h$signed'), host: 'b.test'),
      isFalse,
    );
  });

  test('signature and expires are reserved in the query', () {
    for (final name in ['signature', 'expires']) {
      expect(
        () => router().signedUrl(
          'files',
          params: {'path': 'a'},
          query: {name: '1'},
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'query')),
      );
      // An unsigned URL may have them.
      expect(
        router().url('files', params: {'path': 'a'}, query: {name: '1'}),
        '/files/a?$name=1',
      );
    }
  });

  test('a fragment is added to a signed URL, not signed', () async {
    final signer = router().signer!;
    expect(() => signer.sign('/files/a#page=2'), throwsArgumentError);
    // A value with the character in it is escaped, and signed.
    final signed = router().signedUrl(
      'files',
      params: {'path': 'a#1'},
      query: {'q': '#2'},
      absolute: false,
    );
    expect(await get(signed, host: 'plain.test'), answers(200, 'file a#1'));
  });
}
