import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_reverb/commands.dart';
import 'package:daravel_reverb/daravel_reverb.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

final String secret = 's' * 32;

/// One directory for the process: a top-level initializer runs again in
/// every isolate, so `createTempSync` would give each worker its own (and
/// its own file cache, deaf to `reverb:restart`).
final String base = (Directory(
  '${Directory.systemTemp.path}${Platform.pathSeparator}daravel_reverb_cmd_$pid',
)..createSync(recursive: true)).path;

/// A project's application: top-level, so worker isolates can build it.
Application cmdApp() => cmdBuilder().create();

/// The supervisor `serveWith` started for [rollingApp], kept by a hook
/// (hooks run in the main isolate, which is the test's).
Supervisor? servedSupervisor;

/// [cmdApp] with a hook that keeps the supervisor, so a test can stop it,
/// and a file database (`serveWith` refuses an in-memory one with several
/// isolates).
Application rollingApp() =>
    cmdBuilder(database: '$base${Platform.pathSeparator}rolling.sqlite')
        .withSupervisorHook((_, supervisor) {
          servedSupervisor = supervisor;
          return null;
        })
        .create();

ApplicationBuilder cmdBuilder({String database = ':memory:'}) =>
    Application.configure(basePath: base)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': database,
          'METRICS_ENABLED': 'true',
          'QUEUE_SIGNAL_STORE': 'file',
          'REVERB_APP_ID': '42',
          'REVERB_APP_KEY': 'key-a',
          'REVERB_APP_SECRET': secret,
          'REVERB_DRAIN_SPREAD': '200ms',
        })
        .withLogLevel(LogLevel.critical)
        .withBroadcasting(authMiddleware: const [])
        .withReverb();

Application withoutReverb() =>
    Application.configure(basePath: base)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .create();

Application withoutBroadcasting() =>
    Application.configure(basePath: base)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withReverb()
        .create();

Future<int?> dartisan(
  List<String> args, [
  ApplicationFactory factory = cmdApp,
]) {
  final runner = CommandRunner<int>('dartisan', 'test');
  for (final command in reverbCommands) {
    runner.addCommand(command(factory));
  }
  return runner.run(args);
}

const String sample = '''
# HELP reverb_connections Open Pusher connections, by app and worker isolate.
# TYPE reverb_connections gauge
reverb_connections{app="42",worker="daravel-worker-0"} 3
reverb_connections{app="42",worker="daravel-worker-1"} 2
reverb_connections{app="7",worker="daravel-worker-0"} 1
reverb_channels{app="42",type="presence"} 2
reverb_channels{app="42",type="public"} 4
reverb_messages_total{app="42",direction="in"} 10
reverb_messages_total{app="42",direction="out"} 25
reverb_rejected_total{reason="connection_quota"} 1
coordinator_messages_total 99
''';

void main() {
  test('ReverbReport: fan-out percentiles, slow clients, rate limits', () {
    final report = ReverbReport.parse('''
reverb_connections{app="42",worker="daravel-worker-0"} 1
reverb_fanout_seconds_bucket{app="42",le="0.0005"} 10
reverb_fanout_seconds_bucket{app="42",le="0.001"} 90
reverb_fanout_seconds_bucket{app="42",le="0.005"} 99
reverb_fanout_seconds_bucket{app="42",le="+Inf"} 100
reverb_fanout_seconds_bucket{app="42",le="0.0005"} 0
reverb_rate_limited_total{app="42"} 4
realtime_slow_clients_total{transport="websocket"} 2
realtime_slow_clients_total{transport="sse"} 9
''');
    final fanout = report.fanout['42']!;
    expect(fanout.count, 100);
    expect(fanout.p50, 1.0);
    expect(fanout.p95, 5.0);
    expect(report.rateLimited, {'42': 4});
    expect(report.slowClients, 2);
    expect(report.workers, {'daravel-worker-0': 1});
    final json = (report.toJson()['apps']! as Map)['42']! as Map;
    expect(json['fanout'], {'p50_ms': 1.0, 'p95_ms': 5.0, 'count': 100});
    expect(ReverbReport.parse('').fanout, isEmpty);
  });

  test('ReverbReport: a value that is no finite number counts as 0, a '
      'histogram without a finite bucket is left out', () {
    final report = ReverbReport.parse('''
reverb_connections{app="42"} NaN
reverb_connections{app="7"} +Inf
reverb_connections{app="8"} 1e400
reverb_connections{app="9"} 3
reverb_fanout_seconds_bucket{app="42",le="+Inf"} 1
reverb_fanout_seconds_bucket{app="7",le="NaN"} 1
reverb_fanout_seconds_bucket{app="9",le="0.001"} NaN
reverb_fanout_seconds_bucket{app="9",le="0.005"} 1
reverb_fanout_seconds_bucket{app="9",le="+Inf"} 1
''');
    expect(report.apps, ['42', '7', '8', '9']);
    expect(report.connectionsOf('42'), 0);
    expect(report.connectionsOf('7'), 0);
    expect(report.connectionsOf('8'), 0);
    expect(report.connectionsOf('9'), 3);
    expect(report.fanout.keys, ['9']);
    expect(report.fanout['9']!.p50, 5.0);
  });

  test('ReverbReport reads the reverb series of /metrics', () {
    final report = ReverbReport.parse(sample);
    expect(report.apps, ['42', '7']);
    expect(report.connectionsOf('42'), 5);
    expect(report.connections['42'], {
      'daravel-worker-0': 3,
      'daravel-worker-1': 2,
    });
    final json = report.toJson();
    expect((json['apps']! as Map)['42'], {
      'connections': 5,
      'workers': {'daravel-worker-0': 3, 'daravel-worker-1': 2},
      'channels': {'presence': 2, 'public': 4},
      'messages_in': 10,
      'messages_out': 25,
      'rate_limited': 0,
    });
    expect(json['rejected'], {'connection_quota': 1});
    final table = report.table();
    expect(table, contains('App 42: 5 connections, 2 presence, 4 public'));
    expect(table, contains('daravel-worker-1'));
    expect(table, contains('Refused: connection_quota 1'));
    expect(ReverbReport.parse('').table(), contains('No Pusher'));
  });

  test('reverb:start needs withReverb() and a Pusher server', () async {
    expect(await dartisan(['reverb:start'], withoutReverb), 1);
    expect(await dartisan(['reverb:start'], withoutBroadcasting), 1);
    expect(
      () => dartisan(['reverb:start', '--isolates=0']),
      throwsA(isA<UsageException>()),
    );
  });

  test('reverb:start answering /broadcasting/auth needs APP_KEY in '
      'production; leaving it to the application does not (#350)', () async {
    Application production(String auth) => Application.configure(basePath: base)
        .withEnv({
          'APP_ENV': 'production',
          'DB_DATABASE': ':memory:',
          'REVERB_APP_ID': '42',
          'REVERB_APP_KEY': 'key-a',
          'REVERB_APP_SECRET': secret,
          'REVERB_SERVER_AUTH': auth,
        })
        .withLogLevel(LogLevel.critical)
        .withBroadcasting(authMiddleware: const [])
        .withReverb()
        .create();
    final out = _Capture();
    addTearDown(out.close);
    await expectLater(
      IOOverrides.runZoned(
        () => dartisan(['reverb:start', '--port=0'], () => production('local')),
        stdout: () => out,
      ),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('APP_KEY'),
        ),
      ),
    );
    expect('${out.text}', isNot(contains('Reverb: ws://')));

    // `app`: the Pusher server only, which REVERB_APP_SECRET signs.
    final app = production('app')..serveBroadcastingOnly();
    final port = Completer<int>();
    final served = app.serve(
      options: const ServeOptions(host: '127.0.0.1', port: 0),
      onStarted: (engine) {
        port.complete(engine.port);
        unawaited(engine.stop());
      },
    );
    expect(await port.future, greaterThan(0));
    await served;
    await app.shutdown();
  });

  test('reverb:start serves with dart:io, whatever DARAVEL_ENGINE says for '
      "the application's own server", () async {
    Application onNative() =>
        cmdBuilder().withEnv(const {'DARAVEL_ENGINE': 'native'}).create();
    final own = onNative();
    await own.boot();
    addTearDown(own.shutdown);
    expect(ServeOptions.fromEnv(own.env).engine, 'native');
    final reverb = reverbServer(onNative)();
    await reverb.boot();
    addTearDown(reverb.shutdown);
    expect(ServeOptions.fromEnv(reverb.env).engine, 'io');
  });

  test('reverb:restart puts the signal', () async {
    expect(await dartisan(['reverb:restart']), 0);
    final app = cmdApp();
    await app.boot();
    addTearDown(app.shutdown);
    final at = await app.container.make<QueueManager>().signalStore!.store.get(
      reverbRestartKey,
    );
    expect(at, isA<int>());
  });

  test('two isolates: stats per worker, and reverb:restart restarts the '
      'workers one at a time, the port accepting throughout', () async {
    final port = await freePort();
    servedSupervisor = null;
    // As `reverb:start` serves: the main isolate runs the hooks, Reverb's
    // watches the signal and rolls the workers.
    final served = Application.serveWith(
      reverbServer(rollingApp),
      host: '127.0.0.1',
      port: port,
      isolates: 2,
      embedQueue: false,
      embedScheduler: false,
      embedWorkers: const [],
      processes: 1,
    );
    Object? failed;
    var ended = false;
    unawaited(
      served.then(
        (_) => ended = true,
        onError: (Object error) {
          failed = error;
          ended = true;
        },
      ),
    );
    final up = DateTime.now().add(const Duration(seconds: 60));
    while (servedSupervisor == null && !ended && DateTime.now().isBefore(up)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(failed, isNull, reason: 'serveWith failed');
    final supervisor = servedSupervisor;
    if (supervisor == null) {
      fail('the supervisor hook did not run');
    }
    addTearDown(() async {
      await supervisor.stop();
      await served;
    });

    final sockets = <WebSocket>[];
    final closed = <Future<void>>[];
    addTearDown(() async {
      for (final s in sockets) {
        await s.close();
      }
    });
    for (var i = 0; i < 8; i++) {
      final socket = await WebSocket.connect(
        'ws://127.0.0.1:$port/app/key-a?protocol=7',
      );
      final done = Completer<void>();
      final established = Completer<void>();
      socket.listen((frame) {
        if ('$frame'.contains('connection_established') &&
            !established.isCompleted) {
          established.complete();
        }
      }, onDone: done.complete);
      await established.future.timeout(const Duration(seconds: 5));
      sockets.add(socket);
      closed.add(done.future);
    }

    // Each worker publishes its metrics to the coordinator every second;
    // /metrics, answered by either, merges them.
    final http = HttpClient();
    addTearDown(http.close);
    var report = ReverbReport.parse('');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (report.connectionsOf('42') < 8 &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      report = ReverbReport.parse(
        await http
            .getUrl(Uri.parse('http://127.0.0.1:$port/metrics'))
            .then((r) => r.close())
            .then(utf8.decodeStream),
      );
    }
    expect(report.connectionsOf('42'), 8);
    expect(report.connections['42'], hasLength(2));
    expect(
      await dartisan([
        'reverb:stats',
        '--url=http://127.0.0.1:$port/metrics',
        '--json',
      ]),
      0,
    );

    expect(await dartisan(['reverb:restart']), 0);
    // While the workers restart, one at a time, a new connection is
    // accepted at every moment: no retry.
    var allClosed = false;
    unawaited(Future.wait(closed).then((_) => allClosed = true));
    var accepted = 0;
    final rolled = DateTime.now().add(const Duration(seconds: 20));
    while (!allClosed && DateTime.now().isBefore(rolled)) {
      final probe = await WebSocket.connect(
        'ws://127.0.0.1:$port/app/key-a?protocol=7',
      ).timeout(const Duration(seconds: 5));
      expect(
        await probe.first.timeout(const Duration(seconds: 5)),
        contains('connection_established'),
      );
      accepted++;
      await probe.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(allClosed, isTrue, reason: 'every old connection was closed');
    expect(accepted, greaterThan(0));
    // Both workers came back without counting as crashes.
    final again = await WebSocket.connect(
      'ws://127.0.0.1:$port/app/key-a?protocol=7',
    );
    sockets.add(again);
    expect(
      await again.first.timeout(const Duration(seconds: 5)),
      contains('connection_established'),
    );
    await supervisor.stop();
    expect(await served, 0);
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// What a command writes to stdout.
final class _Capture implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> close() async {}

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}
