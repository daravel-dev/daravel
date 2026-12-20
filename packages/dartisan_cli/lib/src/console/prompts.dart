import 'dart:io';

/// Questions a command asks on the terminal, as Laravel's `$this->ask()`,
/// `secret()`, `confirm()` and `choice()`: the question goes to stdout and
/// the answer is a line read from stdin. `DaravelCommand` has them; a
/// plain `Command<int>` can mix them in.
///
/// An empty answer, or the end of input (stdin closed or not given, as in
/// CI or a pipe), is the default. A test answers them with
/// `expectsQuestion` and its siblings of `package:daravel_test`.
mixin ConsolePrompts {
  /// Asks [question] and returns the answer without the blanks around it,
  /// or [defaultValue] (`''` without one) for an empty answer.
  String ask(String question, {String? defaultValue}) {
    stdout.write(_prompt(question, defaultValue));
    final answer = stdin.readLineSync()?.trim() ?? '';
    return answer.isEmpty ? defaultValue ?? '' : answer;
  }

  /// As [ask], with the terminal's echo turned off while the answer is
  /// typed (a password, a token). Off a terminal the line is read as it
  /// comes.
  String secret(String question) {
    stdout.write(_prompt(question, null));
    if (!stdin.hasTerminal) {
      return stdin.readLineSync()?.trim() ?? '';
    }
    final echo = stdin.echoMode;
    stdin.echoMode = false;
    try {
      return stdin.readLineSync()?.trim() ?? '';
    } finally {
      stdin.echoMode = echo;
      // The Enter that ended the answer was not echoed either.
      stdout.writeln();
    }
  }

  /// Asks a yes-or-no [question]: `y` or `yes` is true, `n` or `no` false
  /// (in any case); an empty answer or the end of input is [defaultValue].
  /// Any other answer asks again.
  bool confirm(String question, {bool defaultValue = false}) {
    final prompt = '$question (yes/no) [${defaultValue ? 'yes' : 'no'}] ';
    while (true) {
      stdout.write(prompt);
      final line = stdin.readLineSync();
      if (line == null) {
        return defaultValue;
      }
      switch (line.trim().toLowerCase()) {
        case '':
          return defaultValue;
        case 'y' || 'yes':
          return true;
        case 'n' || 'no':
          return false;
      }
      stdout.writeln('Please answer yes or no.');
    }
  }

  /// Asks [question] with numbered [options] and returns the option
  /// chosen, by its text or its number. An empty answer is [defaultValue]
  /// (asked again without one); the end of input is [defaultValue], or a
  /// [StateError] without one. An answer that is not an option asks again,
  /// the question and its options too, as Laravel does.
  ///
  /// No [options], or a [defaultValue] that is not one of them, is an
  /// [ArgumentError].
  String choice(String question, List<String> options, {String? defaultValue}) {
    if (options.isEmpty) {
      throw ArgumentError.value(options, 'options', 'must not be empty');
    }
    if (defaultValue != null && !options.contains(defaultValue)) {
      throw ArgumentError.value(
        defaultValue,
        'defaultValue',
        'is not one of the options',
      );
    }
    while (true) {
      stdout.writeln(
        defaultValue == null ? question : '$question [$defaultValue]',
      );
      for (var i = 0; i < options.length; i++) {
        stdout.writeln('  [${i + 1}] ${options[i]}');
      }
      stdout.write('> ');
      final line = stdin.readLineSync();
      if (line == null) {
        if (defaultValue == null) {
          throw StateError('$question: no answer, and no default.');
        }
        return defaultValue;
      }
      final answer = line.trim();
      if (answer.isEmpty) {
        if (defaultValue != null) {
          return defaultValue;
        }
        continue;
      }
      if (options.contains(answer)) {
        return answer;
      }
      final number = int.tryParse(answer);
      if (number != null && number >= 1 && number <= options.length) {
        return options[number - 1];
      }
      stdout.writeln('"$answer" is not an option.');
    }
  }

  static String _prompt(String question, String? defaultValue) =>
      defaultValue == null ? '$question ' : '$question [$defaultValue] ';
}
