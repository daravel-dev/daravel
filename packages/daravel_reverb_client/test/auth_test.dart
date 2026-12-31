@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:daravel_reverb_client/src/auth_support.dart';
import 'package:daravel_reverb_client/src/secretbox.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

import 'fake_pusher.dart';

/// What an auth endpoint, or an authorizer of the application's own, can
/// answer, and what the client makes of it.
void main() {
  late HttpServer endpoint;
  // The next answer of [endpoint]: status, body, and a delay.
  var answer = (200, '{"auth":"key:sig"}', Duration.zero);

  setUp(() async {
    answer = (200, '{"auth":"key:sig"}', Duration.zero);
    endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    endpoint.listen((request) async {
      await utf8.decodeStream(request);
      final (status, body, delay) = answer;
      await Future<void>.delayed(delay);
      request.response
        ..statusCode = status
        ..write(body);
      await request.response.close();
    });
  });

  tearDown(() => endpoint.close(force: true));

  String url() => 'http://127.0.0.1:${endpoint.port}/broadcasting/auth';

  Matcher refused(int status, String message) => isA<EchoAuthException>()
      .having((e) => e.status, 'status', status)
      .having((e) => e.message, 'message', message);

  group('an HTTP endpoint', () {
    test('a 2xx answer that is not JSON: the status, "invalid json"', () async {
      final auth = EchoAuth.endpoint(url());
      for (final body in ['<html>login</html>', '']) {
        answer = (200, body, Duration.zero);
        await expectLater(
          auth.authorize('1.2', 'private-orders'),
          throwsA(refused(200, 'invalid json')),
          reason: body,
        );
      }
    });

    test('auth and channel_data must be strings', () async {
      final auth = EchoAuth.endpoint(url());
      answer = (201, '{"auth":7}', Duration.zero);
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(201, 'no auth')),
      );
      answer = (200, '[1]', Duration.zero);
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(200, 'not a JSON object')),
      );
      answer = (200, '{"auth":"k:s","channel_data":{"id":1}}', Duration.zero);
      await expectLater(
        auth.authorize('1.2', 'presence-room'),
        throwsA(refused(200, 'channel_data is not a string')),
      );
    });

    test('an encrypted channel needs a shared_secret of 32 bytes, refused '
        'with the status the endpoint answered', () async {
      final auth = EchoAuth.endpoint(url());
      for (final (secret, message) in [
        (null, 'no shared_secret'),
        ('%%%', 'shared_secret is not base64'),
        (
          base64.encode(List.filled(16, 1)),
          'shared_secret is 16 bytes, not 32',
        ),
      ]) {
        answer = (
          200,
          jsonEncode({'auth': 'k:s', 'shared_secret': ?secret}),
          Duration.zero,
        );
        await expectLater(
          auth.authorize('1.2', 'private-encrypted-orders'),
          throwsA(refused(200, message)),
          reason: message,
        );
      }
      answer = (
        200,
        jsonEncode({
          'auth': 'k:s',
          'shared_secret': base64.encode(List.filled(32, 1)),
        }),
        Duration.zero,
      );
      expect(
        await auth.authorize('1.2', 'private-encrypted-orders'),
        containsPair('auth', 'k:s'),
      );
    });

    test('an answer slower than the timeout: status 0, "timeout"', () async {
      answer = (200, '{"auth":"k:s"}', const Duration(milliseconds: 600));
      final auth = EchoAuth.endpoint(
        url(),
        timeout: const Duration(milliseconds: 100),
      );
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(0, 'timeout')),
      );
    });

    test('a token that does not come: the timeout counts, and a late one '
        'sends nothing', () async {
      final given = _CountingClient();
      final token = Completer<String?>();
      final auth = EchoAuth.bearer(
        () => token.future,
        endpoint: url(),
        client: given,
        timeout: const Duration(milliseconds: 100),
      );
      await expectLater(
        auth
            .authorize('1.2', 'private-orders')
            .timeout(const Duration(seconds: 3)),
        throwsA(refused(0, 'timeout')),
      );
      token.complete('late');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(given.sent, 0);
    });

    test('a token callback that is busy for longer: nothing is sent', () async {
      var asked = 0;
      final asking = http_testing.MockClient((_) async {
        asked++;
        return http.Response('{"auth":"key:sig"}', 200);
      });
      final auth = EchoAuth.bearer(
        () {
          sleep(const Duration(milliseconds: 60));
          return 'token';
        },
        endpoint: url(),
        client: asking,
        timeout: const Duration(milliseconds: 30),
      );
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(0, 'timeout')),
      );
      expect(asked, 0);
    });

    test('the token and the request share one timeout', () async {
      answer = (200, '{"auth":"k:s"}', const Duration(milliseconds: 1500));
      final auth = EchoAuth.bearer(
        () => Future.delayed(const Duration(milliseconds: 1000), () => 't'),
        endpoint: url(),
        timeout: const Duration(seconds: 2),
      );
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(0, 'timeout')),
      );
    });

    test('a token that fails is that failure, also a late one', () async {
      final given = _CountingClient();
      final auth = EchoAuth.bearer(
        () async => throw TimeoutException('the refresh'),
        endpoint: url(),
        client: given,
      );
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'the refresh',
          ),
        ),
      );
      final token = Completer<String?>();
      final late = EchoAuth.bearer(
        () => token.future,
        endpoint: url(),
        client: given,
        timeout: const Duration(milliseconds: 50),
      );
      await expectLater(
        late
            .authorize('1.2', 'private-orders')
            .timeout(const Duration(seconds: 3)),
        throwsA(refused(0, 'timeout')),
      );
      // Nobody waits for it any more: no unhandled error either.
      token.completeError(StateError('no session'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(given.sent, 0);
    });

    test('a request without any answer is ended at the timeout', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(silent.close);
      var open = 0;
      silent.listen((socket) {
        open++;
        socket.listen(
          (_) {},
          onError: (Object _) {},
          onDone: () {
            open--;
            socket.destroy();
          },
        );
      });
      final auth = EchoAuth.endpoint(
        'http://127.0.0.1:${silent.port}/broadcasting/auth',
        timeout: const Duration(milliseconds: 200),
      );
      await expectLater(
        auth.authorize('1.2', 'private-orders'),
        throwsA(refused(0, 'timeout')),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (open > 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(open, 0);
    });

    test('shared by many connections: however many of them close, one that '
        'is there goes on, and one that is gone does not', () async {
      final tokens = <Completer<String>>[];
      var sent = 0;
      final auth = EchoAuth.bearer(
        () {
          tokens.add(Completer());
          return tokens.last.future;
        },
        endpoint: url(),
        client: http_testing.MockClient((_) async {
          sent++;
          return http.Response('{"auth":"key:sig"}', 200);
        }),
      );
      final shared = auth as ClosableEchoAuth;
      final gone = auth.authorize('1.1', 'private-orders');
      final ended = expectLater(gone, throwsA(refused(0, 'closed')));
      shared.close('1.1');
      // Another connection with the same id.
      final there = auth.authorize('1.1', 'private-orders');
      for (var i = 0; i < 40; i++) {
        shared.close('2.$i');
      }
      tokens[0].complete('old');
      await ended;
      expect(sent, 0);
      tokens[1].complete('new');
      expect(await there, {'auth': 'key:sig'});
      expect(sent, 1);
    });

    group('an answer without an end', () {
      late ServerSocket endless;
      late Completer<int> stopped;
      // Before the headers, and between two pieces of the body.
      var before = Duration.zero;
      var pause = Duration.zero;

      setUp(() async {
        before = Duration.zero;
        pause = const Duration(milliseconds: 20);
        // Its own: a socket of the test before may end only now.
        final ended = stopped = Completer<int>();
        endless = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        endless.listen((socket) {
          var sent = 0;
          void stop() {
            if (!ended.isCompleted) {
              ended.complete(sent);
            }
          }

          unawaited(
            socket.done.then((_) => stop(), onError: (Object _) => stop()),
          );
          var asked = false;
          socket.listen(
            (_) async {
              if (asked) {
                return;
              }
              asked = true;
              await Future<void>.delayed(before);
              socket.write(
                'HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n',
              );
              final piece = 'x' * 4096;
              while (!ended.isCompleted) {
                socket.write('1000\r\n$piece\r\n');
                sent += piece.length;
                await Future<void>.delayed(pause);
              }
            },
            onDone: stop,
            onError: (Object _) => stop(),
          );
        });
      });

      tearDown(() async {
        if (!stopped.isCompleted) {
          stopped.complete(-1);
        }
        await endless.close();
      });

      EchoAuth auth(Duration timeout) => EchoAuth.endpoint(
        'http://127.0.0.1:${endless.port}/broadcasting/auth',
        timeout: timeout,
      );

      test('is not read any more after the timeout', () async {
        await expectLater(
          auth(const Duration(milliseconds: 500))
              .authorize('1.2', 'private-orders'),
          throwsA(refused(0, 'timeout')),
        );
        await stopped.future.timeout(const Duration(seconds: 5));
      });

      test('nor when it began only after the timeout', () async {
        before = const Duration(milliseconds: 500);
        await expectLater(
          auth(const Duration(milliseconds: 200))
              .authorize('1.2', 'private-orders'),
          throwsA(refused(0, 'timeout')),
        );
        await stopped.future.timeout(const Duration(seconds: 5));
      });

      test('is refused past 1 MiB, long before the timeout', () async {
        pause = Duration.zero;
        await expectLater(
          auth(const Duration(seconds: 20))
              .authorize('1.2', 'private-orders')
              .timeout(const Duration(seconds: 9)),
          throwsA(refused(200, 'longer than 1 MiB')),
        );
        await stopped.future.timeout(const Duration(seconds: 5));
      });
    });

    test("a client the application gives is used and not closed; the "
        "client's own is closed by disconnect and made again", () async {
      final given = _CountingClient();
      final auth = EchoAuth.bearer(() => 't', endpoint: url(), client: given);
      expect(
        await auth.authorize('1.2', 'private-a'),
        containsPair('auth', 'key:sig'),
      );
      expect(given.sent, 1);
      final server = await FakePusher.start();
      addTearDown(server.close);
      final echo = Echo.reverb(key: 'k', host: server.host, auth: auth);
      await echo.disconnect();
      expect(given.closed, isFalse);

      // Without a client: one is made, and after disconnect made again.
      final own = EchoAuth.endpoint(url());
      final second = Echo.reverb(key: 'k', host: server.host, auth: own);
      expect(
        await own.authorize('1.2', 'private-a'),
        containsPair('auth', 'key:sig'),
      );
      await second.disconnect();
      expect(
        await own.authorize('1.2', 'private-a'),
        containsPair('auth', 'key:sig'),
      );
    });

    test('a stale keep-alive connection closed before the response is retried '
        'once on a fresh connection', () async {
      final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(raw.close);
      var requests = 0;
      raw.listen((socket) {
        final buffer = <int>[];
        var closed = false;
        socket.listen((chunk) {
          if (closed) {
            return;
          }
          buffer.addAll(chunk);
          if (!utf8.decode(buffer, allowMalformed: true).contains('\r\n\r\n')) {
            return;
          }
          requests++;
          if (requests == 1) {
            const body = '{"auth":"key:first"}';
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              'Connection: keep-alive\r\n'
              '\r\n'
              '$body',
            );
            buffer.clear();
          } else if (requests == 2) {
            // Draining worker closes the pooled keep-alive socket before
            // answering the second POST.
            closed = true;
            socket.destroy();
          } else {
            closed = true;
            const body = '{"auth":"key:second"}';
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              'Connection: close\r\n'
              '\r\n'
              '$body',
            );
            unawaited(socket.close());
          }
        });
      });

      final auth = EchoAuth.bearer(
        () => 't',
        endpoint: 'http://127.0.0.1:${raw.port}/broadcasting/auth',
      );
      expect(
        await auth.authorize('1.1', 'private-orders'),
        containsPair('auth', 'key:first'),
      );
      expect(
        await auth.authorize('2.2', 'private-orders'),
        containsPair('auth', 'key:second'),
      );
      expect(requests, 3);
    });
  });

  group('an authorizer of the application', () {
    test('checked the same way, with status 0', () async {
      for (final (result, message) in <(Map<String, Object?>, String)>[
        ({}, 'no auth'),
        ({'auth': 1}, 'no auth'),
        (
          {
            'auth': 'k:s',
            'shared_secret': base64.encode([1, 2, 3]),
          },
          'shared_secret is 3 bytes, not 32',
        ),
      ]) {
        final auth = EchoAuth.custom((_, _) => result);
        await expectLater(
          auth.authorize('1.2', 'private-encrypted-orders'),
          throwsA(refused(0, message)),
          reason: message,
        );
      }
    });

    test('an encrypted channel with a short key is not subscribed: the '
        'error says why', () async {
      final server = await FakePusher.start();
      addTearDown(server.close);
      final echo = Echo.reverb(
        key: 'k',
        host: server.host,
        auth: EchoAuth.custom(
          (_, _) => {
            'auth': 'k:s',
            'shared_secret': base64.encode(List.filled(16, 1)),
          },
        ),
      );
      addTearDown(echo.disconnect);
      final errors = <Object>[];
      final reported = <Map<String, Object?>>[];
      echo.onError.listen(reported.add);
      echo.encryptedPrivate('orders').error(errors.add);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (errors.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(errors.single, refused(0, 'shared_secret is 16 bytes, not 32'));
      expect(reported.single, {
        'channel': 'private-encrypted-orders',
        'status': 0,
      });
      expect(
        server.received.where((f) => f['event'] == 'pusher:subscribe'),
        isEmpty,
      );
    });
  });

  test('Poly1305 with a key that is not 32 bytes: an ArgumentError', () {
    expect(() => Secretbox.poly1305([1, 2], [1, 2, 3]), throwsArgumentError);
  });
}

/// A client that counts what it sends and whether it was closed.
final class _CountingClient extends http.BaseClient {
  final _inner = http.Client();
  int sent = 0;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sent++;
    return _inner.send(request);
  }

  @override
  void close() {
    closed = true;
    _inner.close();
  }
}
