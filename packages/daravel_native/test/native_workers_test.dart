import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/src/preflight.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/foundation/server_sizing_boot_test.dart' as sizing;
import '../../daravel/test/server/support/free_port.dart';

/// Top-level factory: sendable to worker isolates.
Application _app() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/worker', (request) => '${Isolate.current.debugName}');
            // Ends the isolate as an error that ends it does: nothing closes
            // the server.
            router.get('/die', (request) async => Isolate.exit());
          },
        )
        .create();

/// The isolates of `APP_ISOLATES` on relic_native (#762): one native
/// server on the port, and what happens when one of them is lost.
void main() {
  final unavailable = nativeUnavailableReason();
  if (unavailable != null) {
    test('native workers', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }

  late MemoryHandler log;

  Future<(Supervisor, int)> start() async {
    // A port of its own: with port 0 each isolate would bind another.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    log = MemoryHandler();
    final supervisor = Supervisor(
      _app,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        engine: 'native',
        drainGrace: const Duration(milliseconds: 50),
        shutdownTimeout: const Duration(seconds: 10),
      ),
      logger: Logger(handlers: [log]),
    );
    addTearDown(supervisor.stop);
    await supervisor.start();
    return (supervisor, port);
  }

  /// The bodies of the answers to [count] requests for [path], on as many
  /// connections open at once: relic_native hands a new connection to the
  /// worker that has the fewest.
  Future<List<String>> get(int port, String path, {int count = 1}) async {
    final sockets = [
      for (var i = 0; i < count; i++) await Socket.connect('127.0.0.1', port),
    ];
    try {
      return await Future.wait([
        for (final socket in sockets)
          () async {
            socket.write(
              'GET $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
            );
            final text = await utf8.decoder
                .bind(socket)
                .join()
                .timeout(const Duration(seconds: 5));
            return text.split('\r\n\r\n').last;
          }(),
      ]);
    } finally {
      for (final socket in sockets) {
        socket.destroy();
      }
    }
  }

  test('both workers answer on one port, also after a rolling '
      'restart', () async {
    final (supervisor, port) = await start();
    Future<Set<String>> workers() async =>
        (await get(port, '/worker', count: 20)).toSet();
    const both = {'daravel-worker-0', 'daravel-worker-1'};
    expect(await workers(), both);
    final round = await supervisor.rollingRestart();
    expect(round.completed, isTrue, reason: round.summary);
    expect(await workers(), both);
    expect(
      log.records.map((record) => record.message),
      isNot(contains(contains('ended without closing'))),
    );
  });

  test('a worker lost: relic_native would go on handing it connections, so '
      'the server stops with exit code 1', () async {
    final (supervisor, port) = await start();
    unawaited(get(port, '/die').then((_) {}, onError: (Object _) {}));
    await supervisor.done.timeout(const Duration(seconds: 20));
    expect(supervisor.exitCode, 1);
    expect(
      log.records.map((record) => record.message),
      contains(contains('ended without closing the native engine')),
    );
  });

  for (final (store, held) in [('process', false), ('memory', true)]) {
    test(
      held
          ? 'APP_ISOLATES=auto with a store of one isolate: one serves'
          : 'APP_ISOLATES=auto: every isolate it came to answers',
      () async {
        final port = await freePort();
        final server = await Process.start(
          Platform.resolvedExecutable,
          [p.join('test', 'fixtures', 'auto_server.dart'), '$port'],
          environment: {
            'DARAVEL_ENGINE': 'native',
            'APP_ISOLATES': 'auto',
            'CACHE_STORE': store,
          },
        );
        final output = StringBuffer();
        addTearDown(() => printOnFailure('$output'));
        for (final stream in [server.stdout, server.stderr]) {
          stream.transform(utf8.decoder).listen(output.write);
        }
        int? code;
        final exited = server.exitCode.then((value) => code = value);
        addTearDown(() async {
          if (code == null) {
            server.kill(ProcessSignal.sigkill);
            await exited;
          }
        });
        final waited = Stopwatch()..start();
        while (!'$output'.contains('listening on')) {
          if (code != null || waited.elapsed > const Duration(minutes: 1)) {
            fail('it did not start, exit code $code:\n$output');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final first = (await get(port, '/worker')).single.split(' ');
        expect(first[1], 'native');
        final isolates = int.parse(first[2]);
        expect(isolates, held ? 1 : sizing.expected().isolates);
        // Connections enough for each: a new one goes to the isolate that
        // has the fewest.
        final answers = (await get(
          port,
          '/worker',
          count: isolates * 4,
        )).toSet();
        expect(answers, {
          if (isolates == 1)
            'main native 1'
          else
            for (var i = 0; i < isolates; i++)
              'daravel-worker-$i native $isolates',
        });
        server.kill();
        final ended = await exited.timeout(const Duration(seconds: 20));
        if (!Platform.isWindows) {
          expect(ended, 0, reason: '$output');
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
