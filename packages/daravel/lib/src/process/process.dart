import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import '../foundation/exceptions.dart';

/// Which stream a line of a process's output came from.
enum ProcessOutputType {
  /// Standard output.
  stdout,

  /// Standard error.
  stderr,
}

/// A finished command (`Illuminate\Process\ProcessResult`).
final class ProcessResultData {
  /// The result of a finished process.
  const ProcessResultData({
    this.command = const <String>[],
    this.exitCode = 0,
    this.output = '',
    this.errorOutput = '',
  });

  /// The command and its arguments.
  final List<String> command;

  /// The exit code.
  final int exitCode;

  /// Everything written to stdout.
  final String output;

  /// Everything written to stderr.
  final String errorOutput;

  /// Whether the exit code is 0.
  bool get successful => exitCode == 0;

  /// Whether the exit code is not 0.
  bool get failed => !successful;

  /// Whether stdout contains [text].
  bool seeInOutput(String text) => output.contains(text);

  /// Whether stderr contains [text].
  bool seeInErrorOutput(String text) => errorOutput.contains(text);

  /// This result, or a [ProcessFailedException] when the command failed.
  ProcessResultData throwIfFailed() {
    if (failed) {
      throw ProcessFailedException(this);
    }
    return this;
  }
}

/// Thrown by `throw()` when the process failed.
final class ProcessFailedException extends DaravelException {
  /// The failed [result].
  ProcessFailedException(this.result)
    : super(
        'The command "${result.command.join(' ')}" failed with exit code '
        '${result.exitCode}.',
      );

  /// The failed process's result.
  final ProcessResultData result;
}

/// The process ran past its timeout and was killed.
final class ProcessTimedOutException extends DaravelException {
  /// [command] ran past [timeout].
  ProcessTimedOutException(this.command, this.timeout)
    : super(
        'The command "${command.join(' ')}" exceeded the timeout of '
        '${timeout.inSeconds} seconds.',
      );

  /// The command.
  final List<String> command;

  /// The timeout it passed.
  final Duration timeout;
}

/// Answers commands inside [Process.fake], and records them.
final class ProcessFake {
  /// A fake answering commands with the stubs given.
  ProcessFake(this._stubs);

  final Map<String, ProcessResultData> _stubs;

  /// Each command run, in order.
  final List<List<String>> recorded = <List<String>>[];

  static RegExp _pattern(String pattern) =>
      RegExp('^${pattern.split('*').map(RegExp.escape).join('.*')}\$');

  ProcessResultData _answer(List<String> command) {
    recorded.add(command);
    final line = command.join(' ');
    for (final MapEntry(:key, :value) in _stubs.entries) {
      if (_pattern(key).hasMatch(line)) {
        return ProcessResultData(
          command: command,
          exitCode: value.exitCode,
          output: value.output,
          errorOutput: value.errorOutput,
        );
      }
    }
    return ProcessResultData(command: command);
  }

  /// How many recorded commands match [pattern], where `*` is anything.
  int ran(String pattern) {
    final matcher = _pattern(pattern);
    return recorded.where((c) => matcher.hasMatch(c.join(' '))).length;
  }
}

/// `Process::run()`, `pipe()`, `pool()` and `fake()`.
///
/// Import `package:daravel/process.dart` for it: the full barrel leaves it
/// out, or every file that also uses `dart:io`'s `Process` would stop
/// compiling.
abstract final class Process {
  static final Object _fakeKey = Object();

  static ProcessFake? get _fake => Zone.current[_fakeKey] as ProcessFake?;

  /// How long the output of a command that has ended may stay silent before
  /// it counts as read to its end, though something the command left running
  /// still holds it open.
  static const Duration _silence = Duration(seconds: 1);

  /// Runs [command] with no shell, so its arguments need no escaping.
  ///
  /// [timeout] is for all of it: writing [input], the run, and reading the
  /// output. A command still running then is killed and a
  /// [ProcessTimedOutException] thrown. An error [onOutput] throws ends the command too, and this call
  /// with that error.
  ///
  /// Output is read as UTF-8; bytes that are not become U+FFFD. For binary
  /// output let the command write a file, or use `dart:io`. A process the
  /// command leaves running in the background does not hold this call up:
  /// a second after the command has ended and the output gone silent, or at
  /// the [timeout] when it does not, the output is read no further.
  static Future<ProcessResultData> run(
    List<String> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout = const Duration(seconds: 60),
    String? input,
    void Function(ProcessOutputType type, String chunk)? onOutput,
  }) => _run(
    command,
    workingDirectory: workingDirectory,
    environment: environment,
    timeout: timeout,
    input: input == null ? null : utf8.encode(input),
    onOutput: onOutput,
  );

  /// [run] with the bytes of the [input]; [bytes] gets those of stdout.
  static Future<ProcessResultData> _run(
    List<String> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout,
    List<int>? input,
    void Function(ProcessOutputType type, String chunk)? onOutput,
    BytesBuilder? bytes,
  }) async {
    final fake = _fake;
    if (fake != null) {
      return fake._answer(command);
    }
    if (command.isEmpty) {
      throw ArgumentError.value(command, 'command', 'Empty command');
    }
    final process = await io.Process.start(
      command.first,
      command.sublist(1),
      workingDirectory: workingDirectory,
      environment: environment,
    );
    // The exit code once the output is read, or the first error.
    final over = Completer<int>();
    void fail(Object error, StackTrace stackTrace) {
      if (!over.isCompleted) {
        over.completeError(error, stackTrace);
      }
    }

    int? exitCode;
    var open = 2;
    Timer? silence;
    // Past the timeout; a command that has ended by then did so in time.
    var late = false;
    final deadline = timeout == null
        ? null
        : Timer(timeout, () {
            if (exitCode == null) {
              fail(
                ProcessTimedOutException(command, timeout),
                StackTrace.current,
              );
            }
            late = true;
          });
    // After the exit, each chunk, and the end of either stream.
    void proceed() {
      final code = exitCode;
      if (code == null || over.isCompleted) {
        return;
      }
      if (open == 0) {
        over.complete(code);
      } else if (!late) {
        silence?.cancel();
        silence = Timer(_silence, () {
          if (!over.isCompleted) {
            over.complete(code);
          }
        });
      }
    }

    StreamSubscription<String> collect(
      Stream<List<int>> stream,
      StringBuffer buffer,
      ProcessOutputType type,
    ) => stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (chunk) {
            buffer.write(chunk);
            try {
              onOutput?.call(type, chunk);
            } on Object catch (error, stackTrace) {
              fail(error, stackTrace);
            }
            proceed();
          },
          onError: fail,
          onDone: () {
            open--;
            proceed();
          },
        );
    final output = StringBuffer();
    final errorOutput = StringBuffer();
    final reading = [
      collect(
        bytes == null
            ? process.stdout
            : process.stdout.map((chunk) {
                bytes.add(chunk);
                return chunk;
              }),
        output,
        ProcessOutputType.stdout,
      ),
      collect(process.stderr, errorOutput, ProcessOutputType.stderr),
    ];
    process.exitCode.then((code) {
      exitCode = code;
      proceed();
    }).ignore();
    // Not awaited: a command may read its input late, or exit without
    // reading it all (`head -n 1`). A broken pipe is not a failure of this
    // call, the exit code says how it went.
    process.stdin.done.ignore();
    if (input != null) {
      process.stdin.add(input);
    }
    process.stdin.close().ignore();
    try {
      return ProcessResultData(
        command: command,
        exitCode: await over.future,
        output: output.toString(),
        errorOutput: errorOutput.toString(),
      );
    } on Object {
      process.kill(io.ProcessSignal.sigkill);
      rethrow;
    } finally {
      deadline?.cancel();
      silence?.cancel();
      for (final subscription in reading) {
        subscription.cancel().ignore();
      }
    }
  }

  /// Runs the commands one after another, each reading the output of the
  /// one before, byte for byte. It stops at the first failure and answers
  /// that result. [timeout] is for each command, as in [run].
  static Future<ProcessResultData> pipe(
    List<List<String>> commands, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout = const Duration(seconds: 60),
  }) async {
    if (commands.isEmpty) {
      throw ArgumentError.value(commands, 'commands', 'Empty pipe');
    }
    ProcessResultData? previous;
    List<int>? input;
    for (final command in commands) {
      final bytes = BytesBuilder(copy: false);
      previous = await _run(
        command,
        workingDirectory: workingDirectory,
        environment: environment,
        timeout: timeout,
        input: input,
        bytes: bytes,
      );
      input = bytes.takeBytes();
      if (previous.failed) {
        break;
      }
    }
    return previous!;
  }

  /// Runs [commands] at the same time, at most [concurrency] of them, and
  /// answers their results in the order given. [timeout] is for each
  /// command, as in [run].
  static Future<List<ProcessResultData>> pool(
    List<List<String>> commands, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout = const Duration(seconds: 60),
    int concurrency = 4,
  }) async {
    if (concurrency < 1) {
      throw RangeError.range(concurrency, 1, null, 'concurrency');
    }
    final results = List<ProcessResultData?>.filled(commands.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < commands.length) {
        final index = next++;
        results[index] = await run(
          commands[index],
          workingDirectory: workingDirectory,
          environment: environment,
          timeout: timeout,
        );
      }
    }

    final workers = concurrency < commands.length
        ? concurrency
        : commands.length;
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    return results.cast<ProcessResultData>();
  }

  /// Runs [body] with no real processes: [stubs] answer commands that match,
  /// where `*` is anything, and the others succeed with no output. It lives
  /// in the zone, so parallel tests do not see each other's.
  static Future<T> fake<T>(
    Future<T> Function(ProcessFake fake) body, {
    Map<String, ProcessResultData> stubs = const {},
  }) {
    final fake = ProcessFake(stubs);
    return runZoned(() => body(fake), zoneValues: {_fakeKey: fake});
  }
}
