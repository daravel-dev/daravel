import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A faked answer keeps to the timeout, the cancel and the size limit of its
/// request, as one from the network does: a test of a slow or a large answer
/// would otherwise wait for ever, or pass where production fails.
void main() {
  late HttpClientFactory http;
  late StreamController<List<int>> body;
  late bool left;

  setUp(() {
    http = HttpClientFactory();
    left = false;
    body = StreamController<List<int>>(onCancel: () => left = true)..add([1]);
    addTearDown(() => unawaited(body.close()));
    http.fake({
      'https://h.test/slow': (ClientRequest _) => Http.response(body.stream),
      '*': Http.response('éé'),
    });
  });

  const slow = 'https://h.test/slow';
  const short = Duration(milliseconds: 50);
  final timedOut = throwsA(
    isA<ConnectionException>().having((e) => e.isTimeout, 'timeout', isTrue),
  );
  Future<T> soon<T>(Future<T> call) => call.timeout(const Duration(seconds: 5));

  test('a streamed answer that does not end is timed out', () async {
    await expectLater(soon(http.request().timeout(short).get(slow)), timedOut);
    expect(left, isTrue, reason: 'nobody listens to it any more');
  });

  test('one that somebody listens to already fails once', () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      body.stream.listen((_) {});
      await expectLater(
        soon(http.request().timeout(short).get(slow)),
        throwsStateError,
      );
      await Future<void>.delayed(short * 3);
    }, (error, _) => uncaught.add(error));
    expect(uncaught, isEmpty);
  });

  test('and leaves no file of a download', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_fake');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.bin');
    await expectLater(
      soon(http.request().timeout(short).sinkToFile(file).get(slow)),
      timedOut,
    );
    expect(dir.listSync(), isEmpty);
  });

  test('an error of the disk is its own, and no reason to ask again', () async {
    final fake = http.fake({'*': Http.response('receipt')});
    await expectLater(
      http.request().retry(3).sink(_DownDisk(), 'a').post('https://h.test/'),
      throwsA(same(_DownDisk.error)),
    );
    expect(fake.recorded, hasLength(1));
  });

  test('a cancel ends the wait for it', () async {
    final token = CancellationToken();
    final call = expectLater(
      soon(token.run(() => http.request().get(slow))),
      throwsA(isA<OperationCancelledException>()),
    );
    await pumpEventQueue();
    token.cancel();
    await call;
    expect(left, isTrue);
  });

  test('an attachment that does not end is timed out', () async {
    await expectLater(
      soon(
        http
            .request()
            .timeout(short)
            .attach('f', body.stream, filename: 'f.bin')
            .post('https://h.test/upload'),
      ),
      timedOut,
    );
  });

  test('nor is it read any further then', () async {
    await expectLater(
      soon(
        http
            .request()
            .timeout(short)
            .attach('f', body.stream, filename: 'f.bin')
            .post('https://h.test/upload'),
      ),
      timedOut,
    );
    body.add([2]);
    await pumpEventQueue();
    expect(left, isTrue);
  });

  test('time that is up before an attachment is read is a timeout', () async {
    await expectLater(
      http
          .request()
          .timeout(Duration.zero)
          .attach('f', 'text', filename: 'f.txt')
          .post('https://h.test/upload'),
      timedOut,
    );
  });

  test('time that is up before anything was asked reaches no stub, and is no '
      'failure of the service', () async {
    final fake = http.fake({'*': Http.response('ok')});
    PendingRequest late() =>
        http.request().timeout(Duration.zero).breaker(failures: 1, share: 0);
    final unsent = throwsA(
      isA<ConnectionException>()
          .having((e) => e.isTimeout, 'timeout', isTrue)
          .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isFalse),
    );
    for (var i = 0; i < 2; i++) {
      await expectLater(
        late().attach('f', 'text', filename: 'f.txt').post('https://h.test/a'),
        unsent,
      );
    }
    await expectLater(
      http.request().timeout(Duration.zero).get('https://i.test/b'),
      unsent,
    );
    expect(fake.recorded, isEmpty);
  });

  test('a stub that takes too long, or cancels, gives no answer', () async {
    final token = CancellationToken();
    http = HttpClientFactory();
    http.fake({
      'https://h.test/late': (ClientRequest _) {
        sleep(const Duration(milliseconds: 80));
        return Http.response('ok');
      },
      'https://h.test/cancels': (ClientRequest _) {
        token.cancel();
        return Http.response('ok');
      },
    });
    await expectLater(
      http.request().timeout(short).get('https://h.test/late'),
      timedOut,
    );
    await expectLater(
      token.run(() => http.request().get('https://h.test/cancels')),
      throwsA(isA<OperationCancelledException>()),
    );
  });

  test('an answer that is no stream is measured in bytes', () async {
    const url = 'https://h.test/text';
    await expectLater(
      http.request().maxResponseSize(3).get(url),
      throwsA(isA<ResponseTooLargeException>()),
    );
    expect((await http.request().maxResponseSize(4).get(url)).ok, isTrue);
  });
}

/// A disk whose own service is down: it fails as an S3 client does.
final class _DownDisk implements Disk {
  static const ConnectionException error = ConnectionException(
    'The bucket cannot be reached.',
  );

  @override
  Future<void> putStream(String path, Stream<List<int>> contents) async {
    await contents.drain<void>();
    throw error;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
