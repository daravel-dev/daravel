@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart' show ServeOptions;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// #447: a server of two processes (fixtures/swap_server.dart) swapped to
/// new code with `SIGHUP` while clients keep sending requests through a
/// proxy that balances over both banks of ports, checking `/up/ready` as
/// Caddy's active health checks do, and trying the next server only when
/// the connection is refused (a dial error, as Caddy and nginx retry).
/// Not one request fails, slow ones in flight during the drain included:
/// the new generation takes requests once it is ready, the old one
/// drains. A swap to code that never gets ready rolls back, and the
/// clients see nothing of it.
void main() =>
    swapUnderLoad(p.join('test', 'server', 'fixtures', 'swap_server.dart'));

/// The tests, of the server [script] runs with [environment] added;
/// [banner] is a line it logs when it listens, for the engine
/// `package:daravel_native` runs this on (#762). [compiled] is false for a
/// script whose packages have a build hook: a kernel file has no native
/// library.
void swapUnderLoad(
  String script, {
  Map<String, String> environment = const {},
  String? banner,
  bool compiled = true,
}) {
  // Below the ports of all other tests (support/free_port.dart): nobody listens
  // on the second bank until the swap, and the proxy asks there all the time. A
  // server of a test beside this one that took such a port was ready, and
  // answered `/version` with a 404.
  Future<int> freePorts() async {
    final random = Random();
    while (true) {
      final port = 12000 + random.nextInt(4996);
      final bound = <ServerSocket>[];
      try {
        for (var i = 0; i < 4; i++) {
          bound.add(await ServerSocket.bind('127.0.0.1', port + i));
        }
        return port;
      } on SocketException {
        // Taken: try another.
      } finally {
        for (final socket in bound) {
          await socket.close();
        }
      }
    }
  }

  test(
    'a swap under load fails no request, and a swap to code that is not '
    'ready rolls back',
    timeout: const Timeout(Duration(minutes: 10)),
    () async {
      final directory = await Directory.systemTemp.createTemp('daravel_swap_');
      final version = File(p.join(directory.path, 'version'))
        ..writeAsStringSync('1');
      final port = await freePorts();
      final program = compiled
          ? await compileProgram(script, directory)
          : script;
      final server = await Process.start(
        Platform.resolvedExecutable,
        [program, '$port'],
        environment: {'SERVED_DIRECTORY': directory.path, ...environment},
      );
      final output = <String>[];
      final lines = StreamController<String>.broadcast();
      addTearDown(lines.close);
      for (final stream in [server.stdout, server.stderr]) {
        stream.transform(utf8.decoder).transform(const LineSplitter()).listen((
          line,
        ) {
          output.add(line);
          lines.add(line);
        });
      }
      var exited = false;
      unawaited(server.exitCode.then((_) => exited = true));
      addTearDown(() async {
        if (!exited) {
          server.kill(ProcessSignal.sigkill);
          await server.exitCode.timeout(const Duration(seconds: 20));
        }
        await deleteTempDirectory(directory);
      });

      Future<String> logged(String text, Duration within) async {
        if (output.any((line) => line.contains(text))) {
          return output.lastWhere((line) => line.contains(text));
        }
        return Future.any([
          lines.stream.firstWhere((line) => line.contains(text)),
          server.exitCode.then<String>(
            (code) => fail(
              'the server exited ($code) before "$text":\n'
              '${output.join('\n')}',
            ),
          ),
        ]).timeout(
          within,
          onTimeout: () =>
              fail('no "$text" within $within:\n${output.join('\n')}'),
        );
      }

      await logged('processes listening', const Duration(minutes: 4));
      if (banner != null) {
        // That line is the parent's and this one its children's: they answer
        // before they log it, and nothing orders the lines of two processes.
        await logged(banner, const Duration(minutes: 1));
      }
      final proxy = await _Proxy.start([for (var i = 0; i < 4; i++) port + i]);
      addTearDown(proxy.close);

      final load = _Load(proxy.port);
      final running = load.run(clients: 4);
      await load.until((seen) => seen.contains('1'));
      // Slow requests, some in flight while the old generation drains.
      final slow = _Load(proxy.port, path: '/slow');
      final slowRunning = slow.run(clients: 2);
      await slow.until((seen) => seen.contains('1'));

      // New code at the launcher's path, then SIGHUP.
      version.writeAsStringSync('2');
      // On a slow runner the new processes can miss the 30 seconds they have
      // to get ready under the load: the swap rolls back, as it should, and
      // is asked for again.
      for (var attempt = 1; ; attempt++) {
        output.removeWhere((line) => line.contains(_rolledBack));
        server.kill(ProcessSignal.sighup);
        final outcome = await Future.any([
          logged('Swapped to generation 1', const Duration(minutes: 2)),
          logged(_rolledBack, const Duration(minutes: 2)),
        ]);
        if (outcome.contains('Swapped to generation 1')) {
          break;
        }
        if (attempt == 3 || !outcome.contains('was not ready')) {
          fail('$outcome\n${output.join('\n')}');
        }
      }
      output.removeWhere((line) => line.contains(_rolledBack));
      await slow.until((seen) => seen.contains('2'));
      slow.stop();
      await slowRunning;
      load.seen.clear();
      await load.until((seen) => seen.contains('2'));
      // The proxy's next checks see the old bank down: from then on only
      // the new generation answers.
      await load.answered(40);
      load.seen.clear();
      await load.answered(40);
      expect(load.seen, {'2'}, reason: 'only the new generation answers');
      // The old bank is closed.
      for (final old in [port, port + 1]) {
        await expectLater(
          Socket.connect('127.0.0.1', old),
          throwsA(isA<SocketException>()),
        );
      }

      // Code that never gets ready: rolled back, the clients unaware.
      version.writeAsStringSync('unready');
      server.kill(ProcessSignal.sighup);
      final rolledBack = await logged(_rolledBack, const Duration(minutes: 4));
      expect(
        rolledBack,
        matches(RegExp('port ($port|${port + 1}) was not ready')),
      );
      load.seen.clear();
      await load.answered(40);
      expect(load.seen, {'2'});

      load.stop();
      await running;
      for (final clients in [load, slow]) {
        expect(
          clients.failures,
          isEmpty,
          reason:
              '${clients.path}: ${clients.failures.length} of '
              '${clients.requests} failed',
        );
      }
      expect(load.requests, greaterThan(100));
      expect(slow.requests, greaterThan(4));

      server.kill(ProcessSignal.sigterm);
      expect(await server.exitCode.timeout(const Duration(seconds: 30)), 0);
    },
  );

  test(
    'SIGHUP swaps a server whose stdin is /dev/null, as systemd and '
    'docker run start it',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      final directory = await Directory.systemTemp.createTemp('daravel_swap_');
      File(p.join(directory.path, 'version')).writeAsStringSync('1');
      final port = await freePorts();
      final program = compiled
          ? await compileProgram(script, directory)
          : script;
      // Process.start gives a pipe, which nobody takes for a terminal.
      final server = await Process.start(
        '/bin/sh',
        [
          '-c',
          r'exec "$0" "$@" </dev/null',
          Platform.resolvedExecutable,
          program,
          '$port',
        ],
        environment: {'SERVED_DIRECTORY': directory.path, ...environment},
      );
      final output = StringBuffer();
      for (final stream in [server.stdout, server.stderr]) {
        stream.transform(utf8.decoder).listen(output.write);
      }
      int? code;
      unawaited(server.exitCode.then((value) => code = value));
      addTearDown(() async {
        if (code == null) {
          server.kill(ProcessSignal.sigkill);
          await server.exitCode.timeout(const Duration(seconds: 20));
        }
        await deleteTempDirectory(directory);
      });

      Future<void> logged(String text) async {
        final waited = Stopwatch()..start();
        while (!'$output'.contains(text)) {
          if (code != null || waited.elapsed > const Duration(minutes: 2)) {
            fail('no "$text", exit code $code:\n$output');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      await logged('processes listening');
      server.kill(ProcessSignal.sighup);
      await logged('Swapped to generation 1');
      server.kill(ProcessSignal.sigterm);
      expect(await server.exitCode.timeout(const Duration(seconds: 30)), 0);
    },
  );
}

/// What the supervisor logs when a new generation did not get ready.
const String _rolledBack = 'Swap rolled back';

/// A balancer over [upstreams] as Caddy's `reverse_proxy` with
/// `health_uri /up/ready` and `lb_try_duration`: requests go to the
/// upstreams whose readiness answered 200 at the last check (every
/// 200 ms), and a request whose connection is refused is tried on the
/// next one, as Caddy and nginx retry a dial error. Each request has a
/// connection of its own; one cut after it was sent is a 502, which the
/// clients count as a failure. But a server that stops closes a connection
/// that has said nothing for its `drainGrace`: when this process was held up
/// for as long between connecting and sending, it was a proxy that came too
/// late, and the request is tried on the next one too.
final class _Proxy {
  _Proxy._(this._server, this.upstreams);

  static Future<_Proxy> start(List<int> upstreams) async {
    final proxy = _Proxy._(await HttpServer.bind('127.0.0.1', 0), upstreams);
    await proxy._check();
    proxy._checks = Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => unawaited(proxy._check()),
    );
    proxy._server.listen(proxy._handle);
    return proxy;
  }

  final HttpServer _server;
  final List<int> upstreams;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2);
  final HttpClient _checker = HttpClient()
    ..connectionTimeout = const Duration(seconds: 1)
    ..idleTimeout = Duration.zero;
  Timer? _checks;
  Set<int> _healthy = {};
  bool _checking = false;
  int _next = 0;

  int get port => _server.port;

  Future<void> _check() async {
    if (_checking) {
      return;
    }
    _checking = true;
    try {
      final healthy = <int>{};
      await Future.wait([
        for (final upstream in upstreams)
          () async {
            try {
              final request = await _checker
                  .get('127.0.0.1', upstream, '/up/ready')
                  .timeout(const Duration(seconds: 1));
              final response = await request.close().timeout(
                const Duration(seconds: 2),
              );
              await response.drain<void>();
              if (response.statusCode == HttpStatus.ok) {
                healthy.add(upstream);
              }
            } on Object {
              // Down.
            }
          }(),
      ]);
      _healthy = healthy;
    } finally {
      _checking = false;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    for (var attempt = 0; attempt < 40; attempt++) {
      final candidates = [
        for (final upstream in upstreams)
          if (_healthy.contains(upstream)) upstream,
      ];
      if (candidates.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        continue;
      }
      final upstream = candidates[_next++ % candidates.length];
      final HttpClientRequest forward;
      final silent = Stopwatch()..start();
      try {
        forward = await _client.get('127.0.0.1', upstream, request.uri.path);
      } on OSError {
        // No IOException: macOS says so of a connection that was reset.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      } on SocketException {
        // Not connected (refused): the next server.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      }
      forward.persistentConnection = false;
      try {
        final answer = forward.close();
        silent.stop();
        final response = await answer;
        final body = await response.fold<List<int>>(
          <int>[],
          (all, chunk) => all..addAll(chunk),
        );
        request.response
          ..statusCode = response.statusCode
          ..add(body);
        await request.response.close();
        return;
      } on IOException catch (error) {
        if (silent.elapsed >= const ServeOptions().drainGrace) {
          continue;
        }
        // Cut after it was sent: a proxy does not send it again.
        request.response
          ..statusCode = HttpStatus.badGateway
          ..write('cut by $upstream: $error');
        await request.response.close();
        return;
      }
    }
    request.response.statusCode = HttpStatus.badGateway;
    await request.response.close();
  }

  Future<void> close() async {
    _checks?.cancel();
    _client.close(force: true);
    _checker.close(force: true);
    await _server.close(force: true);
  }
}

/// Clients sending `GET` [path] one after the other until [stop], with a
/// short pause: without one they take every processor of a small runner from
/// the generation that starts.
final class _Load {
  _Load(this.port, {this.path = '/version'});

  final int port;
  final String path;

  /// The requests answered with 200.
  int answers = 0;
  final Set<String> seen = <String>{};
  final List<String> failures = <String>[];
  int requests = 0;
  bool _stopped = false;

  void stop() => _stopped = true;

  Future<void> run({required int clients}) =>
      Future.wait([for (var i = 0; i < clients; i++) _client()]);

  Future<void> _client() async {
    final client = HttpClient();
    try {
      while (!_stopped) {
        requests++;
        try {
          final request = await client.get('127.0.0.1', port, path);
          final response = await request.close();
          final body = await response.transform(utf8.decoder).join();
          if (response.statusCode != 200) {
            failures.add('${response.statusCode}: $body');
            continue;
          }
          seen.add('${(jsonDecode(body) as Map<String, Object?>)['version']}');
          answers++;
        } on Object catch (error) {
          failures.add('$error');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    } finally {
      client.close(force: true);
    }
  }

  /// Waits for [count] more answers.
  Future<void> answered(int count) {
    final target = answers + count;
    return until((_) => answers >= target);
  }

  Future<void> until(bool Function(Set<String> seen) done) async {
    final deadline = DateTime.now().add(const Duration(minutes: 2));
    while (!done(seen)) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the load never saw it; seen: $seen, failures: $failures');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
