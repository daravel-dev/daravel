import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/memory_watch.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';
import 'support/memory_probe.dart';

/// While this file exists, the next worker that boots binds the port it
/// names and does not get ready: it hangs there (`hang`), or its boot fails
/// and it hangs while it closes what it had opened (`fail`).
final File _marker = File(
  '${Directory.systemTemp.path}${Platform.pathSeparator}'
  'daravel_lost_listener_$pid',
);

String? _fault;
ServerSocket? _held;

final class _BindsAndHangs extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (!_marker.existsSync()) {
      return;
    }
    final [port, fault] = _marker.readAsStringSync().split(' ');
    _marker.deleteSync();
    _held = await ServerSocket.bind('127.0.0.1', int.parse(port), shared: true);
    _held!.listen((socket) => socket.destroy());
    _fault = fault;
    if (fault == 'hang') {
      await Completer<void>().future;
    }
  }

  @override
  Future<void> shutdown(Container container) async {
    if (_fault == 'fail') {
      while (true) {}
    }
  }
}

final class _FailsAfterIt extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (_fault == 'fail') {
      throw StateError('broken');
    }
  }
}

/// Top-level: sendable to worker isolates.
Application _app() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([_BindsAndHangs(), _FailsAfterIt()])
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/whoami', (_) => Isolate.current.debugName)
            ..get('/crash', (_) {
              Timer(const Duration(milliseconds: 50), Isolate.exit);
              return 'crashing';
            })
            ..get('/crash-later', (_) {
              Timer(const Duration(seconds: 1), Isolate.exit);
              return Isolate.current.debugName;
            })
            ..get('/block', (_) {
              Timer(const Duration(milliseconds: 50), () {
                while (true) {}
              });
              return 'blocking';
            }),
        )
        .create();

/// A worker isolate that ends without closing its server leaves its listener
/// registered on the shared port. Linux and macOS leave it out of the
/// rotation of new connections after a few; Windows never does, and such a
/// connection waits until the next one comes. A garbage collection gives the
/// listener back, on every system: that is what is checked here, by binding
/// the port alone once the supervisor has stopped, which `dart:io` refuses
/// while a listener of this process is still registered.
void main() {
  late int port;
  late MemoryHandler log;
  late Supervisor supervisor;
  late int collections;

  Future<void> start({
    int isolates = 2,
    bool windows = true,
    bool Function() collect = collectsGarbage,
    Duration readyTimeout = const Duration(seconds: 60),
    int maxCrashesPerMinute = 5,
  }) async {
    port = await freePort();
    log = MemoryHandler();
    collections = 0;
    supervisor =
        Supervisor(
            _app,
            ServeOptions(
              host: '127.0.0.1',
              port: port,
              isolates: isolates,
              handleSignals: false,
              drainGrace: Duration.zero,
              shutdownTimeout: const Duration(seconds: 1),
              readyTimeout: readyTimeout,
            ),
            logger: Logger(handlers: [log]),
            maxCrashesPerMinute: maxCrashesPerMinute,
          )
          ..debugTreatAsWindows = windows
          ..debugCollect = () {
            collections++;
            return collect();
          };
    addTearDown(supervisor.stop);
    await supervisor.start();
  }

  Future<String> get(String path) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      final response = await request.close();
      return await response.map(String.fromCharCodes).join();
    } finally {
      client.close(force: true);
    }
  }

  Iterable<String> messages([LogLevel? level]) => [
    for (final record in log.records)
      if (level == null || record.level == level) record.message,
  ];

  Future<void> logged(String text, {int times = 1}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 40));
    while (messages().where((m) => m.contains(text)).length < times) {
      if (DateTime.now().isAfter(deadline)) {
        fail('not logged: $text\n${messages().join('\n')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<bool> givenBack() async {
    await supervisor.stop();
    try {
      await (await ServerSocket.bind('127.0.0.1', port)).close();
      return true;
    } on SocketException {
      return false;
    }
  }

  const unclosed = 'ended without closing its server';

  test('a crashed worker gives its listener back', () async {
    final memory = FakeMemory()..install();
    addTearDown(() => MemoryProbe.current = const MemoryProbe());
    await start();
    await get('/crash');
    await logged('ready on port', times: 3);
    expect(
      messages(LogLevel.warning),
      contains(matches(RegExp('^Worker [01] $unclosed.* \\(\\d+ ms\\)\\.\$'))),
    );
    expect(collections, 1);
    expect(memory.collections, 0, reason: "not one of the memory watch's");
    // One at a time: on Windows each request would free the one before it
    // and hide that it had to wait.
    for (var i = 0; i < 20; i++) {
      final answer = await get('/whoami').timeout(const Duration(seconds: 5));
      expect(answer, startsWith('daravel-worker-'));
    }
    expect(await givenBack(), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('so does a worker that a rolling restart had to kill, and the round '
      'tells', () async {
    await start(isolates: 3);
    await get('/block');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final round = await supervisor.rollingRestart();
    expect(round.completed, isTrue, reason: round.summary);
    expect(round.workers.where((worker) => worker.killed), hasLength(1));
    expect(round.summary, 'restarted 3 (1 killed)');
    expect(
      messages(),
      contains(contains('Rolling restart done: restarted 3 (1 killed) in')),
    );
    expect(collections, 1);
    expect(await givenBack(), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final (fault, what) in [
    ('hang', 'it was not ready in time'),
    ('fail', 'its start failed and it did not close what it had opened'),
  ]) {
    test('so does a worker killed because $what', () async {
      await start(readyTimeout: const Duration(seconds: 10));
      _marker.writeAsStringSync('$port $fault');
      addTearDown(() {
        if (_marker.existsSync()) {
          _marker.deleteSync();
        }
      });
      await get('/crash');
      await logged(unclosed, times: 2);
      await logged('ready on port', times: 3);
      expect(collections, 2);
      expect(
        messages().where((m) => m.contains('exited unexpectedly')),
        hasLength(2),
        reason: 'the crash and the failed start, whose late exit is no third',
      );
      expect(await givenBack(), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('a crash that stops the server collects nothing', () async {
    await start(maxCrashesPerMinute: 1);
    await get('/crash');
    await supervisor.done.timeout(const Duration(seconds: 20));
    expect(supervisor.exitCode, 1);
    expect(collections, 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('workers that end at the same moment share one collection', () async {
    await start();
    final told = <String>{};
    while (told.length < 2) {
      told.add(await get('/crash-later'));
    }
    // This isolate reads neither exit until both have come.
    sleep(const Duration(seconds: 2));
    await logged(unclosed);
    await logged('ready on port', times: 4);
    expect(collections, 1);
    expect(
      messages(LogLevel.warning),
      contains(startsWith('Workers 0 and 1 $unclosed')),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('when the garbage is not collected an error says so, and the server '
      'goes on', () async {
    await start(collect: () => false);
    await get('/crash');
    await logged('ready on port', times: 3);
    expect(
      messages(LogLevel.error).where((m) => m.contains(unclosed)).single,
      allOf(contains('Restart the server'), contains('APP_PROCESSES')),
    );
    expect(supervisor.stopping, isFalse);
    // The listener is still there: on Windows a connection it is given waits
    // until the next one comes, as the error says.
    String? answer;
    for (var i = 0; i < 6 && answer == null; i++) {
      answer = await get('/whoami')
          .then<String?>((body) => body)
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
    }
    expect(answer, startsWith('daravel-worker-'));
    await supervisor.stop();
    expect(supervisor.exitCode, 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'other systems collect nothing: they leave the listener out themselves',
    () async {
      await start(windows: false);
      await get('/crash');
      await logged('ready on port', times: 3);
      expect(collections, 0);
      expect(messages(), isNot(contains(contains(unclosed))));
    },
    testOn: '!windows',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('nothing is collected for workers that closed their server', () async {
    await start();
    final round = await supervisor.rollingRestart();
    expect(round.summary, 'restarted 2');
    expect(round.workers.any((worker) => worker.killed), isFalse);
    expect(await givenBack(), isTrue);
    expect(collections, 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('collectsGarbage() tells that it did', () {
    expect(collectsGarbage(), isTrue);
  });
}
