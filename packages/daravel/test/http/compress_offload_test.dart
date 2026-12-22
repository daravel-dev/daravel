import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// CompressResponseMiddleware gzips a large body on a worker isolate
/// (`Concurrency.runBytes`) instead of on the event loop: 6 ms per MB that
/// every other request on the isolate waits for (#165).
void main() {
  Uint8List body(int length) {
    final text = StringBuffer();
    var i = 0;
    while (text.length < length) {
      text.write('{"id":${i++},"name":"item"},');
    }
    return utf8.encode(text.toString().substring(0, length));
  }

  Future<(Response, List<int>)> compress(
    CompressResponseMiddleware middleware,
    Uint8List bytes,
  ) async {
    final response = await middleware.handle(
      Request.fake(path: '/', headers: {'accept-encoding': 'gzip'}),
      (_) async => Response(
        headers: Headers({'content-type': 'application/json'}),
        body: BytesBody(bytes),
      ),
    );
    return (response, await response.bodyBytes());
  }

  test('a body of offloadAbove (1 MiB) or more is compressed on a worker, '
      'a smaller one here', () async {
    await Concurrency.fake((fake) async {
      final large = body(1 << 20);
      final (response, gzipped) = await compress(
        const CompressResponseMiddleware(),
        large,
      );
      expect(fake.ran, 1);
      expect(response.headers.first('content-encoding'), 'gzip');
      expect(gzip.decode(gzipped), large);

      final small = body((1 << 20) - 1);
      final (_, smallGzipped) = await compress(
        const CompressResponseMiddleware(),
        small,
      );
      expect(fake.ran, 1, reason: 'below offloadAbove');
      expect(gzip.decode(smallGzipped), small);

      await compress(
        const CompressResponseMiddleware(offloadAbove: null),
        large,
      );
      expect(fake.ran, 1, reason: 'offloadAbove: null keeps it here');
      await compress(
        const CompressResponseMiddleware(offloadAbove: 4096),
        body(4096),
      );
      expect(fake.ran, 2);
    });
  });

  test('on the real pool the body comes back whole, at the level asked, '
      'compressed on a worker isolate', () async {
    addTearDown(Concurrency.shutdown);
    // Where each task ran, through the real pool: a task the pool cannot
    // send (a closure that captures the request) would fail here, and
    // the middleware would compress in place without a word.
    final ranOn = <String?>[];
    addTearDown(() => CompressResponseMiddleware.debugOffload = null);
    CompressResponseMiddleware.debugOffload = (task) async {
      final [(gzipped, isolate)] = await Concurrency.run([
        () => (task(), Isolate.current.debugName),
      ]);
      ranOn.add(isolate);
      return gzipped;
    };
    final large = body(2 << 20);
    final (fast, fastBytes) = await compress(
      const CompressResponseMiddleware(level: 1),
      large,
    );
    final (_, smallBytes) = await compress(
      const CompressResponseMiddleware(level: 9),
      large,
    );
    expect(fast.headers.first('content-encoding'), 'gzip');
    expect(gzip.decode(fastBytes), large);
    expect(gzip.decode(smallBytes), large);
    expect(smallBytes.length, lessThan(fastBytes.length));
    expect(ranOn, ['daravel-compute', 'daravel-compute']);
    expect(Isolate.current.debugName, isNot('daravel-compute'));
  });

  /// Takes the pool's one worker until the function it returns is called,
  /// so a test decides when a worker is free, not the clock.
  Future<Future<void> Function()> holdTheWorker() async {
    final (workers, queue) = (Concurrency.maxWorkers, Concurrency.maxQueue);
    addTearDown(() async {
      Concurrency.maxWorkers = workers;
      Concurrency.maxQueue = queue;
      await Concurrency.shutdown();
    });
    Concurrency.maxWorkers = 1;
    final started = ReceivePort();
    final busy = Concurrency.run<void>([_holder(started.sendPort)]);
    final gate = await started.first as SendPort;
    return () async {
      gate.send(null);
      await busy;
    };
  }

  /// A 1 MiB answer sent as the application gave it.
  void expectSentAsIs(Response response, List<int> sent, Uint8List bytes) {
    expect(response.status, 200);
    expect(response.headers.first('content-encoding'), isNull);
    expect(sent, same(bytes));
  }

  test('a full queue (maxQueue) leaves the body uncompressed', () async {
    final release = await holdTheWorker();
    Concurrency.maxQueue = 0;
    final large = body(1 << 20);
    final (response, sent) = await compress(
      const CompressResponseMiddleware(),
      large,
    );
    expectSentAsIs(response, sent, large);
    await release();
  });

  test('workers busy for offloadWait leave the body uncompressed, and the '
      'task never runs', () async {
    final release = await holdTheWorker();
    final ran = ReceivePort();
    addTearDown(ran.close);
    final runs = <Object?>[];
    ran.listen(runs.add);
    addTearDown(() => CompressResponseMiddleware.debugOffload = null);
    // The hand-over of the middleware, with a task that says it ran.
    CompressResponseMiddleware.debugOffload = (task) =>
        Concurrency.runBytesWithin(
          _reporting(task, ran.sendPort),
          const Duration(milliseconds: 1),
        );
    final large = body(1 << 20);
    final (response, sent) = await compress(
      const CompressResponseMiddleware(),
      large,
    );
    expectSentAsIs(response, sent, large);
    await release();
    // The one worker runs tasks in turn: had the pool kept the first one,
    // it would have run, and reported, before this one.
    await Concurrency.runBytesWithin(
      _reporting(() => Uint8List(1), ran.sendPort),
      const Duration(minutes: 1),
    );
    while (runs.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(runs, [1], reason: 'only the task after it ran');

    CompressResponseMiddleware.debugOffload = null;
    final (after, gzipped) = await compress(
      const CompressResponseMiddleware(),
      large,
    );
    expect(after.headers.first('content-encoding'), 'gzip');
    expect(gzip.decode(gzipped), large);
  });

  test('/metrics counts the bodies left uncompressed, by reason', () async {
    final large = utf8.decode(body(1 << 20));
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'METRICS_ENABLED': 'true',
        })
        .withRouting(
          web: (router) {
            router.get('/wait', (_) => Response.text(large)).middleware(const [
              CompressResponseMiddleware(offloadWait: Duration.zero),
            ]);
            router.get('/queue', (_) => Response.text(large)).middleware(const [
              CompressResponseMiddleware(),
            ]);
            router.get('/tagged', (_) => Response.text(large)).middleware(
              const [CompressResponseMiddleware(), 'cache.headers:etag'],
            );
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<Response> get(
      String path, {
      String method = 'GET',
      String? ifNoneMatch,
    }) => app.handle(
      Request.fake(
        method: method,
        path: path,
        headers: {'accept-encoding': 'gzip', 'if-none-match': ?ifNoneMatch},
      ),
    );
    Future<List<String>> counted() async => [
      for (final line in const LineSplitter().convert(
        await (await get('/metrics')).bodyText(),
      ))
        if (line.startsWith('http_responses_uncompressed_total')) line,
    ];

    final release = await holdTheWorker();
    expect(await counted(), isEmpty);
    await get('/wait');
    await get('/wait');
    Concurrency.maxQueue = 0;
    await get('/queue');
    final expected = [
      'http_responses_uncompressed_total{reason="queue_full"} 1',
      'http_responses_uncompressed_total{reason="wait"} 2',
    ];
    expect(await counted(), expected);

    // No body is sent to a HEAD, nor with a 304.
    final head = await get('/queue', method: 'HEAD');
    expect(head.headers.first('content-encoding'), isNull);
    expect(await counted(), expected);
    // The tag of the body sent as it is, strong, is revalidated all the
    // same: the 304 says W/"x", which names "x" too (RFC 9111 §4.3.4).
    final tagged = await get('/tagged');
    final strong = tagged.headers.first('etag')!;
    expect(strong, startsWith('"'));
    final notModified = await get('/tagged', ifNoneMatch: strong);
    expect(notModified.status, 304);
    expect(notModified.headers.first('etag'), 'W/$strong');
    expect(notModified.headers.first('vary'), 'Accept-Encoding');
    expected[0] = 'http_responses_uncompressed_total{reason="queue_full"} 2';
    expect(await counted(), expected);
    await release();

    final compressed = await get('/queue');
    expect(compressed.headers.first('content-encoding'), 'gzip');
    expect(await counted(), expected);
  });

  test('an uncompressed answer keeps its strong ETag and length, and varies '
      'by Accept-Encoding', () async {
    final release = await holdTheWorker();
    final large = body(1 << 20);
    Future<Response> send(Map<String, String> headers) =>
        const CompressResponseMiddleware(offloadWait: Duration.zero).handle(
          Request.fake(path: '/', headers: {'accept-encoding': 'gzip'}),
          (_) async => Response(
            headers: Headers({'content-type': 'text/plain', ...headers}),
            body: BytesBody(large),
          ),
        );
    final response = await send({
      'etag': '"a"',
      'content-length': '${large.length}',
    });
    expect(response.headers.first('etag'), '"a"');
    expect(response.headers.first('content-length'), '${large.length}');
    expect(response.headers.first('vary'), 'Accept-Encoding');
    expect(
      (await send({'vary': 'Origin'})).headers.first('vary'),
      'Origin, Accept-Encoding',
    );
    expect(
      (await send({'vary': 'accept-encoding'})).headers.first('vary'),
      'accept-encoding',
    );
    await release();
  });

  test('the wait: offloadWait, else HTTP_COMPRESS_OFFLOAD_WAIT, else 2 s; '
      'a worker that comes free in time compresses', () async {
    final release = await holdTheWorker();
    final large = body(1 << 20);

    /// The wait the pool was given: its timer is caught, and fired by hand.
    Future<Duration> waitOf(
      CompressResponseMiddleware middleware, [
      Map<String, String>? env,
    ]) async {
      final timers = <(Duration, void Function())>[];
      final container = Container();
      if (env != null) {
        container.instance<Env>(Env.fromMap(env));
      }
      final answer = container.runBound(
        () => runZoned(
          () => compress(middleware, large),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              timers.add((duration, callback));
              return parent.createTimer(zone, const Duration(days: 1), () {});
            },
          ),
        ),
      );
      while (timers.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final (duration, fire) = timers.single;
      fire();
      final (response, sent) = await answer;
      expectSentAsIs(response, sent, large);
      return duration;
    }

    const plain = CompressResponseMiddleware();
    expect(await waitOf(plain), const Duration(seconds: 2));
    expect(await waitOf(plain, const {}), const Duration(seconds: 2));
    const env = {'HTTP_COMPRESS_OFFLOAD_WAIT': '750ms'};
    expect(await waitOf(plain, env), const Duration(milliseconds: 750));
    expect(
      await waitOf(
        const CompressResponseMiddleware(offloadWait: Duration(seconds: 9)),
        env,
      ),
      const Duration(seconds: 9),
    );

    final waiting = compress(
      const CompressResponseMiddleware(offloadWait: Duration(minutes: 1)),
      large,
    );
    await release();
    final (response, gzipped) = await waiting;
    expect(response.headers.first('content-encoding'), 'gzip');
    expect(gzip.decode(gzipped), large);
  });

  test('a request cancelled while its body waits fails with the '
      'cancellation at once', () async {
    final release = await holdTheWorker();
    final token = CancellationToken();
    final answer = token.run(
      () => compress(
        const CompressResponseMiddleware(offloadWait: Duration(hours: 1)),
        body(1 << 20),
      ),
    );
    final failed = expectLater(
      answer,
      throwsA(isA<OperationCancelledException>()),
    );
    await pumpEventQueue();
    token.cancel('client gone');
    await failed;
    await release();
  });

  test('no wait (zero or less) with every worker busy: sent at once, with '
      'no place of maxQueue taken', () async {
    final release = await holdTheWorker();
    Concurrency.maxQueue = 1;
    final large = body(1 << 20);
    for (final wait in [Duration.zero, const Duration(seconds: -1)]) {
      final (response, sent) = await compress(
        CompressResponseMiddleware(offloadWait: wait),
        large,
      );
      expectSentAsIs(response, sent, large);
    }
    final queued = Concurrency.run<int>([() => 1]);
    await release();
    expect(await queued, [1]);
  });

  test('no wait on a pool without workers starts one', () async {
    await Concurrency.shutdown();
    addTearDown(Concurrency.shutdown);
    final large = body(1 << 20);
    final (response, gzipped) = await compress(
      const CompressResponseMiddleware(offloadWait: Duration.zero),
      large,
    );
    expect(response.headers.first('content-encoding'), 'gzip');
    expect(gzip.decode(gzipped), large);
  });

  test('a setting that cannot be read is an error, not a pool that '
      'failed', () async {
    final container = Container()
      ..instance<Env>(
        Env.fromMap(const {'HTTP_COMPRESS_OFFLOAD_WAIT': 'soon'}),
      );
    await expectLater(
      container.runBound(
        () => compress(const CompressResponseMiddleware(), body(1 << 20)),
      ),
      throwsA(isA<EnvException>()),
    );
  });

  group('Vary', () {
    Future<List<String>> varyOf(List<String> lines, {int size = 2048}) async {
      final response = await const CompressResponseMiddleware().handle(
        Request.fake(path: '/', headers: {'accept-encoding': 'gzip'}),
        (_) async => Response(
          headers: Headers({'content-type': 'text/plain', 'vary': lines}),
          body: BytesBody(body(size)),
        ),
      );
      return response.headers.all('vary');
    }

    test('every line is kept: a shared cache must not mix users', () async {
      expect(await varyOf(['Origin', 'Cookie']), [
        'Origin, Cookie, Accept-Encoding',
      ]);
      expect(await varyOf(['Origin', 'Accept-Encoding', 'Cookie']), [
        'Origin, Accept-Encoding, Cookie',
      ]);
    });

    test('* covers everything, and names are compared whole', () async {
      expect(await varyOf(['*']), ['*']);
      expect(await varyOf(['X-Accept-Encoding']), [
        'X-Accept-Encoding, Accept-Encoding',
      ]);
      expect(await varyOf(['accept-encoding']), ['accept-encoding']);
    });

    test('on a body sent as it is too', () async {
      final release = await holdTheWorker();
      Concurrency.maxQueue = 0;
      expect(await varyOf(['Origin', 'Cookie'], size: 1 << 20), [
        'Origin, Cookie, Accept-Encoding',
      ]);
      await release();
    });
  });

  test('a compressed answer keeps the exception it was rendered '
      'from', () async {
    final error = StateError('boom');
    final response = await const CompressResponseMiddleware().handle(
      Request.fake(path: '/', headers: {'accept-encoding': 'gzip'}),
      (_) async => Response(
        status: 500,
        headers: Headers({'content-type': 'application/json'}),
        body: BytesBody(body(2048)),
      ).withException(error),
    );
    expect(response.headers.first('content-encoding'), 'gzip');
    expect(response.exception, same(error));
  });

  test('a wait that is no duration stops the boot', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_COMPRESS_OFFLOAD_WAIT': 'soon',
        })
        .create();
    addTearDown(app.shutdown);
    await expectLater(
      app.boot(),
      throwsA(
        isA<EnvException>().having(
          (e) => e.message,
          'message',
          contains('HTTP_COMPRESS_OFFLOAD_WAIT'),
        ),
      ),
    );
  });

  test('a pool that fails the task (shut down, a worker that died) leaves '
      'it to be compressed here instead of failing the response', () async {
    addTearDown(() => CompressResponseMiddleware.debugOffload = null);
    for (final failure in [
      StateError('The compute pool was shut down.'),
      StateError('The worker exited at start.'),
      RemoteError('worker died', ''),
    ]) {
      var handedOver = 0;
      CompressResponseMiddleware.debugOffload = (task) {
        handedOver++;
        throw failure;
      };
      final large = body(1 << 20);
      final (response, gzipped) = await compress(
        const CompressResponseMiddleware(),
        large,
      );
      expect(handedOver, 1, reason: '$failure');
      expect(response.status, 200, reason: '$failure');
      expect(response.headers.first('content-encoding'), 'gzip');
      expect(gzip.decode(gzipped), large, reason: '$failure');
    }
  });

  test('a cancelled request is not compressed here instead: the '
      'cancellation reaches the caller', () async {
    addTearDown(() => CompressResponseMiddleware.debugOffload = null);
    var handedOver = 0;
    CompressResponseMiddleware.debugOffload = (task) {
      handedOver++;
      throw OperationCancelledException('client gone');
    };
    await expectLater(
      compress(const CompressResponseMiddleware(), body(1 << 20)),
      throwsA(isA<OperationCancelledException>()),
    );
    expect(handedOver, 1);
  });

  test('a request whose token is cancelled before the pool takes the '
      'task fails with the cancellation, on the real pool', () async {
    final token = CancellationToken()..cancel('client gone');
    await expectLater(
      token.run(
        () => compress(const CompressResponseMiddleware(), body(1 << 20)),
      ),
      throwsA(isA<OperationCancelledException>()),
    );
  });
}

/// A task that holds its worker until it is sent a message on the port it
/// sends to [started]. Built here, so it captures nothing of a test.
Future<void> Function() _holder(SendPort started) => () async {
  final gate = ReceivePort();
  started.send(gate.sendPort);
  await gate.first;
};

/// [task], reporting the length of its result to [ran] when it runs.
Uint8List Function() _reporting(Uint8List Function() task, SendPort ran) => () {
  final result = task();
  ran.send(result.length);
  return result;
};
