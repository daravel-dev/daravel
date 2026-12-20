import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Runs a `dartisan` command in [app], in this isolate, and returns what
/// it wrote and its exit code (Laravel's `$this->artisan()`):
///
/// ```dart
/// (await dartisan(app, commands, ['stock:report', '--next']))
///     .assertSuccessful()
///     .expectsOutput('Next: reserve');
/// ```
///
/// [commands] are the project's commands, `commands` of
/// `bootstrap/commands.dart`, or any `Command<int>` built from an
/// application factory (a built-in such as `MigrateCommand.new` too). The
/// factory each is given returns [app], booted: a `DaravelCommand` runs in
/// it (`withApp` uses an application that is already booted and leaves it
/// running), so it sees the test's rows, fakes and clock, and inside
/// `refreshDatabase`'s `db.test` its transaction. [app] is booted if it is
/// not, and never shut down here.
///
/// The command runs inside `app.run`. What it writes to `stdout`, to
/// `stderr` and with `print` is captured instead of shown; a usage error
/// (an unknown option or command) is exit code 64 with the usage on
/// stderr, as with `dartisan`. Any other exception the command throws
/// reaches the test.
///
/// Answers to its questions are given before it runs, in the order it
/// asks them: [PendingCommand.expectsQuestion] and its siblings. Await the
/// [PendingCommand] to run it.
PendingCommand dartisan(
  Application app,
  List<Command<int> Function(Application Function() createApp)> commands,
  List<String> args,
) => PendingCommand._(app, commands, args);

/// A command [dartisan] runs once it is awaited, with the answers to the
/// questions it is expected to ask.
///
/// The questions are read from stdin, as the prompts of `DaravelCommand`
/// (`ask`, `secret`, `confirm`, `choice`) and a command's own
/// `stdin.readLineSync()` read them; stdin is a terminal for the command.
/// Each expected question must be asked, in its order: the question is
/// looked for in what the command wrote since the previous answer. A
/// question that was not expected, or another one than expected, fails the
/// test where it is asked; one that was never asked fails it once the
/// command ends. An answer is shown in the output as a terminal echoes it,
/// unless echo was off (a secret).
final class PendingCommand implements Future<CommandResult> {
  PendingCommand._(this._app, this._commands, this._args);

  final Application _app;
  final List<Command<int> Function(Application Function() createApp)> _commands;
  final List<String> _args;
  final List<_Question> _questions = [];
  Future<CommandResult>? _result;

  String get _name => 'dartisan ${_args.join(' ')}'.trimRight();

  PendingCommand _expect(_Question question) {
    if (_result != null) {
      throw StateError('`$_name` already runs; expect its questions before.');
    }
    _questions.add(question);
    return this;
  }

  /// Expects the command to ask [question] next, and answers [answer]
  /// (Laravel's `expectsQuestion`).
  PendingCommand expectsQuestion(String question, String answer) =>
      _expect(_Question(question, answer));

  /// Expects the command to ask the yes-or-no [question] next, and answers
  /// `yes` when [answer] is true, else `no` (Laravel's
  /// `expectsConfirmation`).
  PendingCommand expectsConfirmation(String question, {bool answer = false}) =>
      _expect(_Question(question, answer ? 'yes' : 'no'));

  /// Expects the command to ask [question] next, offering each of
  /// [options], and answers [answer]: an option, or its number (Laravel's
  /// `expectsChoice`).
  PendingCommand expectsChoice(
    String question,
    String answer, [
    List<String> options = const <String>[],
  ]) => _expect(_Question(question, answer, options));

  Future<CommandResult> get _run => _result ??= _execute();

  Future<CommandResult> _execute() async {
    final out = _Capture();
    final err = _Capture();
    final input = _Answers(_name, List.of(_questions), out);
    final int exitCode;
    try {
      exitCode = await IOOverrides.runZoned(
        () => runZoned(
          () => _app.run(() async {
            final runner = CommandRunner<int>(
              'dartisan',
              'Daravel command-line interface.',
            );
            for (final command in _commands) {
              runner.addCommand(command(() => _app));
            }
            try {
              return await runner.run(_args) ?? 0;
            } on UsageException catch (error) {
              stderr.writeln(error);
              return 64;
            }
          }),
          zoneSpecification: ZoneSpecification(
            print: (self, parent, zone, line) => out.writeln(line),
          ),
        ),
        stdin: () => input,
        stdout: () => out,
        stderr: () => err,
      );
    } finally {
      await out.close();
      await err.close();
    }
    final result = CommandResult._(_name, exitCode, out.text, err.text);
    if (input.failures.isNotEmpty) {
      fail(input.failures.first);
    }
    if (input.pending.isNotEmpty) {
      fail(
        '`$_name` did not ask:\n'
        '${_indent(input.pending.map((q) => q.question).join('\n'))}'
        '${result._shown}',
      );
    }
    return result;
  }

  @override
  Stream<CommandResult> asStream() => _run.asStream();

  @override
  Future<CommandResult> catchError(
    Function onError, {
    bool Function(Object error)? test,
  }) => _run.catchError(onError, test: test);

  @override
  Future<R> then<R>(
    FutureOr<R> Function(CommandResult value) onValue, {
    Function? onError,
  }) => _run.then(onValue, onError: onError);

  @override
  Future<CommandResult> timeout(
    Duration timeLimit, {
    FutureOr<CommandResult> Function()? onTimeout,
  }) => _run.timeout(timeLimit, onTimeout: onTimeout);

  @override
  Future<CommandResult> whenComplete(FutureOr<void> Function() action) =>
      _run.whenComplete(action);
}

/// What a command [dartisan] ran wrote, and its exit code, with fluent
/// expectations named as Laravel's. A failed one fails the test with what
/// was expected and what the command wrote.
///
/// Lines are compared without colours (ANSI escapes) and without the
/// blanks at their end.
final class CommandResult {
  CommandResult._(this._name, this.exitCode, this.output, this.errorOutput);

  final String _name;

  /// The exit code: what the command returned, 0 for null.
  final int exitCode;

  /// What the command wrote to stdout and with `print`, the answers to its
  /// questions included.
  final String output;

  /// What the command wrote to stderr.
  final String errorOutput;

  /// Expects exit code [code].
  CommandResult assertExitCode(int code) {
    if (exitCode != code) {
      fail(
        'Expected `$_name` to exit with $code, but it exited with '
        '$exitCode.\n$_shown',
      );
    }
    return this;
  }

  /// Expects exit code 0.
  CommandResult assertSuccessful() => assertExitCode(0);

  /// Expects an exit code other than 0.
  CommandResult assertFailed() {
    if (exitCode == 0) {
      fail('Expected `$_name` to fail, but it exited with 0.\n$_shown');
    }
    return this;
  }

  /// Expects [line] as one line of [output].
  CommandResult expectsOutput(String line) {
    if (!_hasLine(output, line)) {
      fail('Expected `$_name` to output the line:\n${_indent(line)}$_shown');
    }
    return this;
  }

  /// Expects [line] as no line of [output]; without [line], no output at
  /// all.
  CommandResult doesntExpectOutput([String? line]) {
    if (line == null) {
      if (output.isNotEmpty) {
        fail('Expected `$_name` to output nothing.\n$_shown');
      }
    } else if (_hasLine(output, line)) {
      fail(
        'Expected `$_name` not to output the line:\n${_indent(line)}$_shown',
      );
    }
    return this;
  }

  /// Expects [text] in [output].
  CommandResult expectsOutputToContain(String text) {
    if (!_plain(output).contains(text)) {
      fail('Expected `$_name` to output:\n${_indent(text)}$_shown');
    }
    return this;
  }

  /// Expects [text] nowhere in [output].
  CommandResult doesntExpectOutputToContain(String text) {
    if (_plain(output).contains(text)) {
      fail('Expected `$_name` not to output:\n${_indent(text)}$_shown');
    }
    return this;
  }

  /// Expects [line] as one line of [errorOutput].
  CommandResult expectsErrorOutput(String line) {
    if (!_hasLine(errorOutput, line)) {
      fail(
        'Expected `$_name` to output on stderr the line:\n'
        '${_indent(line)}$_shown',
      );
    }
    return this;
  }

  /// Expects [text] in [errorOutput].
  CommandResult expectsErrorOutputToContain(String text) {
    if (!_plain(errorOutput).contains(text)) {
      fail('Expected `$_name` to output on stderr:\n${_indent(text)}$_shown');
    }
    return this;
  }

  /// Expects [line] as no line of [errorOutput]; without [line], nothing
  /// on stderr at all.
  CommandResult doesntExpectErrorOutput([String? line]) {
    if (line == null) {
      if (errorOutput.isNotEmpty) {
        fail('Expected `$_name` to output nothing on stderr.\n$_shown');
      }
    } else if (_hasLine(errorOutput, line)) {
      fail(
        'Expected `$_name` not to output on stderr the line:\n'
        '${_indent(line)}$_shown',
      );
    }
    return this;
  }

  /// Expects a table in [output]: a line of the [headers], then a line of
  /// each of [rows] in order, each cell as its `toString()` (Laravel's
  /// `expectsTable`). Cells are told apart by the blanks or the bars
  /// (`|`, `│`) between them, so a table padded with blanks matches as
  /// one drawn with lines; a line of only rules (`+---+`, `├──┤`) between
  /// two of them is skipped. A row must have exactly its cells.
  CommandResult expectsTable(List<String> headers, List<List<Object?>> rows) {
    final expected = [
      headers,
      for (final row in rows) [for (final cell in row) cell?.toString() ?? ''],
    ];
    final lines = _lines(output);
    final patterns = [for (final cells in expected) _row(cells)];
    for (var start = 0; start < lines.length; start++) {
      if (!patterns.first.hasMatch(lines[start])) {
        continue;
      }
      var at = start + 1;
      var matched = 1;
      while (matched < patterns.length && at < lines.length) {
        if (_rule.hasMatch(lines[at])) {
          at++;
        } else if (patterns[matched].hasMatch(lines[at])) {
          at++;
          matched++;
        } else {
          break;
        }
      }
      if (matched == patterns.length) {
        return this;
      }
    }
    fail(
      'Expected `$_name` to output the table:\n'
      '${_indent(_render(expected))}$_shown',
    );
  }

  static const _bars = r'[\s|│┃║]';

  static RegExp _row(List<String> cells) =>
      RegExp('^$_bars*${cells.map(RegExp.escape).join('$_bars+')}$_bars*\$');

  /// A line of only rules, bars and corners, as a drawn table has between
  /// its header and rows.
  static final RegExp _rule = RegExp(
    r'^\s*[-─━═+|│┃║┼┬┴├┤┌┐└┘╞╡╪╤╧=:]+[\s\-─━═+|│┃║┼┬┴├┤┌┐└┘╞╡╪╤╧=:]*$',
  );

  /// [table] padded as `Console.table` of `dartisan_cli` writes one.
  static String _render(List<List<String>> table) {
    final columns = table.fold(0, (n, row) => row.length > n ? row.length : n);
    final widths = [
      for (var i = 0; i < columns; i++)
        table.fold(
          0,
          (n, row) => i < row.length && row[i].length > n ? row[i].length : n,
        ),
    ];
    return [
      for (final row in table)
        [
          for (var i = 0; i < row.length; i++)
            i == row.length - 1 ? row[i] : row[i].padRight(widths[i]),
        ].join('  '),
    ].join('\n');
  }

  static bool _hasLine(String text, String line) =>
      _lines(text).contains(line.trimRight());

  String get _shown =>
      '${_section('Output', output)}${_section('Error output', errorOutput)}';

  static String _section(String title, String text) =>
      text.isEmpty ? '$title: none\n' : '$title:\n${_indent(_plain(text))}';
}

final class _Question {
  _Question(this.question, this.answer, [this.options = const <String>[]]);

  final String question;
  final String answer;
  final List<String> options;
}

final RegExp _ansi = RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]');

/// [text] without its ANSI escapes.
String _plain(String text) => text.replaceAll(_ansi, '');

/// The lines of [text] without colours and trailing blanks; no last empty
/// line for the newline that ends the text.
List<String> _lines(String text) {
  final lines = [for (final line in _plain(text).split('\n')) line.trimRight()];
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines;
}

/// The lines of [text], each indented by two blanks and ending with a
/// newline.
String _indent(String text) =>
    [for (final line in _lines(text)) '  $line'.trimRight()]
        .map((line) => '$line\n')
        .join();

/// stdout or stderr of a command, kept as text.
final class _Capture implements Stdout {
  final StringBuffer _buffer = StringBuffer();
  int _mark = 0;

  String get text => _buffer.toString();

  /// What was written since the previous call.
  String takeSinceMark() {
    final all = text;
    final since = all.substring(_mark);
    _mark = all.length;
    return since;
  }

  /// Moves the mark past what is written now.
  void markEnd() => _mark = _buffer.length;

  @override
  Encoding encoding = utf8;

  @override
  String lineTerminator = '\n';

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  int get terminalColumns => throw const StdoutException('Not a terminal.');

  @override
  int get terminalLines => throw const StdoutException('Not a terminal.');

  @override
  IOSink get nonBlocking => this;

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) {
    _buffer.write(object);
    _buffer.write(lineTerminator);
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void add(List<int> data) =>
      _buffer.write(utf8.decode(data, allowMalformed: true));

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      Error.throwWithStackTrace(error, stackTrace ?? StackTrace.current);

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> close() async {}

  @override
  Future<void> get done => Future<void>.value();

  @override
  Future<void> flush() async {}
}

/// stdin of a command: a terminal on which the expected answers are
/// typed.
final class _Answers extends Stream<List<int>> implements Stdin {
  _Answers(this._name, this.pending, this._out);

  final String _name;

  /// The questions not asked yet.
  final List<_Question> pending;
  final _Capture _out;

  /// What failed, first first, also when the command caught it.
  final List<String> failures = [];

  @override
  bool echoMode = true;

  @override
  bool echoNewlineMode = true;

  @override
  bool lineMode = true;

  @override
  bool get hasTerminal => true;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  int readByteSync() => -1;

  @override
  String? readLineSync({
    Encoding encoding = systemEncoding,
    bool retainNewlines = false,
  }) {
    final asked = _plain(_out.takeSinceMark());
    if (pending.isEmpty) {
      _fail(
        '`$_name` asked a question that was not expected:\n${_indent(asked)}',
      );
    }
    final question = pending.removeAt(0);
    if (!asked.contains(question.question)) {
      _fail(
        '`$_name` was expected to ask:\n${_indent(question.question)}'
        'but it asked:\n${_indent(asked)}',
      );
    }
    for (final option in question.options) {
      if (!asked.contains(option)) {
        _fail(
          '`$_name` asked:\n${_indent(question.question)}'
          'without the option "$option":\n${_indent(asked)}',
        );
      }
    }
    if (echoMode) {
      _out.writeln(question.answer);
    }
    _out.markEnd();
    return retainNewlines ? '${question.answer}\n' : question.answer;
  }

  Never _fail(String message) {
    failures.add(message);
    fail(message);
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}
