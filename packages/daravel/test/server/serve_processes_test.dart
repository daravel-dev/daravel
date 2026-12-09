import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `Application.serveWith` with two processes, run as a project runs it
/// (fixtures/served_processes.dart): the children it starts are this same
/// script with the same arguments, a port among them.
void main() {
  final script = p.join('test', 'server', 'fixtures', 'served_processes.dart');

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
  Future<_Served> serve(int port) async {
    final directory = await Directory.systemTemp.createTemp('daravel_procs_');
    final process = await Process.start(
      Platform.resolvedExecutable,
      [script, '$port'],
      environment: {'SERVED_DIRECTORY': directory.path},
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
      await directory.delete(recursive: true);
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
}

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
