import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// write_outcome_server.dart running as a process of its own.
final class ServerProcess {
  ServerProcess._(this._process, this._scratch, this.port) {
    unawaited(_process.exitCode.then((code) => endedWith = code));
    _process.stderr.transform(utf8.decoder).listen(errorOutput.write);
  }

  final Process _process;
  final Directory _scratch;

  /// The port its server listens on.
  final int port;

  /// What it wrote to its error output.
  final StringBuffer errorOutput = StringBuffer();

  /// The code it ended with, null while it runs.
  int? endedWith;

  /// Whether the process is up.
  bool get running => endedWith == null;

  /// Compiles the server once to a kernel file (as
  /// websocket_guard_memory_test does, so starting it takes no second
  /// compile) and starts it with [arguments].
  static Future<ServerProcess> start([
    List<String> arguments = const <String>[],
  ]) async {
    final scratch = Directory.systemTemp.createTempSync('daravel_write_proc_');
    try {
      final dill = '${scratch.path}${Platform.pathSeparator}server.dill';
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        'test/http/support/write_outcome_server.dart',
        '-o',
        dill,
      ]);
      if (compiled.exitCode != 0) {
        throw StateError('Could not compile the server: ${compiled.stderr}');
      }
      final process = await Process.start(Platform.resolvedExecutable, [
        dill,
        ...arguments,
      ]);
      final lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      final ready = () async {
        while (await lines.moveNext()) {
          if (lines.current.startsWith('PORT ')) {
            return int.parse(lines.current.substring(5));
          }
        }
        throw StateError('The server ended before it listened.');
      }();
      final int port;
      try {
        port = await ready.timeout(const Duration(seconds: 120));
      } on Object {
        process.kill();
        rethrow;
      }
      // Whatever else it prints is read and dropped.
      unawaited(() async {
        while (await lines.moveNext()) {}
      }());
      return ServerProcess._(process, scratch, port);
    } on Object {
      scratch.deleteSync(recursive: true);
      rethrow;
    }
  }

  /// Waits, at most [limit], for the process to end by itself.
  Future<int?> ended({Duration limit = const Duration(seconds: 30)}) async {
    final deadline = DateTime.now().add(limit);
    while (endedWith == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return endedWith;
  }

  /// Stops the process if it is up and removes its kernel file.
  Future<void> dispose() async {
    try {
      if (running) {
        _process.kill();
        await _process.exitCode;
      }
    } finally {
      if (_scratch.existsSync()) {
        _scratch.deleteSync(recursive: true);
      }
    }
  }
}
