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

/// A disk that takes the whole file and never ends writing it.
final class _StuckDisk implements Disk {
  @override
  Future<void> putStream(String path, Stream<List<int>> contents) async {
    await contents.drain<void>();
    await Completer<void>().future;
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
      Clock.travel(const Duration(seconds: 66));
      await fail(2);
      expect((await payments().get(url)).status, 500); // The third within it.
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('although some calls succeed in between', () async {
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

  group('with other calls that succeed', () {
    PendingRequest charge() => http.request().breaker(service: 'payments');

    /// [seconds] of [perSecond] calls, every [failing]th answered 500.
    Future<void> traffic({
      required int seconds,
      int perSecond = 500,
      int? failing,
    }) async {
      for (var i = 1; i <= seconds * perSecond; i++) {
        answer = failing != null && i % failing == 0 ? 500 : 200;
        await charge().get(url);
        if (i % 10 == 0) {
          Clock.travel(Duration(microseconds: 10000000 ~/ perSecond));
        }
      }
    }

    /// Fails [perSecond] calls a second until one is refused, and returns
    /// how long that took.
    Future<Duration> die({int perSecond = 1}) async {
      final since = Clock.now();
      answer = const ConnectionException('slow', isTimeout: true);
      while (Clock.now().difference(since) < const Duration(minutes: 5)) {
        try {
          await charge().get(url);
        } on HttpBreakerException {
          return Clock.now().difference(since);
        } on ConnectionException {
          Clock.travel(Duration(microseconds: 1000000 ~/ perSecond));
        }
      }
      throw StateError('It never opened.');
    }

    test('a busy service with 1% errors stays closed', () async {
      await traffic(seconds: 30, failing: 100); // None is refused.
      expect(fake.recorded, hasLength(15000));
    });

    test('a dead one opens after five', () async {
      expect(await die(), const Duration(seconds: 5));
      fake.assertSentCount(5);
    });

    test('one that dies after a busy minute opens within 12 s', () async {
      await traffic(seconds: 60);
      // A few calls a second finish while the others hang.
      expect(await die(), lessThanOrEqualTo(const Duration(seconds: 12)));
    });

    test('wherever in a time slot it dies', () async {
      for (final offset in [0, 1, 2, 3, 4, 5]) {
        http.restore();
        fake = http.fake({
          '*': (ClientRequest _) => switch (answer) {
            final int status => Http.response('', status),
            final Object error => throw error,
          },
        });
        Clock.fake(DateTime.utc(2026, 12, 22, 12, 0, offset));
        await traffic(seconds: 12, perSecond: 100);
        expect(
          await die(perSecond: 2),
          lessThanOrEqualTo(const Duration(seconds: 12)),
          reason: 'offset $offset',
        );
      }
    });

    /// One call after another, each failing [every] after the last, until
    /// one is refused: how many failed.
    Future<int> failuresUntilRefused(Duration every) async {
      answer = const ConnectionException('slow', isTimeout: true);
      for (var count = 0; count < 100; count++) {
        try {
          await charge().get(url);
        } on HttpBreakerException {
          return count;
        } on ConnectionException {
          Clock.travel(every);
        }
      }
      return 100;
    }

    test('dead right after successes, one caller: 12 s at most', () async {
      for (final timeout in [5, 10, 14]) {
        http.restore();
        fake = http.fake({
          '*': (ClientRequest _) => switch (answer) {
            final int status => Http.response('', status),
            final Object error => throw error,
          },
        });
        Clock.fake(DateTime.utc(2026, 12, 22, 12));
        answer = 200;
        for (var i = 0; i < 100; i++) {
          await charge().get(url);
        }
        // In the slot of the successes; the fifth is later than 12 s after
        // the first of them unless the calls fail faster.
        answer = 503;
        for (var i = 0; i < 4; i++) {
          await charge().get(url);
        }
        Clock.travel(Duration(seconds: timeout));
        expect(
          await failuresUntilRefused(Duration(seconds: timeout)),
          (12 / timeout).ceil(),
          reason: '$timeout s',
        );
      }
    });

    test('five in the window open it wherever the slots lie', () async {
      for (final every in [14.0, 14.9]) {
        for (final start in [0.0, 2.5, 5.9]) {
          http.restore();
          fake = http.fake({'*': (ClientRequest _) => throw answer});
          Clock.fake(
            DateTime.utc(
              2026,
              12,
              22,
              12,
            ).add(Duration(milliseconds: (start * 1000).round())),
          );
          expect(
            await failuresUntilRefused(
              Duration(milliseconds: (every * 1000).round()),
            ),
            5,
            reason: 'every $every s from $start s',
          );
        }
      }
    });

    test('failures from before a success are not in a row', () async {
      answer = 500;
      for (var i = 0; i < 4; i++) {
        await charge().get(url);
      }
      Clock.travel(const Duration(seconds: 6)); // A slot with failures only.
      await traffic(seconds: 12, perSecond: 10);
      answer = 500;
      for (var i = 0; i < 4; i++) {
        expect((await charge().get(url)).status, 500);
        Clock.travel(const Duration(seconds: 7));
      }
      expect((await charge().get(url)).status, 500); // The fifth in a row.
      await expectLater(
        charge().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('nor those before a success in the same slot', () async {
      Future<void> once(int status) async {
        answer = status;
        expect((await charge().get(url)).status, status);
      }

      for (var i = 0; i < 4; i++) {
        await once(500);
      }
      for (var i = 0; i < 100; i++) {
        await once(200);
      }
      Clock.travel(const Duration(seconds: 13));
      await once(500);
      Clock.travel(const Duration(seconds: 13));
      await once(500);
      await once(200); // Two in a row did not open it.
    });

    test('one window holds for a service: that of the first call', () async {
      PendingRequest poll() => http.request().breaker(
        service: 'payments',
        within: const Duration(minutes: 10),
      );
      answer = 500;
      await poll().get(url);
      for (var i = 0; i < 4; i++) {
        Clock.travel(const Duration(minutes: 2));
        expect((await charge().get(url)).status, 500);
      }
      await expectLater(
        charge().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('a clock set back counts from there', () async {
      await traffic(seconds: 12, perSecond: 10);
      await fail(4);
      Clock.travel(const Duration(hours: -1));
      expect(await failuresUntilRefused(const Duration(seconds: 1)), 5);
    });

    test('a rare call that fails: open at the fifth', () async {
      await traffic(seconds: 20);
      answer = 500;
      for (var i = 0; i < 5; i++) {
        Clock.travel(const Duration(seconds: 10));
        expect((await charge().get(url)).status, 500);
      }
      await expectLater(
        charge().get(url),
        refuses(const Duration(seconds: 30)),
      );
    });

    test('a short burst of failures does not open it', () async {
      // At the start of a slot, in its middle and at its end.
      for (final at in [0, 3, 5]) {
        Clock.fake(DateTime.utc(2026, 12, 22, 13, at));
        await traffic(seconds: 12 + at);
        answer = 500;
        for (var i = 0; i < 100; i++) {
          expect((await charge().get(url)).status, 500);
        }
      }
    });

    test('share decides how many may fail; 0 is the count alone', () async {
      Future<int> sentUntilRefused(double share) async {
        http.restore();
        fake = http.fake({
          '*': (ClientRequest _) => Http.response('', answer as int),
        });
        try {
          for (var i = 1; i <= 100; i++) {
            answer = i % 4 == 0 ? 500 : 200;
            await http.request().breaker(share: share).get(url);
          }
        } on HttpBreakerException {
          // Counted below.
        }
        return fake.recorded.length;
      }

      expect(await sentUntilRefused(0), 20);
      expect(await sentUntilRefused(0.25), 20);
      expect(await sentUntilRefused(0.26), 100);
    });

    test('4xx answers count as calls that worked', () async {
      await fail(5, how: 404);
      await fail(4);
      expect((await payments().get(url)).status, 500); // The fifth of ten.
      await expectLater(
        payments().get(url),
        refuses(const Duration(seconds: 30)),
      );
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
      await fail(3);
      final closed = <String>[];
      http.breakers.onChange = (service, state, _) => closed.add(service);
      for (var minute = 0; minute < 3; minute++) {
        Clock.travel(const Duration(seconds: 70));
        for (var i = 0; i < 1500; i++) {
          answer = i.isEven ? 200 : 500;
          await http.request().breaker().get('https://h$minute-$i.example/');
        }
      }
      expect(http.breakers.length, lessThanOrEqualTo(3000));
      expect(closed, isEmpty); // Not without the call that tries it.
      Clock.travel(const Duration(minutes: 5));
      for (var i = 0; i < 3000; i++) {
        await http.request().breaker().get('https://new$i.example/');
      }
      expect(closed, ['payments']);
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
    expect(() => request.breaker(share: -0.1), throwsArgumentError);
    expect(() => request.breaker(share: 1.1), throwsArgumentError);
    expect(() => request.breaker(share: double.nan), throwsArgumentError);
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

    test('an answer over the size limit counts by its status', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var calls = 0;
      server.listen((request) async {
        calls++;
        final declared = request.uri.path == '/declared';
        request.response
          ..statusCode = request.uri.query == 'ok' ? 200 : 503
          ..contentLength = declared ? 101 : -1
          ..add(Uint8List(101));
        await request.response.close().then<void>(
          (_) {},
          onError: (Object _) {},
        );
      });
      final real = HttpClientFactory();
      addTearDown(real.close);
      for (final path in ['declared', 'chunked']) {
        PendingRequest call() => real
            .request()
            .maxResponseSize(100)
            .breaker(service: path, failures: 1, share: 0);
        final to = 'http://127.0.0.1:${server.port}/$path';
        final tooLarge = throwsA(isA<ResponseTooLargeException>());
        calls = 0;
        await expectLater(call().get(to), tooLarge);
        await expectLater(
          call().get(to),
          throwsA(isA<HttpBreakerException>()),
          reason: path,
        );
        expect(calls, 1);
        // It answers again: the one try closes it, for two at once.
        Clock.travel(const Duration(seconds: 30));
        await expectLater(call().get('$to?ok'), tooLarge);
        await Future.wait([
          for (var i = 0; i < 2; i++)
            expectLater(call().get('$to?ok'), tooLarge),
        ]);
      }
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

  test('a download that has arrived takes no room of maxConcurrent, however '
      'long the disk takes', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var asked = 0;
    server.listen((request) async {
      asked++;
      request.response.add(Uint8List(10));
      await request.response.close();
    });
    final real = HttpClientFactory();
    addTearDown(real.close);
    PendingRequest call() => real
        .request()
        .breaker(service: 'cdn', maxConcurrent: 1)
        .timeout(const Duration(milliseconds: 200));
    final file = 'http://127.0.0.1:${server.port}/a.pdf';
    unawaited(
      call()
          .sink(_StuckDisk(), 'a.pdf')
          .get(file)
          .then<void>((_) {}, onError: (Object _) {}),
    );
    while (asked == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect((await call().get(file)).ok, isTrue);
  });

  group('a call cancelled', () {
    late ServerSocket server;
    late int asked;
    void Function()? onRequest;

    /// Hangs while [onRequest] is set, and answers 200 otherwise.
    setUp(() async {
      http.restore();
      asked = 0;
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) {
        socket.listen((_) {
          asked++;
          if (onRequest case final hangs?) {
            hangs();
          } else {
            socket.write('HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n');
          }
        }, onError: (Object _) {});
        unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      });
      addTearDown(server.close);
      addTearDown(http.close);
    });

    Future<ClientResponse> call() => payments(
      failures: 1,
      maxConcurrent: 1,
    ).get('http://127.0.0.1:${server.port}/');

    Future<void> cancelled({Duration after = Duration.zero}) async {
      final token = CancellationToken();
      onRequest = () {
        Clock.travel(after);
        token.cancel('the client left');
      };
      await expectLater(
        token.run(call),
        throwsA(isA<OperationCancelledException>()),
      );
      onRequest = null;
    }

    test('for another reason than its deadline counts neither way however '
        'long it ran, and gives its place back', () async {
      await cancelled(after: const Duration(minutes: 1));
      expect(asked, 1);
      expect((await call()).status, 200);
      expect(asked, 2);
    });

    test('leaves the try after the cool-down to the next call', () async {
      http.fake({
        '*': (ClientRequest _) => throw const ConnectionException('down'),
      });
      await expectLater(call(), throwsA(isA<ConnectionException>()));
      await expectLater(call(), throwsA(isA<HttpBreakerException>()));
      // Without `restore`, which forgets the breakers.
      http.divert('*', Uri.parse('http://127.0.0.1:${server.port}'));
      Clock.fake(Clock.now().add(const Duration(seconds: 30)));
      await cancelled();
      expect((await call()).status, 200);
      expect((await call()).status, 200);
      expect(asked, 3);
    });
  });
}
