// The line a supervisor writes at the end of a stop: what became of the
// connections of all its workers, and which of them did not say.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

Application censusApp() {
  late final Application app;
  return app = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
      .withLogLevel(LogLevel.critical)
      .withRouting(
        apiPrefix: '',
        api: (router) => router
          ..get('/ping', (_) => 'pong')
          ..get('/slow', (_) async {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            return 'slow';
          })
          ..get('/crash', (_) => Isolate.exit())
          // In the middle of its drain.
          ..get('/dies', (_) async {
            while (!app.draining) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            Isolate.exit();
          })
          // Nothing else of this isolate runs any more, its drain neither.
          ..get('/stuck', (_) {
            while (true) {}
          }),
      )
      .create();
}

/// Its release ends no sooner than a query that nobody answers.
Application heldApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) =>
              router..get('/held', (_) => Completer<void>().future),
        )
        .withShutdown((_) => Completer<void>().future)
        .create();

Application brokenApp() => throw StateError('broken release');

/// A connection, and all that came on it.
final class _Client {
  _Client(this._socket) {
    _socket.listen(_bytes.addAll, onDone: _end, onError: (_) => _end());
    _socket.done.ignore();
  }

  static Future<_Client> connect(int port) async =>
      _Client(await Socket.connect('127.0.0.1', port));

  final Socket _socket;
  final List<int> _bytes = [];
  final Completer<void> _ended = Completer<void>();

  void _end() {
    if (!_ended.isCompleted) {
      _ended.complete();
    }
    _socket.destroy();
  }

  void send(String text) => _socket.write(text);

  void ask(String path) => send('GET $path HTTP/1.1\r\nHost: x\r\n\r\n');

  int get answers => 'HTTP/1.1 200'.allMatches(latin1.decode(_bytes)).length;

  Future<void> answered() async {
    while (answers == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> get ended => _ended.future;
}

void main() {
  late int port;
  late MemoryHandler log;

  Future<Supervisor> supervised({
    ApplicationFactory factory = censusApp,
    int isolates = 2,
    Duration shutdownTimeout = const Duration(seconds: 5),
  }) async {
    port = await freePort();
    final supervisor = Supervisor(
      factory,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: isolates,
        handleSignals: false,
        engine: ServeOptions.ioEngine,
        shutdownTimeout: shutdownTimeout,
        drainGrace: const Duration(milliseconds: 100),
      ),
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    addTearDown(supervisor.stop);
    return supervisor;
  }

  List<LogRecord> lines() => [
    for (final record in log.records)
      if (record.context.containsKey('dropped_handling')) record,
  ];

  Future<List<_Client>> clients(int count, [String? path]) async {
    final all = [for (var n = 0; n < count; n++) await _Client.connect(port)];
    if (path != null) {
      for (final client in all) {
        client.ask(path);
      }
    }
    return all;
  }

  test('one line for all workers, and the ends of all their clients', () async {
    final supervisor = await supervised();
    await supervisor.start();
    final idle = await clients(9, '/ping');
    await Future.wait([for (final client in idle) client.answered()]);
    final silent = await clients(3);
    final slow = await clients(7, '/slow');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    await Future.wait([
      for (final client in [...idle, ...silent, ...slow]) client.ended,
    ]);
    expect(slow.map((client) => client.answers), everyElement(1));

    final line = lines().single;
    expect(line.level, LogLevel.info);
    expect(line.message, startsWith('Server stopped: open 19, accepted 0'));
    expect(line.message, isNot(contains('nothing is known')));
    expect({...line.context}..remove('elapsed_ms'), {
      'engine': 'io',
      'timed_out': false,
      'open': 19,
      'accepted': 0,
      'answered': 7,
      'refused': 0,
      'idle_closed': 9,
      'never_used': 3,
      'gone': 0,
      'upgraded': 0,
      'dropped_waiting': 0,
      'dropped_unread': 0,
      'dropped_handling': 0,
      'write_failed': 0,
      'unresolved': 0,
      'workers': 2,
      'missing_workers': <int>[],
    });
    expect(line.context['elapsed_ms'], greaterThan(100));
  });

  test('something was dropped by one worker: a warning', () async {
    final supervisor = await supervised();
    await supervisor.start();
    final slow = await clients(4, '/slow');
    (await clients(1)).single.send('GET /slow HTT');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    expect(lines().single.level, LogLevel.warning);
    expect(lines().single.context, containsPair('answered', slow.length));
    expect(lines().single.context, containsPair('dropped_unread', 1));
  });

  test('a worker that is killed in the stop is named, and its connections '
      'are not guessed', () async {
    final supervisor = await supervised(
      shutdownTimeout: const Duration(seconds: 1),
    );
    await supervisor.start();
    await clients(1, '/stuck');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    final line = lines().single;
    expect(line.level, LogLevel.warning);
    expect(line.context, containsPair('workers', 2));
    expect(line.context, containsPair('timed_out', true));
    // That of the other one alone.
    expect(line.context, containsPair('open', 0));
    final missing = line.context['missing_workers']! as List<Object?>;
    expect(missing, hasLength(1));
    expect(
      line.message,
      endsWith(
        'nothing is known of the connections of worker ${missing.single}',
      ),
    );
  });

  // A statement whose answer never comes holds the request, and after it the
  // release of the database: it is the stop with something to tell.
  test('a worker that is killed while it releases what it holds has told of '
      'its connections', () async {
    final supervisor = await supervised(
      factory: heldApp,
      shutdownTimeout: const Duration(seconds: 1),
    );
    await supervisor.start();
    await clients(5, '/held');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    final line = lines().single;
    expect(line.level, LogLevel.warning);
    expect(line.context, containsPair('missing_workers', isEmpty));
    expect(line.context, containsPair('open', 5));
    expect(line.context, containsPair('dropped_handling', 5));
    expect(line.context, containsPair('timed_out', true));
  });

  test('a worker that crashes in the stop makes the exit code 1', () async {
    final supervisor = await supervised();
    await supervisor.start();
    await clients(1, '/dies');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    expect(lines().single.context['missing_workers'], hasLength(1));
    expect(supervisor.exitCode, 1);
  });

  test('one that is killed because its time is over does not, nor does an '
      'ordinary stop', () async {
    final stuck = await supervised(shutdownTimeout: const Duration(seconds: 1));
    await stuck.start();
    await clients(1, '/stuck');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stuck.stop();
    expect(lines().single.context['missing_workers'], hasLength(1));
    expect(stuck.exitCode, 0);
    expect(stuck.wasForced, isTrue);

    final ordinary = await supervised();
    await ordinary.start();
    await ordinary.stop();
    expect(ordinary.exitCode, 0);
    expect(ordinary.wasForced, isFalse);
  });

  test('no worker told: every number is unknown', () async {
    final supervisor = await supervised(
      shutdownTimeout: const Duration(seconds: 1),
    );
    await supervisor.start();
    // The system hands them out: until both are stuck.
    for (var n = 0; n < 40; n++) {
      await clients(1, '/stuck');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await supervisor.stop();
    final line = lines().single;
    expect(line.level, LogLevel.warning);
    expect(line.context, containsPair('missing_workers', [0, 1]));
    expect(line.context, containsPair('open', 'unknown'));
    expect(line.context, containsPair('unresolved', 'unknown'));
  });

  test('a worker that is restarted alone has a line of its own, and is not in '
      'that of the stop', () async {
    final supervisor = await supervised();
    await supervisor.start();
    final idle = await clients(6, '/ping');
    await Future.wait([for (final client in idle) client.answered()]);
    await supervisor.rollingRestart();
    final restarted = lines();
    expect(restarted.map((line) => line.context['worker']), [0, 1]);
    expect(
      restarted.map((line) => line.message),
      everyElement(matches(r'^Worker [01] stopped: open \d')),
    );
    expect(
      restarted.fold(0, (sum, line) => sum + (line.context['open']! as int)),
      6,
    );
    await supervisor.stop();
    final line = lines().last;
    expect(lines(), hasLength(3));
    expect(line.message, startsWith('Server stopped: open 0'));
    expect(line.context, containsPair('missing_workers', isEmpty));
  });

  test('a worker that crashed before the stop is not missing in it', () async {
    final supervisor = await supervised();
    await supervisor.start();
    await clients(1, '/crash');
    while (!log.records.any(
      (record) => record.message.contains('exited unexpectedly'),
    )) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // Its replacement comes a second later.
    await supervisor.stop();
    expect(lines().single.context, containsPair('workers', 1));
    expect(lines().single.context, containsPair('missing_workers', isEmpty));
  });

  test('a worker that dies while a rolling restart drains it: a warning, as '
      'nobody else says so', () async {
    final supervisor = await supervised();
    await supervisor.start();
    await clients(1, '/dies');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final result = await supervisor.rollingRestart();
    expect(result.completed, isTrue);
    expect(lines(), hasLength(1), reason: 'that of the other worker');
    final dead = log.records.singleWhere(
      (record) => record.message.contains('before it could say'),
    );
    expect(dead.level, LogLevel.warning);
    expect(dead.context['worker'], isNot(lines().single.context['worker']));
  });

  test('a log that throws at the line keeps neither a restart nor the stop '
      'from its end', () async {
    final supervisor = await supervised();
    final broken = _BrokenHandler();
    supervisor.logger.addHandler(broken);
    await supervisor.start();
    final result = await supervisor.rollingRestart();
    expect(result.completed, isTrue);
    await supervisor.stop();
    expect(supervisor.exitCode, 0);
    expect(broken.asked, 3);
  });

  test('none has served: no line', () async {
    final supervisor = await supervised(factory: brokenApp);
    await expectLater(supervisor.start(), throwsStateError);
    await supervisor.stop();
    expect(lines(), isEmpty);
  });
}

/// Fails at every line of a census.
final class _BrokenHandler implements LogHandler {
  int asked = 0;

  @override
  void handle(LogRecord record) {
    if (record.context.containsKey('dropped_handling')) {
      asked++;
      throw StateError('no log');
    }
  }

  @override
  Future<void> close() async {}
}
