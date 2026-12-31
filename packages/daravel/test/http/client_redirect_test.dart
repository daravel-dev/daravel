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

  test('a redirect is followed whatever its compressed body is, which nobody '
      'reads', () async {
    final page = gzip.encode(List<int>.filled(1000, 0x61));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) {
      final body = switch (r.uri.path) {
        '/cut' => page.sublist(0, page.length ~/ 2),
        '/damaged' => [1, 2, 3],
        _ => page,
      };
      r.response
        ..statusCode = r.uri.path == '/end' ? 200 : 302
        ..headers.set('location', '/end')
        ..headers.set('content-encoding', 'gzip')
        ..add(body)
        ..close();
    });
    await app.run(() async {
      for (final path in ['whole', 'cut', 'damaged']) {
        final url = 'http://127.0.0.1:${server.port}/$path';
        final response = await Http.get(url);
        expect(response.status, 200, reason: path);
        expect(response.body, 'a' * 1000, reason: path);
      }
    });
  });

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

  test('a loop over another origin, with the login in the address', () async {
    final to = <String, (int, String?)>{};
    final (there, _) = await redirecting(to);
    final (base, got) = await redirecting({
      '/start': (302, '/account'),
      '/account': (302, '$there/logout'),
    });
    final own = base.replaceFirst('//', '//ann:pw@');
    to['/logout'] = (302, '$own/account');
    await expectLater(
      app.run(() => Http.get('$own/start')),
      throwsA(isA<ConnectionException>()),
    );
    expect(got.map((r) => r.uri.path), ['/start', '/account']);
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

  test('the same relative address from two places is no loop', () async {
    final (base, got) = await redirecting({
      '/a/b/': (302, '../'),
      '/a/': (302, '../'),
      '/loop/': (302, './'),
    });
    await app.run(() async {
      expect((await Http.get('$base/a/b/')).status, 200);
      expect(got, hasLength(3));
      await expectLater(
        Http.get('$base/loop/'),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.message,
            'message',
            contains('Redirect loop detected'),
          ),
        ),
      );
    });
  });

  test('nor is the same address, once without the credentials', () async {
    final a = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => a.close(force: true));
    final b = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => b.close(force: true));
    final account = 'http://127.0.0.1:${a.port}/account';
    a.listen((request) async {
      if (request.uri.path == '/start') {
        await request.response.redirect(Uri.parse('/account'));
      } else if (request.headers['authorization'] != null) {
        await request.response.redirect(
          Uri.parse('http://127.0.0.1:${b.port}/logout'),
        );
      } else {
        request.response.write('public');
        await request.response.close();
      }
    });
    b.listen((request) => request.response.redirect(Uri.parse(account)));
    await app.run(() async {
      final response = await Http.withToken('t')
          .get('http://127.0.0.1:${a.port}/start');
      expect(response.body, 'public');
    });
  });

  test('the user agent and the encodings are those the caller chose, also '
      'after a redirect', () async {
    final (base, got) = await redirecting({'/start': (302, '/end')});
    await app.run(
      () =>
          Http.withHeaders(const {'accept-encoding': 'identity'})
              .withUserAgent('shop/1.0')
              .get('$base/start'),
    );
    expect(got, hasLength(2));
    for (final request in got) {
      expect(request.headers['user-agent'], ['shop/1.0']);
      expect(request.headers['accept-encoding'], ['identity']);
      expect(header(request, 'host'), Uri.parse(base).authority);
    }

    // As the user agent is not beside that of dart:io, a token is not beside
    // the login of the URL.
    got.clear();
    final url = base.replaceFirst('//', '//ann:pw@');
    await app.run(() => Http.withToken('secret').get('$url/end'));
    expect(got.single.headers['authorization'], ['Bearer secret']);
    expect(got.single.headers['user-agent'], ['Daravel']);
    got.clear();
    await app.run(() => Http.withToken('secret').get('$url/start'));
    expect(got, hasLength(2));
    expect(got.last.headers['authorization'], ['Bearer secret']);
  });

  test('a header of the caller\'s own goes to another origin, a body and the '
      'login do not', () async {
    final (target, reached) = await redirecting({});
    for (final status in [301, 302, 303, 307, 308]) {
      final (base, _) = await redirecting({'/start': (status, '$target/x')});
      for (final method in ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE']) {
        reached.clear();
        final response = await app.run(
          () =>
              Http.withToken('secret')
                  .withHeaders({'x-api-key': 'k', 'cookie': 'a=b'})
                  .send(method, '$base/start', body: 'text'),
        );
        final reason = '$method $status';
        if (const {'GET', 'HEAD'}.contains(method) ||
            method == 'POST' && status == 303) {
          expect(response.status, 200, reason: reason);
          final request = reached.single;
          expect(request.method, method == 'HEAD' ? 'HEAD' : 'GET');
          expect(header(request, 'x-api-key'), 'k', reason: reason);
          expect(header(request, 'authorization'), isNull, reason: reason);
          expect(header(request, 'cookie'), isNull, reason: reason);
          expect(request.contentLength, lessThanOrEqualTo(0), reason: reason);
        } else {
          expect(response.status, status, reason: reason);
          expect(reached, isEmpty, reason: reason);
        }
      }
    }
  });

  test('an address that cannot be used is an error of the server, which '
      'retry() and breaker() see', () async {
    for (final location in [
      'http://[bad',
      'http://a b/',
      'ftp://127.0.0.1/x?token=secret',
      'file:///etc/hosts',
      '//',
    ]) {
      final (base, got) = await redirecting({'/start': (302, location)});
      Future<ClientResponse> send() => app.run(
        () => Http.retry(
          2,
          delay: Duration.zero,
        ).breaker(failures: 2, share: 0).get('$base/start'),
      );
      await expectLater(
        send(),
        throwsA(
          isA<ConnectionException>()
              .having(
                (e) => e.message,
                'message',
                allOf(contains('redirect'), isNot(contains('secret'))),
              )
              .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isTrue),
        ),
        reason: location,
      );
      expect(got, hasLength(2), reason: location);
      await expectLater(send(), throwsA(isA<HttpBreakerException>()));
    }
  });

  test('nor does it send a POST again that was answered', () async {
    final (base, got) = await redirecting({'/start': (303, 'shop://paid')});
    await expectLater(
      app.run(() => Http.retry(3, delay: Duration.zero).post('$base/start')),
      throwsA(isA<ConnectionException>()),
    );
    expect(got, hasLength(1));
  });

  test('nor when the GET that follows fails', () async {
    final gone = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final closed = 'http://127.0.0.1:${gone.port}/x';
    await gone.close();
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => silent.close(force: true));
    silent.listen((_) {});
    final down = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => down.close(force: true));
    down.listen((r) {
      r.response.statusCode = 503;
      r.response.close();
    });
    for (final (name, to) in [
      ('no Location', null),
      ('a loop', '/loop'),
      ('the sixth redirect', '/1'),
      ('no connection', closed),
      ('no answer', 'http://127.0.0.1:${silent.port}/x'),
      ('a 503', 'http://127.0.0.1:${down.port}/x'),
    ]) {
      for (final when in [null, Http.retryOnConnectionOr5xx, (_, _) => true]) {
        final (base, got) = await redirecting({
          '/start': (303, to),
          '/loop': (302, '/loop'),
          for (var n = 1; n < 6; n++) '/$n': (302, '/${n + 1}'),
        });
        final sent = app.run(
          () =>
              Http.timeout(const Duration(milliseconds: 300))
                  .retry(3, delay: Duration.zero, when: when)
                  .post('$base/start'),
        );
        if (name == 'a 503') {
          expect((await sent).status, 503);
        } else {
          await expectLater(
            sent,
            throwsA(
              isA<ConnectionException>().having(
                (e) => e.mayHaveBeenSent,
                'mayHaveBeenSent',
                isTrue,
              ),
            ),
            reason: name,
          );
        }
        expect(
          got.where((r) => r.method == 'POST'),
          hasLength(1),
          reason: name,
        );
      }
    }
  });

  test('a header that cannot be sent does not keep the connection', () async {
    final (base, got) = await redirecting({});
    await app.run(() async {
      App.make<HttpClientFactory>().maxConnectionsPerHost = 1;
      await expectLater(
        Http.withHeaders(const {'x-name': 'Jörg'}).get('$base/end'),
        throwsFormatException,
      );
      final next = await Http.timeout(const Duration(seconds: 5))
          .get('$base/end');
      expect(next.status, 200);
    });
    expect(got, hasLength(1));
  });

  test('a chain is one try and has one timeout', () async {
    final (base, got) = await redirecting({
      '/1': (302, '/2'),
      '/2': (307, '/3'),
      '/3': (308, '/loop'),
      '/loop': (302, '/loop'),
    });
    Future<ClientResponse> send() => app.run(
      () => Http.retry(
        3,
        delay: Duration.zero,
      ).breaker(failures: 3, share: 0).get('$base/1'),
    );
    await expectLater(send(), throwsA(isA<ConnectionException>()));
    expect(got.where((r) => r.uri.path == '/1'), hasLength(3));
    await expectLater(send(), throwsA(isA<HttpBreakerException>()));

    final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => slow.close(force: true));
    var asked = 0;
    slow.listen((r) async {
      final next = ++asked;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      r.response
        ..statusCode = 302
        ..headers.set('location', '/$next');
      await r.response.close();
    });
    await expectLater(
      app.run(
        () =>
            Http.timeout(const Duration(milliseconds: 700))
                .get('http://127.0.0.1:${slow.port}/'),
      ),
      throwsA(
        isA<ConnectionException>().having((e) => e.isTimeout, 'timeout', true),
      ),
    );
    expect(asked, 2, reason: 'each alone is within the timeout');
  });
}
