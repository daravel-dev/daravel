import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The client follows a redirect, and the token of `withToken` does not go
/// along: dart:io drops `Authorization` when it follows one. Pinned here
/// so a change of that behaviour shows.
void main() {
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
  });
  tearDown(() => app.shutdown());

  for (final host in ['127.0.0.1', 'localhost']) {
    test(
      'a redirect to $host on another port does not carry the token',
      () async {
        String? authorization = 'not reached';
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => target.close(force: true));
        target.listen((r) {
          authorization = r.headers.value(HttpHeaders.authorizationHeader);
          r.response.close();
        });
        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => origin.close(force: true));
        origin.listen((r) {
          r.response
            ..statusCode = 302
            ..headers.set('location', 'http://$host:${target.port}/x')
            ..close();
        });
        final response = await app.run(
          () =>
              Http.withToken('secret-token')
                  .get('http://127.0.0.1:${origin.port}/start'),
        );
        expect(response.status, 200, reason: 'the redirect is followed');
        expect(authorization, isNull, reason: 'without the token');
      },
      tags: 'security',
    );
  }

  test(
    'withoutRedirecting returns the redirect and asks nobody else',
    () async {
      var reached = 0;
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => target.close(force: true));
      target.listen((r) {
        reached++;
        r.response.close();
      });
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((r) {
        r.response
          ..statusCode = 302
          ..headers.set('location', 'http://127.0.0.1:${target.port}/x')
          ..close();
      });
      final url = 'http://127.0.0.1:${origin.port}/start';
      final response = await app.run(() => Http.withoutRedirecting().get(url));
      expect(response.status, 302);
      expect(response.header('location'), endsWith('/x'));
      expect(response.successful, isFalse);
      expect(reached, 0);

      // The next request of the pooled client follows as before.
      expect((await app.run(() => Http.get(url))).status, 200);
      expect(reached, 1);
    },
  );

  /// A server that answers each path of [locations] with that status and
  /// `Location`, and any other with 200; what it got is in [got].
  Future<(String, List<HttpRequest>)> redirecting(
    Map<String, (int, String?)> locations,
  ) async {
    final got = <HttpRequest>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      await r.drain<void>();
      got.add(r);
      if (locations[r.uri.path] case (final status, final to)) {
        r.response.statusCode = status;
        if (to != null) {
          r.response.headers.set('location', to);
        }
        r.response.write('moved');
      }
      await r.response.close();
    });
    return ('http://127.0.0.1:${server.port}', got);
  }

  String? header(HttpRequest request, String name) =>
      request.headers.value(name);

  test('a redirect on the same origin takes the headers along, on the same '
      'connection', () async {
    final (base, got) = await redirecting({
      '/a/start': (302, 'next?x=1'),
      '/a/next': (308, '/end'),
    });
    final response = await app.run(
      () =>
          Http.withToken('secret')
              .withHeaders({'x-trace': 't1', 'accept': 'text/plain'})
              .get('$base/a/start'),
    );
    expect(response.status, 200);
    expect(got.map((r) => '${r.method} ${r.uri}'), [
      'GET /a/start',
      'GET /a/next?x=1',
      'GET /end',
    ]);
    for (final request in got) {
      expect(header(request, 'authorization'), 'Bearer secret');
      expect(header(request, 'x-trace'), 't1');
      expect(header(request, 'accept'), 'text/plain');
    }
    expect(got.map((r) => r.connectionInfo!.remotePort).toSet(), hasLength(1));
  });

  test('a POST follows a 303 only, with a GET and no body', () async {
    final (base, got) = await redirecting({
      '/see': (303, '/end'),
      '/found': (302, '/end'),
    });
    await app.run(() async {
      expect((await Http.post('$base/see', json: {'a': 1})).status, 200);
      expect((await Http.post('$base/found', json: {'a': 1})).status, 302);
    });
    expect(got.map((r) => '${r.method} ${r.uri}'), [
      'POST /see',
      'GET /end',
      'POST /found',
    ]);
    expect(got[1].contentLength, lessThanOrEqualTo(0));
    expect(header(got[1], 'transfer-encoding'), isNull);
  });

  test('a HEAD stays one, and the login of the URL stays on its '
      'origin', () async {
    final (base, got) = await redirecting({'/start': (301, '/end')});
    final url = base.replaceFirst('//', '//ann:pw@');
    await app.run(() => Http.head('$url/start'));
    expect(got.map((r) => '${r.method} ${r.uri}'), [
      'HEAD /start',
      'HEAD /end',
    ]);
    expect(header(got[0], 'authorization'), startsWith('Basic '));
    expect(header(got[1], 'authorization'), header(got[0], 'authorization'));
  });

  test('a loop, a sixth redirect and one without an address are '
      'errors', () async {
    final (base, got) = await redirecting({
      '/loop': (302, '/loop'),
      for (var i = 1; i < 9; i++) '/$i': (302, '/${i + 1}'),
      '/nowhere': (302, null),
    });
    Matcher failsWith(String message) => throwsA(
      isA<ConnectionException>()
          .having((e) => e.message, 'message', contains(message))
          .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isTrue),
    );
    await app.run(() async {
      await expectLater(
        Http.get('$base/loop'),
        failsWith('Redirect loop detected'),
      );
      expect(got, hasLength(2));
      got.clear();
      await expectLater(
        Http.get('$base/1'),
        failsWith('Redirect limit exceeded'),
      );
      expect(got, hasLength(6));
      await expectLater(
        Http.get('$base/nowhere'),
        failsWith('no Location header'),
      );
    });
  });
}
