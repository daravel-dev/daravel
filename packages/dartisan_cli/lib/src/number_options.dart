import 'package:args/command_runner.dart';

/// The numbers among the options of a command. One that is no number is a
/// usage error, never passed over: who wrote `--memory=128M` believes in a
/// limit. An empty one counts as none: a script with a variable that is not
/// set.
extension NumberOptions on Command<int> {
  /// The whole number of `--[option]`, or null without one.
  int? wholeNumber(String option) {
    final value = _given(option);
    return value == null ? null : parseWholeNumber(option, value);
  }

  /// [value], a part of `--[option]`, as a whole number.
  int parseWholeNumber(String option, String value) =>
      int.tryParse(value.trim()) ??
      usageException('--$option must be an integer, got "$value".');

  /// The number of `--[option]`, which counts [unit] and may have a fraction,
  /// or null without one.
  double? amount(String option, {required String unit}) {
    final value = _given(option);
    if (value == null) {
      return null;
    }
    final number = double.tryParse(value);
    // Up to what a [Duration] holds, of hours too; NaN is neither.
    if (number == null || !(number >= 0 && number <= 1e9)) {
      usageException(
        '--$option must be a number of $unit, 0 or more, got "$value".',
      );
    }
    return number;
  }

  /// [amount] in seconds, rounded up to the milliseconds a timer counts: a time
  /// above 0 is never none.
  Duration? seconds(String option) {
    final number = amount(option, unit: 'seconds');
    return number == null
        ? null
        : Duration(
            milliseconds: (number * Duration.millisecondsPerSecond).ceil(),
          );
  }

  String? _given(String option) {
    final value = argResults![option] as String? ?? '';
    return value.trim().isEmpty ? null : value;
  }
}
