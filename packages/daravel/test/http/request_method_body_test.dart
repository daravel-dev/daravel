import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

import 'support/raw_exchange.dart';
import 'support/write_outcome_app.dart';
import 'support/write_outcome_process.dart';

/// The method of a request decides whether its response has a body the
/// way the socket decides it. `dart:io` leaves the body out for the exact
/// token `HEAD` and for no other; so only that token is a `HEAD` request,
/// and any other spelling of it is answered as a `GET`, with its body.
/// Every other method is upper-cased: `get` is `GET`.
///
/// Every spelling goes against every kind of body, through a real socket,
/// against a server in an error zone of the test and against one in a
/// process of its own.

/// The ceiling of every wait for something that must happen.
const Duration ceiling = Duration(seconds: 20);

/// A response of the application, as a `GET` gets it.
final class Body {
  const Body(
    this.name,
    this.path,
    this.status,
    this.length, {
    this.declared,
    this.bare = false,
  });

  /// A status that ends with its headers: no body, and neither
  /// `Content-Length` nor `Transfer-Encoding`, for a `GET` and a `HEAD`.
  final bool bare;

  final String name;
  final String path;
  final int status;

  /// The length of the body a `GET` receives.
  final int length;

  /// The `Content-Length` a `HEAD` is answered with, when it is the one
  /// of the `GET`.
  final String? declared;
}

const List<Body> bodies = <Body>[
  Body('bytes', '/bytes', 200, 2048, declared: '2048'),
  Body('a stream with its length', '/stream', 200, 4096, declared: '4096'),
  Body('a stream without a length', '/stream-chunked', 200, 4096),
  Body('a file', '/file', 200, 64 << 10, declared: '65536'),
  Body('no body', '/empty', 200, 0, declared: '0'),
  Body('204', '/no-content', 204, 0, bare: true),
  Body('304', '/not-modified', 304, 0, bare: true),
];

/// What a spelling of the method is answered as.
enum As {
  /// As a `GET`: the status and the whole body.
  get,

  /// As a `HEAD`: the status and the headers of the `GET`, no body.
  head,

  /// `200` with `Allow` and no body.
  options,

  /// `405` with `Allow`: no route of the path takes the method.
  notAllowed,
}

/// The methods relic_native takes; it answers others with a 400 of its own.
const Set<String> standardMethods = {
  'GET',
  'HEAD',
  'POST',
  'PUT',
  'DELETE',
  'PATCH',
  'OPTIONS',
  'TRACE',
  'CONNECT',
};

const Map<String, As> spellings = <String, As>{
  'GET': As.get,
  'get': As.get,
  'GeT': As.get,
  'HEAD': As.head,
  'head': As.get,
  'Head': As.get,
  'hEAD': As.get,
  'OPTIONS': As.options,
  'options': As.options,
  'trace': As.notAllowed,
  'FOO': As.notAllowed,
};

/// A server to send the requests to.
final class Target {
  Target(this.port, this.uncaught, this.running);

  final int port;

  /// The errors the server's zone was handed, where the test sees them.
  final List<Object> uncaught;

  /// Whether the server is up.
  final bool Function() running;
}

int terminatedOf(Map<String, Object?> stats, String path) =>
    ((stats['terminated']! as Map<String, Object?>)[path] ?? 0) as int;

/// Sends [request] and checks what every answer has in common: the request
/// left the server terminated once, no write failed, nothing was logged
/// above `info`, its zone was handed no error and the server is up.
Future<Exchange> answered(
  Target target,
  String request,
  String path, {
  List<String> headers = const <String>[],
  bool bodiless = false,
}) async {
  final before = await serverStats(target.port);
  final answer = await exchange(
    target.port,
    request,
    headers: headers,
    bodiless: bodiless,
  );
  expect(answer.timedOut, isFalse, reason: '$answer');
  final deadline = DateTime.now().add(ceiling);
  Map<String, Object?> after;
  while (true) {
    after = await serverStats(target.port);
    if (after['inFlight'] == 0 &&
        terminatedOf(after, path) > terminatedOf(before, path)) {
      break;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the request did not leave the server: $after');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(terminatedOf(after, path), terminatedOf(before, path) + 1);
  expect(after['writeFailures'], 0);
  expect(
    (after['logs']! as List<Object?>)
        .skip((before['logs']! as List<Object?>).length)
        .cast<List<Object?>>()
        .where((record) => record[0] != 'info' && record[0] != 'debug'),
    isEmpty,
  );
  expect(target.running(), isTrue);
  expect(target.uncaught, isEmpty);
  return answer;
}

void cells(Target Function() target) {
  for (final MapEntry(key: method, value: answeredAs) in spellings.entries) {
    for (final body in bodies) {
      final what = switch (answeredAs) {
        As.get => 'answered as a GET, with its body',
        As.head => 'answered with the headers of the GET and no body',
        As.options => 'answered 200 with Allow',
        As.notAllowed => 'answered 405 with Allow',
      };
      test('a method written $method x ${body.name}: $what', () async {
        if (!standardMethods.contains(method)) {
          if (dartIoOnly(
                'relic_native takes the nine standard methods, in capitals, '
                'only',
              )
              case final why?) {
            markTestSkipped(why);
            return;
          }
        }
        final answer = await answered(
          target(),
          '$method ${body.path}',
          body.path,
          bodiless: method == 'HEAD',
        );
        if (body.bare && (answeredAs == As.get || answeredAs == As.head)) {
          expect(answer.headers, isNot(contains('content-length')));
          expect(answer.headers, isNot(contains('transfer-encoding')));
        }
        switch (answeredAs) {
          case As.get:
            expect(answer.status, body.status, reason: '$answer');
            expect(answer.body.length, body.length, reason: '$answer');
            if (body.declared != null) {
              expect(answer.headers['content-length'], body.declared);
            }
          case As.head:
            expect(answer.status, body.status, reason: '$answer');
            expect(answer.wireBody, isEmpty, reason: '$answer');
            if (body.declared != null) {
              expect(answer.headers['content-length'], body.declared);
            }
          case As.options:
            expect(answer.status, 200, reason: '$answer');
            expect(answer.headers['allow'], 'GET, HEAD');
            expect(answer.body, isEmpty);
          case As.notAllowed:
            expect(answer.status, 405, reason: '$answer');
            expect(answer.headers['allow'], 'GET, HEAD');
        }
      });
    }
  }

  List<String> messages(Map<String, Object?> stats) => [
    for (final record
        in (stats['logs']! as List<Object?>).cast<List<Object?>>())
      record[1]! as String,
  ];

  // The first 32 characters of the method, and the mark that it was cut.
  final cut = '${'A' * 32}${String.fromCharCode(0x2026)}';

  test('a method of 1000 characters is answered 405; the answer and the '
      'access line hold its first 32 characters', () async {
    if (dartIoOnly(
          'relic_native takes the nine standard methods, in capitals, only',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final answer = await answered(target(), '${'A' * 1000} /bytes', '/bytes');
    expect(answer.status, 405, reason: '$answer');
    final body = jsonDecode(utf8.decode(answer.body)) as Map<String, Object?>;
    expect(
      body['message'],
      startsWith('The $cut method is not supported for route '),
    );
    final logged = messages(await serverStats(target().port));
    expect(logged.where((line) => line.startsWith('$cut /bytes 405 ')), [
      anything,
    ]);
    expect(logged.where((line) => line.contains('A' * 33)), isEmpty);
  });

  for (final (header, line) in const [
    ('x-test-throw: 1', 'Unhandled exception while handling'),
    ('x-test-prepare: 1', 'Unhandled error while handling'),
  ]) {
    test('the line "$line" holds the first 32 characters of a method of '
        '1000', () async {
      if (dartIoOnly(
            'relic_native takes the nine standard methods, in capitals, only',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final answer = await exchange(
        target().port,
        '${'A' * 1000} /bytes',
        headers: [header],
      );
      expect(answer.status, 500, reason: '$answer');
      final logged = messages(await serverStats(target().port));
      expect(logged.where((text) => text.startsWith('$line $cut /bytes')), [
        anything,
      ]);
      expect(logged.where((text) => text.contains('A' * 33)), isEmpty);
    });
  }

  test(
    'a method of 40000 characters is answered, by the limit on request '
    'headers where the server has one (431) or as any method no route '
    'takes (405), in a few hundred bytes and with no long log line',
    () async {
      final answer = await exchange(target().port, '${'A' * 40000} /bytes');
      expect(answer.timedOut, isFalse);
      expect(const [431, 405], contains(answer.status), reason: '$answer');
      expect(answer.bytes.length, lessThan(1000));
      final logged = messages(await serverStats(target().port));
      expect(logged.where((line) => line.length > 300), isEmpty);
      // The server goes on.
      final next = await exchange(target().port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok');
      expect(target().running(), isTrue);
      expect(target().uncaught, isEmpty);
    },
  );

  for (final line in const [' /bytes', 'G(T /bytes']) {
    test('the request line "$line", whose method is no token, gets no answer '
        'and its connection is closed', () async {
      if (dartIoOnly(
            'the native engine answers a request it cannot parse with a 400 of its own',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final answer = await exchange(target().port, line, untilClosed: true);
      expect(answer.timedOut, isFalse);
      expect(answer.status, isNull, reason: '$answer');
      expect(answer.closed, isTrue);
      // The server goes on.
      final next = await exchange(target().port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok');
      expect(target().running(), isTrue);
      expect(target().uncaught, isEmpty);
    });
  }

  test('a POST its application makes a HEAD (overrideMethod) keeps its '
      'body: the method on the wire decides', () async {
    final answer = await answered(
      target(),
      'POST /bytes',
      '/bytes',
      headers: ['x-test-method: HEAD', 'Content-Length: 0'],
    );
    expect(answer.status, 200, reason: '$answer');
    expect(answer.body.length, 2048);
  });

  test('a HEAD its application makes a GET (overrideMethod) is answered '
      'without a body: the method on the wire decides', () async {
    final answer = await answered(
      target(),
      'HEAD /bytes',
      '/bytes',
      headers: ['x-test-method: GET'],
      bodiless: true,
    );
    expect(answer.status, 200, reason: '$answer');
    expect(answer.headers['content-length'], '2048');
    expect(answer.wireBody, isEmpty);
  });
}

void main() {
  group('a server in an error zone of the test:', () {
    final uncaught = <Object>[];
    late WriteOutcomeApp served;
    late Target target;

    setUpAll(() async {
      // Made outside the zone: a future of an error zone never hands its
      // error to a listener outside it.
      final started = Completer<WriteOutcomeApp>();
      runZonedGuarded(() {
        unawaited(() async {
          try {
            started.complete(await WriteOutcomeApp.start(proxied: false));
          } on Object catch (error, stackTrace) {
            started.completeError(error, stackTrace);
          }
        }());
      }, (error, _) => uncaught.add(error));
      served = await started.future;
      target = Target(served.port, uncaught, () => true);
    });

    tearDownAll(() async {
      await served.stop();
      expect(uncaught, isEmpty);
    });

    cells(() => target);
  });

  group('a server in a process of its own:', () {
    ServerProcess? process;
    late Target target;

    setUpAll(() async {
      final started = process = await ServerProcess.start(
        arguments: ['--no-upstream'],
      );
      target = Target(started.port, const <Object>[], () => started.running);
    });

    tearDownAll(() async => process?.dispose());

    cells(() => target);

    test('the server stops when told, with code 0 and an empty error '
        'output', () async {
      final server = process!;
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      final answer = await exchange(target.port, 'GET /__stop');
      expect(answer.status, 200);
      expect(await server.ended(), 0, reason: '${server.errorOutput}');
      expect('${server.errorOutput}', isEmpty);
    });
  }, skip: dartIoOnly('a server process of its own registers no other engine'));

  test('a method in a text is its first 32 characters and a mark when it is '
      'longer', () {
    final mark = String.fromCharCode(0x2026);
    expect(Request.methodTextOf('PROPFIND'), 'PROPFIND');
    expect(Request.methodTextOf('A' * 32), 'A' * 32);
    expect(Request.methodTextOf('A' * 33), '${'A' * 32}$mark');
    expect(Request.methodTextOf('a' * 40000), '${'a' * 32}$mark');
  });

  test('a request refused under load is logged with the first 32 characters '
      'of its method', () async {
    if (dartIoOnly(
          'relic_native refuses a method other than the nine standard ones (400)',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final gate = Completer<void>();
    final logs = MemoryHandler();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/wait', (_) async {
            await gate.future;
            return 'ok';
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: 1,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [logs]),
    );
    await engine.start();
    addTearDown(engine.stop);
    addTearDown(() {
      if (!gate.isCompleted) {
        gate.complete();
      }
    });
    final held = exchange(engine.port!, 'GET /wait');
    final deadline = DateTime.now().add(ceiling);
    while (engine.inFlight != 1) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the first request did not take the slot');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final refused = await exchange(engine.port!, '${'A' * 1000} /wait');
    expect(refused.status, 503, reason: '$refused');
    final mark = String.fromCharCode(0x2026);
    expect(
      logs.records.where(
        (record) =>
            record.message.contains('refused ${'A' * 32}$mark /wait with 503'),
      ),
      hasLength(1),
    );
    expect(
      logs.records.where((record) => record.message.contains('A' * 33)),
      isEmpty,
    );
    gate.complete();
    expect((await held).status, 200);
  });
}
