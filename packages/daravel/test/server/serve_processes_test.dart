import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// `Application.serveWith` with two processes, run as a project runs it
/// (fixtures/served_processes.dart, compiled once for all of them): the
/// children it starts are this same program with the same arguments, a port
/// among them.
void main() {
  late Directory programs;
  late String program;

  setUpAll(() async {
    programs = await Directory.systemTemp.createTemp('daravel_served_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'served_processes.dart'),
      programs,
    );
  });
  tearDownAll(() => deleteTempDirectory(programs));

  /// A port whose next one is free too, below every ephemeral range (see
  /// process_supervisor_test.dart).
  Future<int> freePort() async {
    final random = Random();
    while (true) {
      final port = 20000 + random.nextInt(12000);
      ServerSocket? first;
      try {
        first = await ServerSocket.bind('127.0.0.1', port);
        final second = await ServerSocket.bind('127.0.0.1', port + 1);
        await second.close();
        return port;
      } on SocketException {
        // Taken: try another pair.
      } finally {
        await first?.close();
      }
    }
  }

  /// The index of the child that answers on [port].
  Future<String?> which(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      return await () async {
        final request = await client.get('127.0.0.1', port, '/which');
        final response = await request.close();
        final body = await response.transform(utf8.decoder).join();
        return (jsonDecode(body) as Map<String, Object?>)['index'] as String?;
      }().timeout(const Duration(seconds: 10));
    } finally {
      client.close(force: true);
    }
  }

  /// Starts the fixture on [port] and returns once it says its two
  /// processes listen, or fails with what it printed when it exits first.
  /// [refusing] arguments, it has the port from its environment.
  Future<_Served> serve(int port, {bool refusing = false}) async {
    final directory = await Directory.systemTemp.createTemp('daravel_procs_');
    final process = await Process.start(
      Platform.resolvedExecutable,
      [program, if (!refusing) '$port'],
      environment: {
        'SERVED_DIRECTORY': directory.path,
        if (refusing) 'SERVED_PORT': '$port',
      },
    );
    final served = _Served(process);
    // A child has the parent's stdin as its lifeline: killing the parent
    // ends the children too. Not once it has exited: its pid may belong to
    // another process by then.
    addTearDown(() async {
      if (served.exitCode == null) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(seconds: 20));
      }
      // The children leave once they see the parent gone.
      await Future<void>.delayed(const Duration(seconds: 1));
      await deleteTempDirectory(directory);
    });
    await Future.any([
      served.listening.future,
      process.exitCode.then(
        (code) => fail(
          'the server exited ($code) before its processes listened:\n'
          '${served.output.join('\n')}',
        ),
      ),
    ]).timeout(
      const Duration(seconds: 240),
      onTimeout: () => fail('not listening:\n${served.output.join('\n')}'),
    );
    return served;
  }

  test(
    'each child serves on its own port, whatever port serveWith was given',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final served = await serve(port);
      expect(await which(port), '0');
      expect(await which(port + 1), '1');
      expect(
        served.output.where((line) => line.contains('restarting')),
        isEmpty,
        reason: 'no child exited:\n${served.output.join('\n')}',
      );
    },
  );

  test(
    'a server that refuses arguments starts its children with those it '
    'chose for them',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final served = await serve(port, refusing: true);
      expect(await which(port), '0');
      expect(await which(port + 1), '1');
      expect(
        served.output.where((line) => line.contains('takes no arguments')),
        isEmpty,
        reason: served.output.join('\n'),
      );
    },
  );

  test(
    'after SIGTERM each child ends once it has stopped serving',
    testOn: '!windows',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final served = await serve(port);
      final stopwatch = Stopwatch()..start();
      served.process.kill(ProcessSignal.sigterm);
      // The fixture's SHUTDOWN_TIMEOUT is 10 s: a child that does not end
      // by itself is killed 12 s after the signal.
      final code = await served.process.exitCode.timeout(
        const Duration(seconds: 60),
        onTimeout: () => fail('still running:\n${served.output.join('\n')}'),
      );
      stopwatch.stop();
      expect(code, 0, reason: served.output.join('\n'));
      expect(
        served.output.where((line) => line.contains('did not stop in time')),
        isEmpty,
        reason:
            'stopped after ${stopwatch.elapsed}:\n'
            '${served.output.join('\n')}',
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
      for (final target in [port, port + 1]) {
        await expectLater(
          which(target),
          throwsA(isA<SocketException>()),
          reason: 'nothing listens on $target any more',
        );
      }
    },
  );

  test(
    'a child still ends when its supervisor is killed outright',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final served = await serve(port);
      // No signal handler runs: TerminateProcess on Windows, SIGKILL here.
      served.process.kill(ProcessSignal.sigkill);
      await served.process.exitCode.timeout(const Duration(seconds: 20));
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      for (final target in [port, port + 1]) {
        while (true) {
          // A connection, not a request: a child that logged a request
          // would fail on its broken stdout and end for that reason alone.
          // Every way through the catches below that goes on is a reset.
          var last = 'reset';
          try {
            final socket = await Socket.connect(
              '127.0.0.1',
              target,
              timeout: const Duration(seconds: 5),
            );
            socket.destroy();
            last = 'connected';
          } on SocketException catch (error) {
            if (!_isReset(error.osError)) {
              break; // Refused: the child is gone.
            }
          } on OSError catch (error) {
            // What SO_ERROR gave once the connection was under way comes
            // as a bare OSError, not a SocketException: a refusal, or a
            // reset when the child closed its listening socket while this
            // connection waited to be accepted (it is stopping). After a
            // reset, ask again until the port refuses.
            if (_isRefusal(error)) {
              break; // Refused: the child is gone.
            }
            if (!_isReset(error)) {
              rethrow;
            }
          }
          if (DateTime.now().isAfter(deadline)) {
            fail(
              'the child on port $target outlived its supervisor '
              '(last probe: $last):\n'
              '${served.output.join('\n')}',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    },
  );
}

/// Whether [error] is a reset (ECONNRESET on Linux, macOS and Windows): a
/// socket listened on the port when the connection was made, and closed
/// before accepting it.
bool _isReset(OSError? error) =>
    const {104, 54, 10054}.contains(error?.errorCode);

/// Whether [error] is a refusal (ECONNREFUSED on Linux, macOS and Windows):
/// nothing listens on the port.
bool _isRefusal(OSError error) =>
    const {111, 61, 10061}.contains(error.errorCode);

/// The fixture's process and the lines it printed.
final class _Served {
  _Served(this.process) {
    void line(String line) {
      output.add(line);
      if (line.contains('2 processes listening on') && !listening.isCompleted) {
        listening.complete();
      }
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(line);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(line);
    unawaited(process.exitCode.then((code) => exitCode = code));
  }

  final Process process;
  final List<String> output = [];
  final Completer<void> listening = Completer<void>();
  int? exitCode;
}
