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
import 'support/engine.dart';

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
    this.bare = false,
    this.ends,
    this.detached = false,
    this.declares,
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
  /// read, and takes nothing of the answer: `dart:io` gives it up after the
  /// send timeout, which is a failed write, and the client resets the
  /// connection after that.
  final bool owesBody;

  /// The source of the response (see `WriteOutcomeApp.source`) whose
  /// `finally` must have run once the request is over.
  final String? ends;

  /// The response is written to the connection itself, which the server
  /// then closes: everything it sent is read, and nothing but the
  /// response came.
  final bool detached;

  /// The `Content-Length` of the response, which has no
  /// `Transfer-Encoding`.
  final int? declares;

  /// A status that ends with its headers (204, 304; for one
  /// below 200 see interim_status_socket_test.dart): no body, and
  /// neither `Content-Length` nor `Transfer-Encoding`. Or a `HEAD` whose `GET`
  /// has a length that nobody knows: no `Content-Length`.
  final bool bare;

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
  Case('204', 'GET /no-content', status: 204, length: 0, bare: true),
  Case('304', 'GET /not-modified', status: 304, length: 0, bare: true),
  Case('HEAD of a 204', 'HEAD /no-content', status: 204, length: 0, bare: true),
  Case(
    'HEAD of a 304',
    'HEAD /not-modified',
    status: 304,
    length: 0,
    bare: true,
  ),
  Case(
    'a 304 that holds a stream and a length',
    'GET /no-body-status-with-length?status=304',
    status: 304,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 that holds a stream and a length',
    'GET /no-body-status-with-length?status=204',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 that holds a file to delete once sent',
    'GET /no-content-file',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 304 of the upstream that declares a length, twice',
    'GET /u304',
    headers: ['If-None-Match: "x"'],
    status: 304,
    length: 0,
    bare: true,
    times: 2,
  ),
  Case('HEAD of bytes', 'HEAD /bytes', status: 200, length: 0),
  Case('HEAD of a stream', 'HEAD /stream', status: 200, length: 0),
  // The length of its GET is not known, and 0 is not it (RFC 9110, 8.6).
  Case(
    'HEAD of a stream without a length',
    'HEAD /stream-chunked',
    status: 200,
    length: 0,
    bare: true,
  ),
  Case(
    'HEAD of a stream without a length, to a request that owes a body',
    'HEAD /stream-chunked',
    headers: ['Transfer-Encoding: chunked'],
    status: 200,
    length: 0,
    bare: true,
    detached: true,
  ),
  Case(
    'HEAD of a stream with a negative length',
    'HEAD /negative-length-stream',
    status: 200,
    length: 0,
    bare: true,
  ),
  Case(
    'a stream with a negative length',
    'GET /negative-length-stream',
    status: 200,
    length: 2048,
  ),
  Case(
    'a stream that was taken away, of a GET',
    'GET /stream-emptied',
    status: 200,
    length: 0,
    declares: 0,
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
  // A status without a body goes out whatever its source does.
  Case(
    'a 204 whose source throws when listened to',
    'GET /no-content-source?kind=throws-on-listen',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 whose source throws when cancelled',
    'GET /no-content-source?kind=throws-on-cancel',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 whose source fails to be cancelled',
    'GET /no-content-source?kind=fails-on-cancel',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 whose source never ends its cancelling',
    'GET /no-content-source?kind=cancel-never',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 whose source was read already',
    'GET /no-content-source?kind=listened',
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 204 whose source is a generator without end',
    'GET /no-content-source?kind=endless',
    status: 204,
    length: 0,
    bare: true,
    ends: 'endless',
  ),
  Case(
    'a 204 whose source is a generator with a finally',
    'GET /no-content-source?kind=finally',
    status: 204,
    length: 0,
    bare: true,
    ends: 'finally',
  ),
  // To a request that owes a body, the rules are the same.
  Case(
    'a 204 to a request that owes a body',
    'GET /no-content',
    headers: ['Transfer-Encoding: chunked'],
    status: 204,
    length: 0,
    bare: true,
  ),
  Case(
    'a 304 to a request that owes a body',
    'GET /not-modified',
    headers: ['Transfer-Encoding: chunked'],
    status: 304,
    length: 0,
    bare: true,
  ),
  // A HEAD on the wire has no body, whatever the application made of it:
  // the source of the one it answered with is let go.
  Case(
    'a HEAD answered as a GET with a file to delete once sent',
    'HEAD /file-once',
    headers: ['x-test-method: GET'],
    status: 200,
    length: 0,
  ),
  Case(
    'a HEAD answered as a GET with a stream without end',
    'HEAD /endless',
    headers: ['x-test-method: GET'],
    status: 200,
    length: 0,
    ends: 'endless-200',
  ),
  // Written to the connection itself, a HEAD is answered with headers only.
  Case(
    'HEAD of bytes, to a request that owes a body',
    'HEAD /bytes',
    headers: ['Content-Length: 1048576'],
    status: 200,
    length: 0,
    detached: true,
  ),
  // A negative length declared for no content declares none, on both ways
  // of writing.
  Case(
    'a negative length declared for no content',
    'GET /negative-length',
    status: 200,
    length: 0,
    declares: 0,
  ),
  Case(
    'HEAD of a negative length declared for no content',
    'HEAD /negative-length',
    status: 200,
    length: 0,
    declares: 0,
  ),
  Case(
    'a negative length declared for no content, to a request that owes a '
        'body',
    'GET /negative-length',
    headers: ['Transfer-Encoding: chunked'],
    status: 200,
    length: 0,
    declares: 0,
    detached: true,
  ),
  Case(
    'HEAD of a negative length declared for no content, to a request that '
        'owes a body',
    'HEAD /negative-length',
    headers: ['Transfer-Encoding: chunked'],
    status: 200,
    length: 0,
    declares: 0,
    detached: true,
  ),
  // Not written whole.
  Case(
    'a length declared for no content, to a request that owes a body',
    'GET /length-without-content',
    headers: ['Transfer-Encoding: chunked'],
    failed: true,
  ),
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
  // The client stays and takes nothing, for longer than the server waits.
  Case(
    'a response written to the connection itself, its client reading no '
        'more (a chunked request body)',
    'GET /big',
    headers: ['Transfer-Encoding: chunked'],
    resetAfter: 0,
    owesBody: true,
  ),
  Case(
    'a response written to the connection itself, its client reading no '
        'more (a request body with a length)',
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

/// The cases another engine answers otherwise, and why (#762).
const Map<String, String> onlyDartIo = {
  'a method written head, sent to the upstream as a GET':
      'relic_native takes the nine standard methods, in capitals, only',
  'a response written to the connection itself, its client reading no more '
          '(a request body with a length)':
      'relic_native reads a body up to 1 MiB before the request reaches the route',
  'a short stream answering a request whose body nothing read': 'relic_native reads a body up to 1 MiB before the request reaches the route',
  'HEAD of bytes, to a request that owes a body': 'relic_native reads a body up to 1 MiB before the request reaches the route',
  'bytes to a client that resets the connection':
      'the native engine takes a response held in memory whole: its request is '
      'over before its client has read it',
};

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
      untilClosed: c.failed || c.detached,
      bodiless: c.request.startsWith('HEAD '),
      resetAfter: c.resetAfter,
      beforeReset: () async {
        if (c.owesBody) {
          // The request is over once its client was given up.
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
      if (c.bare) {
        expect(answer.wireBody, isEmpty, reason: '$answer');
        expect(answer.headers, isNot(contains('content-length')));
        // The answer to a HEAD may name the coding of its GET, as relic_native
        // does.
        if (c.status != 200) {
          expect(answer.headers, isNot(contains('transfer-encoding')));
        }
      }
      if (c.declares case final declared?) {
        expect(answer.headers['content-length'], '$declared');
        expect(answer.headers, isNot(contains('transfer-encoding')));
      }
      if (c.detached) {
        expect(answer.closed, isTrue, reason: '$answer');
        expect(
          answer.wireBody.length,
          c.request.startsWith('HEAD ') ? 0 : c.length,
          reason: '$answer',
        );
      }
    }
  }
  final after = await settled(target.port, c.path, terminatedBefore + c.times);
  expect(after['inFlight'], 0);
  if (c.ends case final source?) {
    // Let go of, not left to run: its `finally` ran.
    final deadline = DateTime.now().add(ceiling);
    while (!((await serverStats(target.port))['sourcesEnded']! as List<Object?>)
        .contains(source)) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the source "$source" was not let go of');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
  // No file a response was to delete once sent is left: a source that is
  // let go of deletes it a moment after the response.
  final deleted = DateTime.now().add(ceiling);
  while ((await serverStats(target.port))['pendingFiles'] != 0) {
    if (DateTime.now().isAfter(deleted)) {
      fail('a file to delete once sent is still there');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(
    (after['terminated']! as Map<String, Object?>)[c.path],
    terminatedBefore + c.times,
    reason: 'terminate() runs once per request',
  );
  final givenUp = c.owesBody && dartIoOnly('it counts them') == null;
  final failures = c.failed || givenUp ? c.times : 0;
  expect(after['writeFailures'], failuresBefore + failures);
  // Nothing reached the server's zone uncaught.
  expect(after['uncaughtErrors'], before['uncaughtErrors']);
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
    if (dartIoOnly('relic_native does not serve WebSockets') case final why?) {
      markTestSkipped(why);
      return;
    }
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

/// The server runs in an error zone of its own: what nothing in it caught
/// is logged and counted there, and the server goes on.
/// A second without a line of the server's zone: the next error is logged.
Future<void> apart() =>
    Future<void>.delayed(const Duration(milliseconds: 1100));

/// Waits until the server's zone was handed [count] errors.
Future<Map<String, Object?>> handed(int port, int count) async {
  final deadline = DateTime.now().add(ceiling);
  while (true) {
    final stats = await serverStats(port);
    if (stats['inFlight'] == 0 && stats['uncaughtErrors'] == count) {
      return stats;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the zone was handed ${stats['uncaughtErrors']} of $count');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// The lines of the server's zone logged between [before] and [after].
List<String> zoneLines(
  Map<String, Object?> before,
  Map<String, Object?> after,
) => [
  for (final record in logsOf(after).sublist(logsOf(before).length))
    if (record[0] == 'error') record[1]! as String,
];

void serverZone(Target Function() target) {
  test("an error the server's zone is handed is logged once at error level, "
      'with a text that holds no part of a response and no URL, counted, '
      'and the server answers the next request', () async {
    final port = target().port;
    await apart();
    final before = await serverStats(port);
    expect((await exchange(port, 'GET /__inject')).status, 200);
    final after = await handed(port, (before['uncaughtErrors']! as int) + 1);
    expect(zoneLines(before, after), [
      "Uncaught error in the server's zone: StateError: Bad state: Content "
          'size exceeds what was declared.',
    ]);
    final next = await exchange(port, 'GET /ok');
    expect(utf8.decode(next.body), 'ok');
    expect(target().running(), isTrue);
    // It stayed in the server's zone: the zone around it was handed none.
    expect(target().uncaught, isEmpty);
  });

  test('of bursts of errors more than a second apart each has one line, '
      'which says how many more came since the line before it', () async {
    final port = target().port;
    await apart();
    final before = await serverStats(port);
    var counted = before['uncaughtErrors']! as int;
    // The last, of one, is there for the line that tells of the third.
    for (final burst in const [5, 3, 7, 1]) {
      final answer = await exchange(port, 'GET /__inject?count=$burst');
      expect(answer.status, 200);
      counted += burst;
      await handed(port, counted);
      await apart();
    }
    final more = RegExp(r' \((\d+) more since the last line\)$');
    expect(
      [
        for (final line in zoneLines(before, await serverStats(port)))
          int.parse(more.firstMatch(line)?[1] ?? '0'),
      ],
      // Not what came since the first line: what came since the last.
      [0, 4, 2, 6],
    );
    expect(target().uncaught, isEmpty);
  });

  test('a thousand errors handed at once are each counted and logged in a '
      'few lines, and the next line says how many more there were', () async {
    final port = target().port;
    await apart();
    final before = await serverStats(port);
    final counted = before['uncaughtErrors']! as int;
    expect((await exchange(port, 'GET /__inject?count=1000')).status, 200);
    final burst = await handed(port, counted + 1000);
    expect(zoneLines(before, burst).length, inInclusiveRange(1, 3));
    await apart();
    expect((await exchange(port, 'GET /__inject')).status, 200);
    final after = await handed(port, counted + 1001);
    final lines = zoneLines(before, after);
    expect(lines.length, inInclusiveRange(2, 4));
    // Every error is in a line or in the number of a later one.
    final more = RegExp(r' \((\d+) more since the last line\)$');
    var told = lines.length;
    for (final line in lines) {
      told += int.parse(more.firstMatch(line)?[1] ?? '0');
    }
    expect(told, 1001, reason: '$lines');
    expect(more.hasMatch(lines.last), isTrue, reason: '$lines');
    expect((await exchange(port, 'GET /ok')).status, 200);
    expect(target().uncaught, isEmpty);
  });

  for (final (how, what) in const [
    ('throws', 'throws'),
    ('later', 'leaves a future that fails behind'),
  ]) {
    test('an error whose line a log handler $what is counted, and nothing '
        'of the handler reaches the zone around the server', () async {
      final port = target().port;
      await apart();
      final before = await serverStats(port);
      expect((await exchange(port, 'GET /__log?how=$how')).status, 200);
      addTearDown(() => exchange(port, 'GET /__log?how=off'));
      expect((await exchange(port, 'GET /__inject')).status, 200);
      final after = await handed(port, (before['uncaughtErrors']! as int) + 1);
      // The line was on its way to the handler.
      expect(zoneLines(before, after), hasLength(1));
      // Time for what the handler left behind.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await exchange(port, 'GET /ok')).status, 200);
      expect(target().running(), isTrue);
      expect(target().uncaught, isEmpty);
      // Not an error of the server's zone either: the count is as it was.
      expect(
        (await serverStats(port))['uncaughtErrors'],
        after['uncaughtErrors'],
      );
    });
  }
}

/// What the table does not hold: requests that share a connection.
void connections(Target Function() target) {
  test('the upstream connection of a 304 that declares a length is given '
      'back: the requests after it use it', () async {
    final port = target().port;
    expect((await exchange(port, 'GET /u-whole')).status, 200);
    final before = (await serverStats(port))['upstreamConnections'];
    for (var i = 0; i < 2; i++) {
      final answer = await exchange(
        port,
        'GET /u304',
        headers: ['If-None-Match: "x"'],
      );
      expect(answer.status, 304, reason: '$answer');
      expect(answer.headers['etag'], '"x"');
    }
    expect((await exchange(port, 'GET /u-whole')).status, 200);
    expect((await serverStats(port))['upstreamConnections'], before);
  });

  test('a connection answered 204 goes on: the request after it on the same '
      'connection is answered', () async {
    if (dartIoOnly('relic_native adds a Date field to every response')
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final both = await exchange(
      target().port,
      'GET /no-content',
      // The second request, written right behind the first.
      body: 'GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
      untilClosed: true,
    );
    expect(both.timedOut, isFalse);
    expect(
      latin1.decode(both.bytes),
      allOf(
        startsWith('HTTP/1.1 204 No Content\r\n\r\nHTTP/1.1 200 OK\r\n'),
        endsWith('\r\n\r\nok'),
      ),
    );
  });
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
      test(
        c.name,
        () => check(target, c),
        skip: switch (onlyDartIo[c.name]) {
          final why? => dartIoOnly(why),
          null => null,
        },
      );
    }

    handshakes(() => target);
    serverZone(() => target);

    test('a StackOverflowError and an OutOfMemoryError are counted, logged '
        "and handed on to the zone around the server's", () async {
      for (final (kind, type) in const [
        ('stack-overflow', 'StackOverflowError'),
        ('out-of-memory', 'OutOfMemoryError'),
      ]) {
        final before = await serverStats(target.port);
        final answer = await exchange(target.port, 'GET /__inject?kind=$kind');
        expect(answer.status, 200);
        final after = await handed(
          target.port,
          (before['uncaughtErrors']! as int) + 1,
        );
        // Without waiting a second: these are logged each.
        expect(zoneLines(before, after), [
          startsWith("Uncaught error in the server's zone: $type: "),
        ]);
      }
      expect(uncaught, [isA<StackOverflowError>(), isA<OutOfMemoryError>()]);
      uncaught.clear();
      expect((await exchange(target.port, 'GET /ok')).status, 200);
    });

    connections(() => target);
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
      test(
        c.name,
        () => check(target, c),
        skip: switch (onlyDartIo[c.name]) {
          final why? => dartIoOnly(why),
          null => null,
        },
      );
    }

    handshakes(() => target);
    serverZone(() => target);
    connections(() => target);

    test('the server stops when told, with code 0 and an empty error '
        'output', () async {
      final server = process!;
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      final answer = await exchange(target.port, 'GET /__stop');
      expect(answer.status, 200);
      expect(await server.ended(), 0, reason: '${server.errorOutput}');
      // Nothing but the logger's own word of the handler that threw.
      expect(
        const LineSplitter()
            .convert('${server.errorOutput}')
            .where((line) => !line.startsWith('[daravel] Log handler ')),
        isEmpty,
      );
    });
  }, skip: dartIoOnly('a server process of its own registers no other engine'));

  test('a port that is taken makes start() throw, to its caller', () async {
    final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(taken.close);
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: taken.port,
        shared: false,
        handleSignals: false,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: const []),
    );
    await expectLater(
      engine.start().timeout(const Duration(seconds: 20)),
      throwsA(isA<SocketException>()),
    );
    expect(engine.uncaughtErrors, 0);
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
