import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'raw_exchange.dart';

/// The [lines] a server process wrote; with [repeats], each log line once.
///
/// On Windows a line can arrive twice although it was written once, when
/// several isolates write at the same time: Dart 3.14 starts a child with an
/// overlapped pipe as its stdout, a write to it can then be reported as 0
/// bytes, and the VM writes the same bytes again. Dart 3.15 no longer starts
/// a child that way (dart-lang/sdk 533ccd88b17e). With [repeats] a record the
/// framework logged twice looks the same, so it is only for a server of
/// several isolates on Windows under Dart 3.14: everywhere else such a record
/// still counts twice.
List<String> linesWritten(List<String> lines, {required bool repeats}) {
  if (!repeats) {
    return lines;
  }
  final seen = <String>{};
  return [
    for (final line in lines)
      // Records carry their time; equal ones are taken for one.
      if (!line.startsWith('{') || seen.add(line)) line,
  ];
}

/// A server of test/http/support running as a process of its own.
final class ServerProcess {
  ServerProcess._(this._process, this._scratch, this.port, this.arguments) {
    unawaited(_process.exitCode.then((code) => endedWith = code));
    _process.stderr.transform(utf8.decoder).listen(errorOutput.write);
  }

  final Process _process;
  final Directory _scratch;

  /// The port its server listens on.
  final int port;

  /// What it was started with, the port given as first argument left out.
  final List<String> arguments;

  /// What it wrote to its error output.
  final StringBuffer errorOutput = StringBuffer();

  /// The lines it wrote to its output after it listened.
  final List<String> output = <String>[];

  /// The code it ended with, null while it is up.
  int? endedWith;

  /// Whether the process is up.
  bool get running => endedWith == null;

  /// The kernel files of the scripts started so far: a test file compiles a
  /// script once, however many servers it starts.
  static final Map<String, Future<Uint8List>> _kernels = {};

  static Future<Uint8List> _compile(String script) async {
    final directory = Directory.systemTemp.createTempSync('daravel_kernel_');
    try {
      final dill = File('${directory.path}/server.dill');
      final compiled = await Process.run(Platform.resolvedExecutable, [
        ...['compile', 'kernel', script, '-o', dill.path],
      ]);
      if (compiled.exitCode != 0) {
        throw StateError('Could not compile $script: ${compiled.stderr}');
      }
      return await dill.readAsBytes();
    } finally {
      directory.deleteSync(recursive: true);
    }
  }

  /// Starts [script], compiled to a kernel file of the server's own, with
  /// [arguments].
  ///
  /// The server tells its port with a line `PORT <port>`. One that cannot
  /// (an application served by `Application.serveWith`) gets, when
  /// [givenPort], a free port as its first argument, and is ready once
  /// `GET /ok` is answered; [onPort] is that port when the caller chose
  /// it. Every server finds a directory of its own in the environment
  /// variable `SERVED_DIRECTORY`.
  static Future<ServerProcess> start({
    String script = 'test/http/support/write_outcome_server.dart',
    List<String> arguments = const <String>[],
    List<String> vmArguments = const <String>[],
    Map<String, String> environment = const <String, String>{},
    bool givenPort = false,
    int? onPort,
  }) async {
    final scratch = Directory.systemTemp.createTempSync('daravel_write_proc_');
    try {
      final dill = '${scratch.path}${Platform.pathSeparator}server.dill';
      await File(dill)
          .writeAsBytes(await (_kernels[script] ??= _compile(script)));
      var given = onPort;
      if (givenPort && given == null) {
        final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        given = free.port;
        await free.close();
      }
      final process = await Process.start(
        Platform.resolvedExecutable,
        [...vmArguments, dill, if (given != null) '$given', ...arguments],
        environment: {'SERVED_DIRECTORY': scratch.path, ...environment},
      );
      final lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      final ServerProcess started;
      try {
        if (given == null) {
          final port = await () async {
            while (await lines.moveNext()) {
              if (lines.current.startsWith('PORT ')) {
                return int.parse(lines.current.substring(5));
              }
            }
            throw StateError('The server ended before it listened.');
          }().timeout(const Duration(seconds: 120));
          started = ServerProcess._(process, scratch, port, arguments);
        } else {
          started = ServerProcess._(process, scratch, given, arguments);
        }
      } on Object {
        process.kill();
        rethrow;
      }
      unawaited(() async {
        while (await lines.moveNext()) {
          started.output.add(lines.current);
        }
      }());
      if (given != null) {
        final deadline = DateTime.now().add(const Duration(seconds: 120));
        while (true) {
          if (!started.running) {
            throw StateError(
              'The server ended with ${started.endedWith} before it '
              'listened: ${started.errorOutput}',
            );
          }
          try {
            final answer = await exchange(
              given,
              'GET /ok',
              ceiling: const Duration(seconds: 2),
            );
            if (answer.status == 200) {
              break;
            }
          } on SocketException {
            // Not listening yet.
          }
          if (DateTime.now().isAfter(deadline)) {
            process.kill();
            throw StateError('The server did not listen within 120 s.');
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      return started;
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

  /// Stops the process if it is up and removes its directory.
  Future<void> dispose() async {
    try {
      if (running) {
        _process.kill();
        await _process.exitCode;
      }
    } finally {
      // A file the process held open goes a moment after it.
      for (var i = 0; _scratch.existsSync(); i++) {
        try {
          _scratch.deleteSync(recursive: true);
        } on FileSystemException {
          if (i == 50) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }
  }
}
