import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A disk that takes the whole file and never ends writing it.
final class _StuckDisk implements Disk {
  bool complete = false;

  @override
  Future<void> putStream(String path, Stream<List<int>> contents) async {
    await contents.drain<void>();
    complete = true;
    await Completer<void>().future;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An `Http` request of work that is cancelled (#845): it stops in every
/// phase, closes its connection, is not tried again, and leaves nothing on
/// the token.
void main() {
  late Application app;
  late Directory temp;
  late ServerSocket server;
  late List<Socket> sockets;

  /// The bytes each connection received, and whether it was closed.
  late List<int> received;
  late List<bool> closed;

  /// What the server sends once it has a request; it never ends.
  late String answer;

  /// Called before that.
  void Function()? onRequest;

  const soon = Duration(seconds: 2);

  Future<void> waitFor(bool Function() condition) async {
    final watch = Stopwatch()..start();
    while (!condition()) {
      if (watch.elapsed > soon) {
        fail('not within $soon');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('daravel_845_');
    sockets = [];
    received = [];
    closed = [];
    answer = '';
    onRequest = null;
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      final i = sockets.length;
      sockets.add(socket);
      received.add(0);
      closed.add(false);
      unawaited(socket.done.catchError((Object _) {}));
      socket.listen(
        (bytes) {
          onRequest?.call();
          if (answer.isNotEmpty) {
            socket.write(answer);
          }
          received[i] += bytes.length;
        },
        onDone: () => closed[i] = true,
        onError: (Object _) => closed[i] = true,
      );
    });
    app = Application.configure(basePath: temp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
          'HTTP_CANCEL_ON_TIMEOUT': 'enforce',
        })
        .withLogLevel(LogLevel.emergency)
        .withJobs([JobDefinition('calls', (_) => const _Calls())])
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
                .get('/call', (_) => Http.get(_url))
                .timeout(const Duration(milliseconds: 200));
            router
                .get('/breaker', (_) => _guarded())
                .timeout(const Duration(milliseconds: 200));
          },
        )
        .create();
    await app.boot();
    _url = 'http://127.0.0.1:${server.port}/';
  });
  tearDown(() async {
    await app.shutdown();
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
    temp.deleteSync(recursive: true);
  });

  final cancelled = throwsA(
    isA<OperationCancelledException>().having((e) => e.reason, 'reason', 'x'),
  );

  /// Runs [send], cancels it once [when] holds and [after] has passed, and
  /// expects it to end then.
  Future<void> cancelWhen(
    bool Function() when,
    Future<Object?> Function() send, {
    Duration after = Duration.zero,
  }) => app.run(() async {
    final token = CancellationToken();
    final sending = expectLater(token.run(send), cancelled);
    await waitFor(when);
    await Future<void>.delayed(after);
    token.cancel('x');
    await sending.timeout(soon);
    expect(token.listenerCount, 0);
  });

  test('stops while it waits for the response', () async {
    await cancelWhen(() => received.any((n) => n > 0), () => Http.get(_url));
    await waitFor(() => closed.single);
  });

  test('stops while it reads the body', () async {
    answer = 'HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\npart';
    await cancelWhen(
      () => received.any((n) => n > 0),
      () => Http.get(_url),
      // The head and the first part have come by then.
      after: const Duration(milliseconds: 100),
    );
    await waitFor(() => closed.single);
  });

  test('stops while it streams the body to a file, and keeps no part of '
      'it', () async {
    answer = 'HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\npart';
    final file = File('${temp.path}/out.bin');
    await cancelWhen(
      () => temp.listSync().isNotEmpty,
      () => Http.sinkToFile(file).get(_url),
    );
    await waitFor(() => closed.single);
    expect(temp.listSync(), isEmpty);
  });

  test('stops while a disk that has the whole body does not end', () async {
    answer = 'HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\npart';
    final disk = _StuckDisk();
    await cancelWhen(
      () => disk.complete,
      () => Http.sink(disk, 'out.bin').get(_url),
      after: const Duration(milliseconds: 50),
    );
  });

  test('stops while it sends an attachment', () async {
    final sending = StreamController<List<int>>();
    addTearDown(sending.close);
    sending.add([1, 2, 3]);
    await cancelWhen(
      () => received.any((n) => n > 0),
      () => Http.attach('file', sending.stream, filename: 'a.bin').post(_url),
    );
    await waitFor(() => closed.single);
  });

  test('stops while it waits for a connection, and sends nothing on the one '
      'it gets', () async {
    await app.run(() async {
      App.make<HttpClientFactory>().maxConnectionsPerHost = 1;
      final first = Http.get(_url)
          .then<Object?>((r) => r, onError: (Object e) => e);
      await waitFor(() => received.any((n) => n > 0));
      final token = CancellationToken();
      final second = expectLater(token.run(() => Http.get(_url)), cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      token.cancel('x');
      await second.timeout(soon);
      final before = received.single;
      sockets.single.write('HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n');
      await first;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(received.first, before);
      expect(received.skip(1), everyElement(0));
      expect(token.listenerCount, 0);
      // Nor does it keep that connection from the next request.
      answer = 'HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok';
      expect((await Http.get(_url).timeout(soon)).body, 'ok');
    });
  });

  for (final own in [true, false]) {
    test('${own ? 'past its own timeout' : 'cancelled'} after a redirect, it '
        'closes the connection it waits on, and none of another '
        'call', () async {
      // Answers `/moved` with a redirect to [server], `/slow` once told.
      final slow = Completer<void>();
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      var slowCalls = 0;
      origin.listen((r) async {
        if (r.uri.path == '/moved') {
          r.response
            ..statusCode = 302
            ..headers.set('location', _url);
        } else {
          slowCalls++;
          await slow.future;
          r.response.write('slow');
        }
        await r.response.close();
      });
      final from = 'http://127.0.0.1:${origin.port}';
      await app.run(() async {
        App.make<HttpClientFactory>().maxConnectionsPerHost = 1;
        final token = CancellationToken();
        final moved = expectLater(
          token.run(
            () =>
                Http.timeout(Duration(milliseconds: own ? 500 : 30000))
                    .get('$from/moved'),
          ),
          own ? throwsA(isA<ConnectionException>()) : cancelled,
        );
        await waitFor(() => received.any((n) => n > 0));
        // Takes the connection that the redirect came on.
        final other = Http.get('$from/slow')
            .then<Object?>((r) => r.body, onError: (Object e) => e);
        await waitFor(() => slowCalls == 1);
        if (!own) {
          token.cancel('x');
        }
        await moved.timeout(soon);
        await waitFor(() => closed.single);
        slow.complete();
        expect(await other.timeout(soon), 'slow');
        // The only place of that host is free again.
        answer = 'HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok';
        expect((await Http.get(_url).timeout(soon)).body, 'ok');
      });
    });
  }

  for (final (what, send) in [
    ('a GET', () => Http.get(_url)),
    // More than dart:io holds back until the request is closed.
    ('a large body', () => Http.post(_url, body: 'x' * 65536)),
  ]) {
    test('sends nothing of $what when the time is up just as the connection '
        'opens', () async {
      final token = CancellationToken()
        ..expireIn(const Duration(minutes: 1), 'x');
      final uncaught = <Object>[];
      app.container.instance<HttpClientFactory>(
        HttpClientFactory(
          clientFactory: () =>
              HttpClient()
                ..connectionFactory = (uri, _, _) async {
                  final task = await Socket.startConnect(uri.host, uri.port);
                  return ConnectionTask.fromSocket(
                    // Past before a timer fires.
                    task.socket.whenComplete(
                      () => token.expireIn(Duration.zero, 'x'),
                    ),
                    task.cancel,
                  );
                },
        ),
      );
      final outcome = Completer<Object?>();
      runZonedGuarded(
        () => unawaited(
          app
              .run(() => token.run(send))
              .then<void>(outcome.complete, onError: outcome.complete),
        ),
        (error, _) => uncaught.add(error),
      );
      expect(
        await outcome.future.timeout(soon),
        isA<OperationCancelledException>(),
      );
      await waitFor(() => closed.isNotEmpty && closed.single);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received, [0]);
      expect(uncaught, isEmpty);
    });
  }

  test('left running by work that ended, it stops at the time of that work, '
      'says so and is not tried again', () async {
    await app.run(() async {
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 300), 'x');
      final left = token.run(
        () => Http.breaker(service: 'left', failures: 1).retry(3).get(_url),
      );
      final ended = expectLater(
        left,
        throwsA(
          isA<OperationCancelledException>().having(
            (e) => e.message,
            'message',
            contains('the time of the work that sent it was up'),
          ),
        ),
      );
      await waitFor(() => received.any((n) => n > 0));
      token.disarm(); // The work has ended in time.
      await ended.timeout(soon);
      await waitFor(() => closed.single);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(sockets, hasLength(1));
      expect(token.listenerCount, 0);
      // It tells nothing about the service.
      answer = 'HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok';
      final next = await Http.breaker(service: 'left', failures: 1).get(_url);
      expect(next.body, 'ok');
    });
  });

  test('stops when the time of its work is up, before anybody cancels '
      'it', () async {
    await app.run(() async {
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 100), 'x');
      await expectLater(
        token.run(() => Http.get(_url)).timeout(soon),
        cancelled,
      );
      await waitFor(() => closed.single);
      expect(token.listenerCount, 0);
    });
  });

  test('keeps its own timeout, which leaves nothing on the token', () async {
    for (final head in ['', 'HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n']) {
      answer = head;
      await app.run(() async {
        final token = CancellationToken()
          ..expireIn(const Duration(minutes: 1), 'x');
        await expectLater(
          token.run(
            () => Http.timeout(const Duration(milliseconds: 100)).get(_url),
          ),
          throwsA(
            isA<ConnectionException>().having(
              (e) => e.isTimeout,
              'isTimeout',
              isTrue,
            ),
          ),
        );
        expect(token.listenerCount, 0);
      });
    }
  });

  test('closes the connection when the time is up just as the answer '
      'comes', () async {
    answer = 'HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n';
    await app.run(() async {
      final token = CancellationToken()
        ..expireIn(const Duration(minutes: 1), 'x');
      // Past before this isolate sees the answer, or a timer fires.
      onRequest = () => token.expireIn(Duration.zero, 'x');
      await expectLater(
        token.run(() => Http.get(_url)).timeout(soon),
        cancelled,
      );
      await waitFor(() => closed.isNotEmpty && closed.single);
    });
  });

  test('is not tried again, and stops in the wait between two tries', () async {
    answer = 'HTTP/1.1 500 Oops\r\ncontent-length: 0\r\n\r\n';
    await cancelWhen(
      () => received.any((n) => n > 0),
      () => Http.retry(3, delay: const Duration(minutes: 1)).get(_url),
      after: const Duration(milliseconds: 100),
    );
    final once = received.single;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(received, [once]);

    // On the connection kept from before.
    answer = '';
    await cancelWhen(
      () => received.single > once,
      () => Http.retry(3).get(_url),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(received, hasLength(1));
  });

  test('is not sent by work cancelled before, faked or not', () async {
    final token = CancellationToken()..cancel('x');
    await app.run(() async {
      await expectLater(token.run(() => Http.get(_url)), cancelled);
      final fake = Http.fake();
      await expectLater(token.run(() => Http.get(_url)), cancelled);
      fake.assertNothingSent();
    });
    expect(sockets, isEmpty);
  });

  test('that ended leaves nothing on the token, and one kept from the '
      'cancel ends as usual', () async {
    answer = 'HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok';
    await app.run(() async {
      final token = CancellationToken();
      await token.run(() async {
        expect((await Http.get(_url)).body, 'ok');
        expect(token.listenerCount, 0);
        final file = File('${temp.path}/out.bin');
        await Http.sinkToFile(file).get(_url);
        expect(token.listenerCount, 0);
        token.cancel('x');
        final kept = await CancellationToken.uncancellable(
          () => Http.get(_url),
        );
        expect(kept.body, 'ok');
      });
    });
  });

  // `Http.breaker` with a service that hangs until the deadline of the work,
  // by the time the call had: Clock, which the breaker reads, moves on.
  for (final work in ['request', 'job']) {
    for (final (ran, counts) in [
      (const Duration(milliseconds: 9999), false),
      (const Duration(seconds: 10), true),
    ]) {
      test('a call that the deadline of its $work cut off after $ran '
          '${counts ? 'is a failure' : 'counts neither way'} for the '
          'breaker', () async {
        Clock.fake(DateTime.utc(2026, 12, 22, 12));
        addTearDown(Clock.restore);
        onRequest = () => Clock.travel(ran);
        if (work == 'request') {
          final answer = await app.handle(Request.fake(path: '/breaker'));
          expect(answer.status, 503);
        } else {
          await app.run(() async {
            _breaker = true;
            addTearDown(() => _breaker = false);
            await Queue.push(const _Calls());
          });
        }
        await waitFor(() => closed.isNotEmpty && closed.single);
        onRequest = null;
        answer = 'HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n';
        await app.run(() async {
          await expectLater(
            _guarded(),
            counts ? throwsA(isA<HttpBreakerException>()) : completes,
          );
        });
        expect(sockets, hasLength(counts ? 1 : 2));
      });
    }
  }

  test('of a request past its timeout is stopped with enforce', () async {
    final watch = Stopwatch()..start();
    expect((await app.handle(Request.fake(path: '/call'))).status, 503);
    await waitFor(() => closed.isNotEmpty && closed.single);
    expect(watch.elapsed, lessThan(soon));
    final metrics = app.container.make<AppMetrics>();
    await waitFor(() => metrics.overrun.count(const {'mode': 'enforce'}) == 1);
    expect(
      metrics.timeouts.value({'mode': 'enforce', 'waiting_on': 'http'}),
      1,
    );
  });

  test('of a job past its timeout is stopped, and the job has timed '
      'out', () async {
    await app.run(() async {
      final failed = <JobFailed>[];
      Event.listen<JobFailed>(failed.add);
      await Queue.push(const _Calls());
      expect(failed.single.error, isA<TimeoutExceededException>());
      await waitFor(() => closed.isNotEmpty && closed.single);
    });
  });
}

late String _url;

/// Whether [_Calls] calls through the breaker.
bool _breaker = false;

Future<ClientResponse> _guarded() =>
    Http.breaker(service: 'slow', failures: 1).get(_url);

final class _Calls extends Job {
  const _Calls();

  @override
  String get jobName => 'calls';

  @override
  Duration get timeout => const Duration(milliseconds: 200);

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async =>
      _breaker ? _guarded() : Http.get(_url);
}
