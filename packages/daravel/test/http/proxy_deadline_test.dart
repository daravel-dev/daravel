import 'dart:async';
import 'dart:io' hide HttpException;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The connection to the upstream opens just as the time is up: nothing is
/// sent on it any more, and no error is left without anybody to take it.
void main() {
  // ignore: close_sinks (a fake; the tests count its calls)
  late _Outgoing outgoing;
  late UpstreamProxy proxy;
  late List<Object> uncaught;

  setUp(() {
    outgoing = _Outgoing();
    uncaught = [];
    proxy = UpstreamProxy(
      Uri.parse('http://legacy.test'),
      client: _Client(outgoing),
      timeout: Duration.zero,
    );
  });

  Future<void> guarded(Future<void> Function() body) {
    final done = Completer<void>();
    runZonedGuarded(() async {
      try {
        await body();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        done.complete();
      } on Object catch (error, stackTrace) {
        done.completeError(error, stackTrace);
      }
    }, (error, _) => uncaught.add(error));
    return done.future;
  }

  test('forward answers 504', () async {
    await guarded(
      () => expectLater(
        proxy.forward(Request.fake(path: '/x')),
        throwsA(isA<HttpException>().having((e) => e.status, 'status', 504)),
      ),
    );
    expect(outgoing.aborted, isTrue);
    expect(outgoing.closed, 0);
    expect(uncaught, isEmpty);
  });

  test('nor is anything sent when the time runs out just before', () async {
    proxy = UpstreamProxy(
      Uri.parse('http://legacy.test'),
      client: _Client(outgoing),
      timeout: const Duration(milliseconds: 200),
    );
    // Other work holds the isolate before what is scheduled next.
    await runZoned(
      () => expectLater(
        proxy.forward(Request.fake(path: '/x')),
        throwsA(isA<HttpException>().having((e) => e.status, 'status', 504)),
      ),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, wait, run) =>
            parent.createTimer(zone, wait, () {
              if (wait == Duration.zero) {
                sleep(const Duration(milliseconds: 300));
              }
              run();
            }),
      ),
    );
    expect(outgoing.closed, 0);
  });

  test('shadow has nothing to compare', () async {
    await guarded(() async {
      final answer = await proxy.shadow(Request.fake(path: '/x'), maxBytes: 9);
      expect(answer, isNull);
    });
    expect(outgoing.aborted, isTrue);
    expect(outgoing.closed, 0);
    expect(uncaught, isEmpty);
  });
}

final class _Client implements HttpClient {
  _Client(this.outgoing);

  final _Outgoing outgoing;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => outgoing;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Outgoing implements HttpClientRequest {
  int closed = 0;
  bool aborted = false;

  @override
  final HttpHeaders headers = _NoHeaders();

  @override
  Future<HttpClientResponse> close() async {
    closed++;
    throw const SocketException('The request was aborted.');
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _NoHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
