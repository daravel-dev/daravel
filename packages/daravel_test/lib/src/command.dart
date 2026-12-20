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
/// `stderr` and with `print` is captured instead of shown. The exit code
/// and stderr are those of `dartisan`: a usage error (an unknown option or
/// command) is exit code 64 with the usage; a framework error, a
/// [StateError], an [ArgumentError] or a [TimeoutException] is exit code 1
/// with the line of [commandFailureReport]. Any other exception the
/// command throws reaches the test.
///
/// Only what runs in this isolate and zone is captured: not the output of
/// another isolate or of a child process started with `inheritStdio`, and
/// `exit()` ends the test run. A command that runs until it is stopped
/// (`queue:work`, `serve`) is not tested this way.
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
/// Reading it as a stream or with `readByteSync` fails the test. Each
/// expected question must be asked, in its order: the question is looked
/// for in the prompt the command waits on, its last line or the line above
/// a prompt without words (`> `), and a choice's options are lines of
/// their own next to it, the question possibly above them. A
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
  /// (Laravel's `expectsQuestion`). As in Laravel, [question] is the whole
  /// question line: colours, blanks at either end and what
  /// `ConsolePrompts` appends (` [default]`, ` (yes/no) [no]`) do not
  /// count. So it is for [expectsConfirmation] and [expectsChoice].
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
            } catch (error, stackTrace) {
              // What `dartisan` reports as one line and exit code 1.
              final report = commandFailureReport(error, stackTrace, _args);
              if (report == null) {
                rethrow;
              }
              stderr.writeln(report);
              return 1;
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
  int readByteSync() => _fail(
    '`$_name` read stdin byte by byte, which a test does not answer: '
    '$_lineOnly',
  );

  static const _lineOnly =
      'only stdin.readLineSync() gets the answers of expectsQuestion and its '
      'siblings.';

  @override
  String? readLineSync({
    Encoding encoding = systemEncoding,
    bool retainNewlines = false,
  }) {
    final prompt = _Prompt(_plain(_out.takeSinceMark()));
    if (pending.isEmpty) {
      _fail(
        '`$_name` asked a question that was not expected:\n'
        '${_indent(prompt.shown(null))}',
      );
    }
    final question = pending.removeAt(0);
    if (!prompt.asks(question)) {
      _fail(
        '`$_name` was expected to ask:\n${_indent(question.question)}'
        'but it asked:\n${_indent(prompt.shown(question))}',
      );
    }
    for (final option in question.options) {
      if (!prompt.offers(option, question)) {
        _fail(
          '`$_name` asked:\n${_indent(question.question)}'
          'without the option "$option":\n'
          '${_indent(prompt.shown(question))}',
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
  }) => _fail(
    '`$_name` read stdin as a stream, which a test does not answer: '
    '$_lineOnly',
  );
}

/// What a command wrote since the previous answer, read as the prompt it
/// waits on: its last line. The question is on that line, or, when the
/// line has no letter or digit (`> `, or nothing after a question that
/// ended with a newline), on the line above it. Options are lines of their
/// own right above the prompt line, each an expected option or a line with
/// a list marker (`[1] idea`), and the question may be on the line above
/// them.
final class _Prompt {
  _Prompt(String text) : _lines = text.split('\n');

  final List<String> _lines;

  int get _at => _lines.length - 1;

  String get _line => _lines[_at];

  static final RegExp _word = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// A list marker before an option: `[1]`, `(a)`, `1.`, `b)`, `-`, `*`.
  /// Only digits or a single letter number an option, so a question such
  /// as `Done. Continue?` is not one.
  static final RegExp _marker = RegExp(
    r'^(\[(\d+|\p{L})\]|\((\d+|\p{L})\)|(\d+|\p{L})[.)]|[-*•])\s+',
    unicode: true,
  );

  /// What `ConsolePrompts` writes after a question: a default (`[Ana]`),
  /// and `(yes/no)` before it for a confirmation.
  static final RegExp _appended = RegExp(r' (\(yes/no\) )?\[[^\]]*\]$');

  /// Whether [line] is [question], as a whole (Laravel compares the
  /// question exactly): blanks around it and what `ConsolePrompts` appends
  /// do not count.
  static bool _isQuestion(String line, String question) {
    final shown = line.trim();
    final expected = question.trim();
    return shown == expected || shown.replaceFirst(_appended, '') == expected;
  }

  static String _option(String line) => line.trim().replaceFirst(_marker, '');

  /// The first of the option lines right above the prompt line (the prompt
  /// line itself when there are none).
  int _optionsTop(_Question? question) {
    var top = _at;
    final options = question?.options ?? const <String>[];
    bool isOption(String line) =>
        _marker.hasMatch(line.trim()) || options.contains(line.trim());
    while (top > 0 && isOption(_lines[top - 1])) {
      top--;
    }
    return top;
  }

  /// The line above the prompt line, past its options: where a question
  /// stands over a bare prompt or a list of options.
  int? _above(_Question? question) {
    final top = _optionsTop(question);
    return top > 0 && (top < _at || !_word.hasMatch(_line)) ? top - 1 : null;
  }

  /// Whether this prompt asks [question]: its line, or the one above it,
  /// is the question.
  bool asks(_Question question) {
    if (_isQuestion(_line, question.question)) {
      return true;
    }
    final above = _above(question);
    return above != null && _isQuestion(_lines[above], question.question);
  }

  /// Whether [option] of [question] is offered on a line of its own.
  bool offers(String option, _Question question) {
    for (var i = _optionsTop(question); i < _at; i++) {
      if (_option(_lines[i]) == option) {
        return true;
      }
    }
    return false;
  }

  /// The prompt as a failure shows it: from its question to its end.
  String shown(_Question? question) =>
      _lines.sublist(_above(question) ?? _at, _at + 1).join('\n');
}
