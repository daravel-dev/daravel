import 'dart:async';
import 'dart:convert';
import 'dart:io';

// dart:io's HttpException is the one a response's sink gives; the
// framework's (an HTTP error response) would shadow it.
import 'package:daravel/daravel.dart' hide HttpException;
import 'package:test/test.dart';

import 'support/raw_exchange.dart';
import 'support/write_outcome_app.dart';
import 'support/write_outcome_process.dart';

/// A response that cannot be written whole is a failed write of its
/// request and nothing else: logged once (`Failed to write response`),
/// counted, its request terminated once, its slot released, its connection
/// ended, and the server answers the next request.
///
/// Every case goes through a real socket twice: against a server started
/// inside an error zone of this test, which collects what that zone is
/// handed, and against the same server in a process of its own, started
/// as `Application.serve` starts one.

/// The ceiling of every wait for something that must happen.
const Duration ceiling = Duration(seconds: 20);

/// One request and what the server makes of it.
final class Case {
  const Case(
    this.name,
    this.request, {
    this.headers = const <String>[],
    this.status,
    this.length,
    this.failed = false,
    this.resetAfter,
    this.outgrowsBuffers = false,
    this.times = 1,
    this.owesBody = false,
  });

  final String name;

  /// The request line without the protocol.
  final String request;

  final List<String> headers;

  /// The status of a response written whole.
  final int? status;

  /// The length of its body.
  final int? length;

  /// Whether the write fails: one warning, one more failed write counted,
  /// the connection ended by the server.
  final bool failed;

  /// The client resets the connection once it has this many bytes.
  final int? resetAfter;

  /// The response is one write, still under way when its client resets
  /// only because it is larger than what the kernel holds for that client:
  /// measured before the case (see [heldForPausedClient]), which is skipped
  /// where the kernel holds more than half of it.
  final bool outgrowsBuffers;

  /// The request declares a body it does not send and its route does not
  /// read: the response is handed to the connection, which the server
  /// then closes, and the request is over before the response is.
  final bool owesBody;

  /// How often the request is made, each on a new connection.
  final int times;

  String get path => request.split(' ').last.split('?').first;
}

const List<Case> cases = <Case>[
  // Written whole.
  Case('bytes', 'GET /bytes', status: 200, length: 2048),
  Case(
    'a stream of its declared length',
    'GET /stream',
    status: 200,
    length: 4096,
  ),
  Case(
    'a stream without a length',
    'GET /stream-chunked',
    status: 200,
    length: 4096,
  ),
  Case('a file', 'GET /file', status: 200, length: 64 << 10),
  Case('no body', 'GET /empty', status: 200, length: 0),
  Case('204', 'GET /no-content', status: 204, length: 0),
  Case('304', 'GET /not-modified', status: 304, length: 0),
  Case('HEAD of bytes', 'HEAD /bytes', status: 200, length: 0),
  Case('HEAD of a stream', 'HEAD /stream', status: 200, length: 0),
  Case(
    'a stream with a negative length',
    'GET /negative-length-stream',
    status: 200,
    length: 2048,
  ),
  Case(
    'no body with a negative length',
    'GET /negative-length-empty',
    status: 200,
    length: 0,
  ),
  Case('an answer of the upstream', 'GET /u-whole', status: 200, length: 8),
  Case(
    'a method written head, sent to the upstream as a GET',
    'head /u-whole',
    status: 200,
    length: 8,
  ),
  // Not written whole.
  Case('a stream shorter than its declared length', 'GET /short', failed: true),
  Case(
    'a stream shorter than its declared length, asked for with a query',
    'GET /short?signature=$bodyMarker',
    failed: true,
  ),
  Case('a stream longer than its declared length', 'GET /long', failed: true),
  Case(
    'a first chunk longer than the declared length',
    'GET /long-in-one',
    failed: true,
  ),
  Case('a source that fails after a chunk', 'GET /source-fails', failed: true),
  Case(
    'a source that fails before any chunk',
    'GET /source-fails-first',
    failed: true,
  ),
  Case(
    'a source without a length that fails',
    'GET /source-fails-chunked',
    failed: true,
  ),
  Case(
    'a header value dart:io does not take',
    'GET /header-control-character',
    failed: true,
  ),
  Case(
    'a length declared for a 304, which has no body',
    'GET /no-body-status-with-length?status=304',
    failed: true,
  ),
  Case(
    'a length declared for a 204, which has no body',
    'GET /no-body-status-with-length?status=204',
    failed: true,
  ),
  Case(
    'a 304 of the upstream that declares a length',
    'GET /u304',
    headers: ['If-None-Match: "x"'],
    failed: true,
  ),
  Case(
    'a length declared for no content',
    'GET /length-without-content',
    failed: true,
  ),
  Case(
    'a file that got shorter after its length was read',
    'GET /file-shrinks',
    failed: true,
  ),
  Case(
    'a short stream answering a request whose body nothing read',
    'POST /short',
    headers: ['Content-Length: 1048576'],
    failed: true,
  ),
  Case(
    'an upstream that closes before the length it declared, twice',
    'GET /u-closes-early?signature=$bodyMarker',
    failed: true,
    times: 2,
  ),
  // The client goes away while the response is being written: nothing of
  // the server's failed.
  Case(
    'bytes to a client that resets the connection',
    'GET /big',
    resetAfter: 4096,
    outgrowsBuffers: true,
  ),
  // A source without end: the write is never over by itself.
  Case(
    'a stream to a client that resets the connection',
    'GET /big-stream',
    resetAfter: 4096,
  ),
  Case(
    'a response written to the connection itself, its client gone (a '
        'chunked request body)',
    'GET /big',
    headers: ['Transfer-Encoding: chunked'],
    resetAfter: 0,
    owesBody: true,
  ),
  Case(
    'a response written to the connection itself, its client gone (a '
        'request body with a length)',
    'GET /big',
    headers: ['Content-Length: 1048576'],
    resetAfter: 0,
    owesBody: true,
  ),
];

/// A server to run the cases against.
final class Target {
  Target(this.port, this.uncaught, this.running);

  final int port;

  /// The errors the server's zone was handed, where the test sees them.
  final List<Object> uncaught;

  /// Whether the server is up.
  final bool Function() running;
}

Future<Map<String, Object?>> settled(
  int port,
  String path,
  int terminated,
) async {
  final deadline = DateTime.now().add(ceiling);
  while (true) {
    final stats = await serverStats(port);
    final done = (stats['terminated']! as Map<String, Object?>)[path] ?? 0;
    if (stats['inFlight'] == 0 && (done as int) >= terminated) {
      return stats;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the request did not leave the server: $stats');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

List<List<Object?>> logsOf(Map<String, Object?> stats) =>
    (stats['logs']! as List<Object?>).cast<List<Object?>>();

/// What the kernel holds for a client that stopped reading, measured once.
final Future<int> held = heldForPausedClient(WriteOutcomeApp.big);

/// Waits until the server holds [count] requests in flight.
Future<void> holding(int port, int count) async {
  final deadline = DateTime.now().add(ceiling);
  while (true) {
    final stats = await serverStats(port);
    if (stats['inFlight'] == count) {
      return;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the server does not hold $count request(s) in flight: $stats');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> check(Target target, Case c) async {
  if (c.outgrowsBuffers) {
    final kernel = await held;
    if (kernel * 2 > WriteOutcomeApp.large) {
      markTestSkipped(
        'the kernel holds $kernel bytes for a client that stopped reading: '
        'a write of ${WriteOutcomeApp.large} bytes may be over before its '
        'client resets the connection',
      );
      return;
    }
  }
  final before = await serverStats(target.port);
  final terminatedBefore =
      ((before['terminated']! as Map<String, Object?>)[c.path] ?? 0) as int;
  final failuresBefore = before['writeFailures']! as int;
  for (var i = 0; i < c.times; i++) {
    final answer = await exchange(
      target.port,
      c.request,
      headers: c.headers,
      untilClosed: c.failed,
      bodiless: c.request.startsWith('HEAD '),
      resetAfter: c.resetAfter,
      beforeReset: () async {
        if (c.owesBody) {
          // The request is over once its response was handed to the
          // connection; the bytes are still on their way.
          await settled(target.port, c.path, terminatedBefore + i + 1);
        } else {
          // While its client takes no more of it, the response is not
          // over and its request keeps its slot.
          await holding(target.port, 1);
        }
      },
    );
    expect(answer.timedOut, isFalse, reason: '$answer');
    if (c.failed) {
      // A failed write ends its connection: the server closes it.
      expect(answer.closed, isTrue, reason: '$answer');
    } else if (c.resetAfter == null) {
      expect(answer.status, c.status, reason: '$answer');
      expect(answer.body.length, c.length, reason: '$answer');
    }
  }
  final after = await settled(target.port, c.path, terminatedBefore + c.times);
  expect(after['inFlight'], 0);
  expect(
    (after['terminated']! as Map<String, Object?>)[c.path],
    terminatedBefore + c.times,
    reason: 'terminate() runs once per request',
  );
  final failures = c.failed ? c.times : 0;
  expect(after['writeFailures'], failuresBefore + failures);
  if (after['writeFailures'] != 0) {
    expect(after['metric'], '${after['writeFailures']}');
  }
  final fresh = logsOf(after).sublist(logsOf(before).length);
  final problems = [
    for (final record in fresh)
      if (record[0] != 'info' && record[0] != 'debug') record,
  ];
  expect(problems, hasLength(failures), reason: '$problems');
  for (final record in problems) {
    expect(record[0], 'warning');
    final message = record[1]! as String;
    expect(
      message,
      matches(RegExp(r'^Failed to write response for request [0-9a-f]+: \w')),
    );
    expect(
      message.length,
      lessThanOrEqualTo(
        'Failed to write response for request : '.length +
            24 +
            ServerEngine.writeFailureTextLength +
            'HttpException: '.length +
            1,
      ),
    );
  }
  // One access line per request, written or not.
  final line = RegExp('^[A-Z]+ ${RegExp.escape(c.path)} ');
  expect(
    fresh.where(
      (record) => record[0] == 'info' && line.hasMatch(record[1]! as String),
    ),
    hasLength(c.times),
  );
  // No record, of any level, holds a byte of a body, a query or the URL
  // of an upstream.
  expect(
    logsOf(after).where(
      (r) =>
          (r[1]! as String).contains(bodyMarker) ||
          (r[1]! as String).contains('uri = '),
    ),
    isEmpty,
  );
  // The server goes on: a new connection is answered.
  final next = await exchange(target.port, 'GET /ok');
  expect(next.status, 200);
  expect(utf8.decode(next.body), 'ok');
  expect(target.running(), isTrue);
  expect(target.uncaught, isEmpty);
}

/// A WebSocket route whose handshake is refused: answered 400 where the
/// response can be ended, and its connection closed either way.
void handshakes(Target Function() target) {
  const upgrade = [
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  ];

  test('a handshake that cannot be upgraded is answered 400', () async {
    final answer = await exchange(
      target().port,
      'GET /ws',
      // The key given twice does not read as one handshake.
      headers: [...upgrade, upgrade.last],
      untilClosed: true,
    );
    expect(answer.status, 400, reason: '$answer');
    expect(answer.closed, isTrue);
    await settled(target().port, '/ws', 0);
    expect(target().running(), isTrue);
    expect(target().uncaught, isEmpty);
  });

  test(
    'a refusal whose response cannot be ended closes the connection',
    () async {
      final before = await serverStats(target().port);
      final terminated =
          ((before['terminated']! as Map<String, Object?>)['/ws'] ?? 0) as int;
      final answer = await exchange(
        target().port,
        'GET /ws',
        // The application's upgrade fails after it declared a length the
        // refusal's body does not have (see WriteOutcomeApp).
        headers: [...upgrade, 'x-test-upgrade: declares-a-length'],
        untilClosed: true,
      );
      expect(answer.timedOut, isFalse, reason: '$answer');
      expect(answer.closed, isTrue);
      final after = await settled(target().port, '/ws', terminated + 1);
      expect(after['inFlight'], 0);
      final next = await exchange(target().port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok');
      expect(target().running(), isTrue);
      expect(target().uncaught, isEmpty);
    },
  );
}

void main() {
  group('a server in an error zone of the test', () {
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
            started.complete(await WriteOutcomeApp.start());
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

    for (final c in cases) {
      test(c.name, () => check(target, c));
    }

    handshakes(() => target);
  });

  group('a server in a process of its own', () {
    ServerProcess? process;
    late Target target;

    setUpAll(() async {
      final started = process = await ServerProcess.start();
      target = Target(started.port, const <Object>[], () => started.running);
    });

    tearDownAll(() async => process?.dispose());

    for (final c in cases) {
      test(c.name, () => check(target, c));
    }

    handshakes(() => target);

    test('the server stops when told, with code 0 and an empty error '
        'output', () async {
      final server = process!;
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      final answer = await exchange(target.port, 'GET /__stop');
      expect(answer.status, 200);
      expect(await server.ended(), 0, reason: '${server.errorOutput}');
      expect('${server.errorOutput}', isEmpty);
    });
  });

  group('the text of a failed write', () {
    test('is the type and the first line of the error', () {
      expect(
        ServerEngine.writeFailureText(StateError('gone\nsecond line')),
        'StateError: Bad state: gone',
      );
      expect(
        ServerEngine.writeFailureText(const HttpException('cut', uri: null)),
        'HttpException: cut',
      );
    });

    test('is cut after ${ServerEngine.writeFailureTextLength} characters', () {
      final text = ServerEngine.writeFailureText(FormatException('x' * 5000));
      expect(text, startsWith('FormatException: xxx'));
      expect(text, endsWith('…'));
      expect(text.length, ServerEngine.writeFailureTextLength + 1);
    });

    test('ends before the header value dart:io quotes', () {
      expect(
        ServerEngine.writeFailureText(
          const FormatException(
            'Invalid HTTP header field value: "$bodyMarker"',
            bodyMarker,
            3,
          ),
        ),
        'FormatException: Invalid HTTP header field value',
      );
    });

    test('ends before the URL dart:io appends', () {
      expect(
        ServerEngine.writeFailureText(
          HttpException(
            'Connection closed while receiving data',
            uri: Uri.parse('http://upstream.test/a?signature=$bodyMarker'),
          ),
        ),
        'HttpException: Connection closed while receiving data',
      );
    });

    test('ends before the chunk dart:io quotes', () {
      expect(
        ServerEngine.writeFailureText(
          const HttpException(
            'Content size exceeds specified contentLength. 2048 bytes '
            'written while expected 1024. [${bodyMarker}xxxx]',
          ),
        ),
        'HttpException: Content size exceeds specified contentLength. 2048 '
        'bytes written while expected 1024.',
      );
    });
  });
}
