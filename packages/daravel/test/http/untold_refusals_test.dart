/// Who is refused is told as there is time for it (`RefusalLine`): what that
/// means for the connection, and for a server that stops.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/loop_line.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

const int _ms = 1000;

void main() {
  group('a refusal that dart:io never sees', () {
    // They hold nothing.
    // ignore: close_sinks
    late _Inner inner;
    // ignore: close_sinks
    late RequestFramingSocket socket;
    late List<void Function()> untold;
    late bool isRefusing;
    late bool isStopping;

    setUp(() {
      untold = [];
      isRefusing = true;
      isStopping = false;
      inner = _Inner();
      socket = RequestFramingSocket(
        inner,
        refusal: (_) => ascii.encode('no'),
        refuses: () => isRefusing,
        tells: untold.add,
        closes: () => isStopping,
      );
      socket.listen((_) {
        socket
          ..add(ascii.encode('yes'))
          ..answered(socket.number);
      });
    });

    void ask() => inner.receive('GET / HTTP/1.1\r\nHost: a\r\n\r\n');

    test('is written when it is told, and once', () {
      ask();
      expect(untold, hasLength(1));
      expect(inner.written, isEmpty);
      untold.single();
      untold.single();
      expect(inner.written, ['no']);
    });

    test('goes out before anything that follows on its connection', () {
      ask();
      isRefusing = false;
      ask();
      expect(inner.written, ['no', 'yes']);
      untold.single();
      expect(inner.written, ['no', 'yes']);
    });

    test('does so where the next one is refused as well, which waits like any '
        'other', () {
      ask();
      ask();
      expect(inner.written, ['no']);
      expect(untold, hasLength(2));
      for (final tell in untold) {
        tell();
      }
      expect(inner.written, ['no', 'no']);
    });

    for (final (name, end) in <(String, void Function())>[
      ('closes', () => unawaited(socket.close())),
      ('destroys', () => socket.destroy()),
    ]) {
      test('goes out before dart:io $name the connection', () {
        ask();
        end();
        expect(inner.written, ['no', name]);
        untold.single();
        expect(inner.written, ['no', name]);
      });
    }

    test('is told at once where the connection ends with it', () {
      isStopping = true;
      ask();
      expect(inner.written, ['no', 'closes']);
      expect(untold, isEmpty);
    });
  });

  group('a server', () {
    late ServerEngine engine;
    late Completer<void> gate;

    /// It answers one request, which waits for the [gate], and no other.
    Future<void> serve({required Duration drainGrace}) async {
      gate = Completer<void>();
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            apiPrefix: '',
            api: (router) => router.any('/echo', (request) => gate.future),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      engine = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          maxInFlight: 1,
          drainGrace: drainGrace,
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
      addTearDown(engine.stop);
      addTearDown(() => gate.isCompleted ? null : gate.complete());
      unawaited(_ask(engine.port!, 'GET /echo HTTP/1.1'));
      await _until(() => engine.inFlight == 1);
      // The clock stands still from here on: no time comes for them.
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
    }

    void spend(int us) => ServeClock.heldAt = ServeClock.heldAt! + us;

    /// Uses up the time there is for them.
    void useUp() => engine.refusals.add(() => spend(LoopLine.turnUs));

    /// One of each kind that takes a way of its own through the server: seen
    /// and unseen by `dart:io`, without a body to answer with, and with one to
    /// read.
    const requests = [
      'GET /echo HTTP/1.1',
      'GET /ech%6f HTTP/1.1',
      'HEAD /echo HTTP/1.1',
      'POST /echo HTTP/1.1\r\nContent-Length: 5',
    ];

    Future<List<Future<String>>> refuse() async {
      final answers = [
        for (final request in requests) _ask(engine.port!, request),
      ];
      await _until(() => engine.shedRequests == requests.length);
      return answers;
    }

    void areRefused(List<String> answers) {
      for (final (n, answer) in answers.indexed) {
        expect(answer, startsWith('HTTP/1.1 503 '), reason: requests[n]);
        expect(answer.toLowerCase(), contains('retry-after: '));
        expect(
          answer.endsWith('{"message":"Service Unavailable"}'),
          !requests[n].startsWith('HEAD'),
          reason: requests[n],
        );
      }
    }

    test('tells whom it refuses once there is time for it', () async {
      await serve(drainGrace: Duration.zero);
      useUp();
      var told = 0;
      final answers = await refuse();
      for (final answer in answers) {
        unawaited(answer.whenComplete(() => told++));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(engine.refusals.length, requests.length);
      expect(told, 0);
      spend(100 * _ms);
      areRefused(await Future.wait(answers));
      expect(engine.refusals.length, 0);
    });

    test('tells them when it stops, whatever there is for it', () async {
      await serve(drainGrace: const Duration(seconds: 30));
      useUp();
      final waiting = await refuse();
      expect(engine.refusals.length, requests.length);
      final stopped = engine.stop();
      final answers = await Future.wait(waiting)
          .timeout(const Duration(seconds: 15));
      areRefused(answers);
      // The others were put into words before the stop, for dart:io never saw
      // them.
      for (final n in testEngine == 'io' ? const [1, 2] : const [0, 1, 2, 3]) {
        expect(
          answers[n].toLowerCase(),
          contains('\r\nconnection: close\r\n'),
          reason: requests[n],
        );
      }
      gate.complete();
      await engine.stop(force: true);
      await stopped;
    });

    test('tells all that are left before it closes their '
        'connections', () async {
      await serve(drainGrace: Duration.zero);
      // Each of these takes a turn of its own.
      for (var n = 0; n < 500; n++) {
        engine.refusals.add(() => spend(6 * _ms));
      }
      final answers = await refuse();
      expect(engine.refusals.length, greaterThan(400));
      final stopped = engine.stop();
      gate.complete();
      await stopped;
      expect(engine.refusals.length, 0);
      areRefused(await Future.wait(answers));
    });
  });
}

/// All that comes back for [head], until the answer is whole or the connection
/// ends.
Future<String> _ask(int port, String head) async {
  final client = await Socket.connect('127.0.0.1', port);
  addTearDown(client.destroy);
  client.write(
    '$head\r\nHost: a\r\n\r\n${head.startsWith('POST') ? 'hello' : ''}',
  );
  final answer = StringBuffer();
  await for (final bytes in client) {
    answer.write(latin1.decode(bytes));
    final text = '$answer';
    final end = text.indexOf('\r\n\r\n');
    if (end < 0) {
      continue;
    }
    final length = RegExp(
      r'content-length: (\d+)',
      caseSensitive: false,
    ).firstMatch(text);
    if (head.startsWith('HEAD') ||
        text.length - end - 4 >= int.parse(length?.group(1) ?? '0')) {
      break;
    }
  }
  return '$answer';
}

Future<void> _until(bool Function() isSo) async {
  final clock = Stopwatch()..start();
  while (!isSo()) {
    if (clock.elapsed > const Duration(seconds: 10)) {
      fail('It did not come to that.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// A connection that shows what was done with it.
final class _Inner extends Stream<Uint8List> implements Socket {
  final StreamController<Uint8List> _in = StreamController(sync: true);
  final List<String> written = [];

  void receive(String text) => _in.add(latin1.encode(text));

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(List<int> data) => written.add(latin1.decode(data));

  @override
  Future<void> get done => Completer<void>().future;

  @override
  Future<void> close() {
    written.add('closes');
    return done;
  }

  @override
  void destroy() => written.add('destroys');

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get remotePort => 1;

  @override
  int get port => 2;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
