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

  test('a pool that refuses the task (maxQueue) leaves it to be compressed '
      'here', () async {
    final (workers, queue) = (Concurrency.maxWorkers, Concurrency.maxQueue);
    addTearDown(() async {
      Concurrency.maxWorkers = workers;
      Concurrency.maxQueue = queue;
      await Concurrency.shutdown();
    });
    Concurrency.maxWorkers = 1;
    Concurrency.maxQueue = 0;
    // The busy task says when it holds the one worker.
    final started = ReceivePort();
    final holding = started.sendPort;
    final busy = Concurrency.run<void>([
      () {
        holding.send(null);
        sleep(const Duration(seconds: 2));
      },
    ]);
    await started.first;
    await expectLater(
      Concurrency.run<int>([() => 1]),
      throwsA(isA<StateError>()),
      reason: 'the one worker is busy and nothing may wait',
    );
    final large = body(1 << 20);
    final (response, gzipped) = await compress(
      const CompressResponseMiddleware(),
      large,
    );
    expect(response.headers.first('content-encoding'), 'gzip');
    expect(gzip.decode(gzipped), large);
    await busy;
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
