import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A disk whose own service is down: it fails as an S3 client does.
final class _DownDisk implements Disk {
  @override
  Future<void> putStream(String path, Stream<List<int>> contents) async {
    await contents.drain<void>();
    throw const ConnectionException('The bucket cannot be reached.');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `Http.breaker`: a service that keeps failing is not called for a while.
void main() {
  late HttpClientFactory http;
  late HttpFake fake;
  late List<Duration> waits;

  /// What the fake service does: a status, or an exception to throw.
  late Object answer;

  setUp(() {
    Clock.fake(DateTime.utc(2026, 12, 22, 12));
    addTearDown(Clock.restore);
    waits = [];
    answer = 200;
    http = HttpClientFactory(sleep: (wait) async => waits.add(wait));
    fake = http.fake({
      '*': (ClientRequest request) => switch (answer) {
        final int status => Http.response('', status),
        final Exception error => throw error,
        final Object body => Http.response(body),
      },
    });
  });

  PendingRequest payments({
    int failures = 3,
    Duration within = const Duration(minutes: 1),
    Duration coolDown = const Duration(seconds: 30),
    int? maxConcurrent,
  }) => http.request().breaker(
    service: 'payments',
    failures: failures,
    within: within,
    coolDown: coolDown,
    maxConcurrent: maxConcurrent,
  );

  const url = 'https://api.example.com/charges';

  Future<void> fail(int times, {Object how = 500}) async {
    answer = how;
    for (var i = 0; i < times; i++) {
      try {
        await payments().get(url);
      } on ConnectionException catch (error) {
        expect(error, isNot(isA<HttpBreakerException>()));
      }
    }
  }

  Matcher refuses(Duration retryAfter, {bool full = false}) => throwsA(
    isA<HttpBreakerException>()
        .having((e) => e.service, 'service', 'payments')
        .having((e) => e.retryAfter, 'retryAfter', retryAfter)
        .having((e) => e.isFull, 'isFull', full),
  );

  group('opens', () {
    test('after so many 5xx answers, and says when it tries again', () async {
      await fail(3);
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
      Clock.travel(const Duration(seconds: 12));
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 18)),
      );
      fake.assertSentCount(3); // The refused calls went nowhere.
    });

    test('after connection errors and timeouts', () async {
      await fail(1, how: const ConnectionException('refused'));
      await fail(2, how: const ConnectionException('slow', isTimeout: true));
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('not after 4xx answers', () async {
      await fail(10, how: 404);
      await fail(10, how: 429);
      expect((await payments().get(url)).status, 429);
    });

    test('not after failures further apart than the window', () async {
      await fail(2);
      Clock.travel(const Duration(seconds: 61));
      await fail(2);
      expect((await payments().get(url)).status, 500); // The third within it.
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('although other calls succeed in between', () async {
      for (var i = 0; i < 3; i++) {
        await fail(1);
        answer = 200;
        if (i < 2) {
          await payments().get(url);
        }
      }
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('not after errors that are not the service', () async {
      await fail(2);
      answer = const FormatException('a bug in the stub');
      for (var i = 0; i < 5; i++) {
        await expectLater(payments().get(url), throwsFormatException);
      }
      answer = 200;
      expect((await payments().get(url)).ok, isTrue);
    });
  });

  group('after the cool-down', () {
    setUp(() => fail(3));

    test('one call goes through, and its success closes it', () async {
      Clock.travel(const Duration(seconds: 30));
      final body = StreamController<List<int>>();
      answer = body.stream;
      final probe = payments().get(url);
      await pumpEventQueue();
      for (var i = 0; i < 3; i++) {
        await expectLater(
          payments().get(url),
          refuses(const Duration(seconds: 1)),
        );
      }
      fake.assertSentCount(4);
      await body.close();
      expect((await probe).ok, isTrue);
      answer = 200;
      expect((await payments().get(url)).ok, isTrue);
      await fail(2); // The old failures are forgotten.
      expect((await payments().get(url)).status, 500);
    });

    test('a 4xx is an answer too', () async {
      Clock.travel(const Duration(seconds: 30));
      answer = 404;
      expect((await payments().get(url)).status, 404);
      expect((await payments().get(url)).status, 404);
    });

    test('one more failure opens it for the whole cool-down', () async {
      Clock.travel(const Duration(seconds: 45));
      expect((await payments().get(url)).status, 500);
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('a call that ends without an answer leaves the next to try', () async {
      Clock.travel(const Duration(seconds: 30));
      answer = const FormatException('a bug in the stub');
      await expectLater(payments().get(url), throwsFormatException);
      answer = 200;
      expect((await payments().get(url)).ok, isTrue);
    });

    test('a clock set back does not keep it open', () async {
      Clock.travel(const Duration(hours: -2));
      answer = 200;
      expect((await payments().get(url)).ok, isTrue);
    });
  });

  test('a call from before a change neither closes nor opens it', () async {
    final good = StreamController<List<int>>();
    // ignore: close_sinks (it ends with an error)
    final bad = StreamController<List<int>>();
    answer = good.stream;
    final lateSuccess = payments().get(url);
    answer = bad.stream;
    final lateFailure = payments(failures: 1).get(url);
    await pumpEventQueue();

    await fail(3);
    await good.close();
    expect((await lateSuccess).ok, isTrue);
    await expectLater(
      payments().get(url),
      refuses(const Duration(seconds: 30)),
    );

    Clock.travel(const Duration(seconds: 30));
    answer = 200;
    await payments().get(url); // Closes it.
    bad.addError(const ConnectionException('slow', isTimeout: true));
    await expectLater(lateFailure, throwsA(isA<ConnectionException>()));
    expect((await payments().get(url)).ok, isTrue);
  });

  test('a success from before it opened does not end the one try', () async {
    final before = StreamController<List<int>>();
    final during = StreamController<List<int>>();
    answer = before.stream;
    final late = payments().get(url);
    await pumpEventQueue();
    await fail(3);
    Clock.travel(const Duration(seconds: 30));
    answer = during.stream;
    final probe = payments().get(url);
    await pumpEventQueue();
    await before.close();
    expect((await late).ok, isTrue);
    await expectLater(payments().get(url), refuses(const Duration(seconds: 1)));
    await during.close();
    expect((await probe).ok, isTrue);
  });

  test('the message is one a client may read, the text names it', () async {
    await fail(3);
    await expectLater(
      payments().get(url),
      throwsA(
        isA<HttpBreakerException>()
            .having((e) => e.message, 'message', 'Service Unavailable')
            .having((e) => '$e', 'text', contains('[payments]')),
      ),
    );
  });

  group('with retry', () {
    test('every try counts, and none follows once it is open', () async {
      answer = 503;
      final response = await payments().retry(5).get(url);
      expect(response.status, 503); // Its own last answer, not a refusal.
      fake.assertSentCount(3);
      expect(waits, hasLength(2));
    });

    test('a connection error is thrown as it was', () async {
      answer = const ConnectionException('refused');
      await expectLater(
        payments().retry(5).get(url),
        throwsA(
          isA<ConnectionException>()
              .having((e) => e.message, 'message', 'refused')
              .having((e) => e, 'type', isNot(isA<HttpBreakerException>())),
        ),
      );
    });

    test('opened by others during the wait: its own last answer', () async {
      http = HttpClientFactory(sleep: (_) => fail(2));
      fake = http.fake({'*': (ClientRequest _) => Http.response('', 500)});
      expect((await payments().retry(5).get(url)).status, 500);
      fake.assertSentCount(3);
    });

    test('a refused call is not tried again', () async {
      await fail(3);
      await expectLater(
        payments().retry(5).get(url),
        refuses(const Duration(seconds: 30)),
      );
      expect(waits, isEmpty);
    });
  });

  group('a service', () {
    test('without a name is the host and port of the URL', () async {
      Future<ClientResponse> get(String url) =>
          http.request().breaker(failures: 1).get(url);
      answer = 500;
      await get('https://user:secret@down.example.com/a');
      await expectLater(
        get('https://down.example.com/b'),
        throwsA(
          isA<HttpBreakerException>().having(
            (e) => e.service,
            'service',
            'down.example.com:443',
          ),
        ),
      );
      expect((await get('https://down.example.com:8443/')).status, 500);
      expect((await get('http://down.example.com/')).status, 500);
      expect((await get('https://up.example.com/')).status, 500);
    });

    test('with a name spans hosts, and calls without a breaker', () async {
      await fail(3);
      await expectLater(
        payments().get('https://other.example.com/'),
        refuses(const Duration(seconds: 30)),
      );
      expect((await http.request().get(url)).status, 500);
    });

    test('that nobody calls any more is not kept in memory', () async {
      PendingRequest call(int failures) =>
          http.request().breaker(failures: failures);
      for (var i = 0; i < 500; i++) {
        answer = 200;
        await call(1).get('https://up$i.example.com/');
        answer = 500;
        await call(1).get('https://open$i.example.com/');
        await call(2).get('https://failed$i.example.com/');
      }
      expect(http.breakers.length, 1000);
      Clock.travel(const Duration(minutes: 1));
      await call(2).get('https://new.example.com/');
      expect(http.breakers.length, 501); // The open ones wait for their try.
      Clock.travel(const Duration(minutes: 4));
      for (var i = 0; i < 500; i++) {
        await call(2).get('https://other$i.example.com/');
      }
      expect(http.breakers.length, lessThanOrEqualTo(501));
    });

    test('is forgotten by restore()', () async {
      await fail(3);
      http.restore();
      fake = http.fake({});
      expect((await payments().get(url)).ok, isTrue);
    });
  });

  group('maxConcurrent', () {
    test('refuses calls above it at once, and is no failure', () async {
      final bodies = [
        for (var i = 0; i < 2; i++) StreamController<List<int>>(),
      ];
      final running = <Future<ClientResponse>>[];
      for (final body in bodies) {
        answer = body.stream;
        running.add(payments(maxConcurrent: 2).get(url));
        await pumpEventQueue();
      }
      for (var i = 0; i < 5; i++) {
        await expectLater(
          payments(maxConcurrent: 2).get(url),
          refuses(const Duration(seconds: 1), full: true),
        );
      }
      fake.assertSentCount(2);
      for (final body in bodies) {
        await body.close();
      }
      await Future.wait(running);
      answer = 200;
      expect((await payments(maxConcurrent: 2).get(url)).ok, isTrue);
    });

    test('counts a failed call as ended', () async {
      answer = const FormatException('a bug in the stub');
      for (var i = 0; i < 3; i++) {
        await expectLater(
          payments(maxConcurrent: 1).get(url),
          throwsFormatException,
        );
      }
    });
  });

  test('settings that cannot work are refused', () {
    final request = http.request();
    expect(() => request.breaker(service: ''), throwsArgumentError);
    expect(() => request.breaker(failures: 0), throwsArgumentError);
    expect(() => request.breaker(within: .zero), throwsArgumentError);
    expect(() => request.breaker(coolDown: .zero), throwsArgumentError);
    expect(() => request.breaker(maxConcurrent: 0), throwsArgumentError);
  });

  group('over the network', () {
    test('a server that hangs, and one that is gone', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) => socket.listen(null, onError: (Object _) {}));
      final dead = 'http://127.0.0.1:${server.port}/';
      final real = HttpClientFactory();
      addTearDown(real.close);
      PendingRequest call() => real
          .request()
          .timeout(const Duration(milliseconds: 1))
          .breaker(service: 'payments', failures: 2);
      await expectLater(
        call().get(dead),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.isTimeout,
            'timeout',
            true,
          ),
        ),
      );
      await server.close();
      await expectLater(
        call().timeout(const Duration(seconds: 5)).get(dead),
        throwsA(isA<ConnectionException>()),
      );
      await expectLater(call().get(dead), refuses(const Duration(seconds: 30)));
    });

    test('a disk that fails is not a failure of the service', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.add(Uint8List(10));
        await request.response.close();
      });
      final real = HttpClientFactory();
      addTearDown(real.close);
      PendingRequest call() =>
          real.request().breaker(service: 'cdn', failures: 1);
      final file = 'http://127.0.0.1:${server.port}/a.pdf';
      await expectLater(
        call().sink(_DownDisk(), 'a.pdf').get(file),
        throwsA(isA<ConnectionException>()),
      );
      expect((await call().get(file)).ok, isTrue);
    });
  });
}
